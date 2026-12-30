const std = @import("std");
const voice = @import("voice.zig");
const unison = @import("unison.zig");

// ── Voice Manager (WP-019) ──────────────────────────────────────────
// Voice allocation, MIDI handling, note-on/off dispatching.
// Manages the voices of the VoicePool (AoSoA). A voice that has to end for
// a new note fades out (see note_on); none is taken while it sounds unless
// notes come faster than voices fade.
//
// Usage:
//   var pool: voice.VoicePool = undefined;
//   pool.init();
//   var mgr = VoiceManager.init(&pool, 44100.0);
//   mgr.handle_midi(&[_]u8{ 0x90, 60, 127 }); // note on C4
//   mgr.handle_midi(&[_]u8{ 0x80, 60, 0 });   // note off C4

/// Voices kept free for the notes that come while others are fading out.
pub const VOICE_RESERVE: u32 = 4;
/// An age no note ever gets (see note_on): what "no note yet" is for whoever
/// tells a new note in a voice by its age.
pub const NO_NOTE_AGE: u32 = std.math.maxInt(u32);

/// The id of a note on an MPE member channel, or of a host's note on its
/// channel: below -1, so that nothing takes it for the id a host gives
/// (CLAP's are 0 and up, -1 is none). A key can sound
/// on two channels at once (two fingers on one pitch); the id tells them apart.
pub fn mpe_note_id(channel: u4, key: u7) i32 {
    return -2 - (@as(i32, channel) * 128 + @as(i32, key));
}

pub fn is_mpe_note_id(id: i32) bool {
    return id <= -2;
}

/// Two notes of one key on two MPE channels: neither ends the other.
fn distinct_mpe_notes(a: i32, b: i32) bool {
    return is_mpe_note_id(a) and is_mpe_note_id(b) and a != b;
}

/// How far apart oscillators of one pitch start with the phase mode FIX, in
/// cycles (-104 dB beside the wave): a noise oscillator takes its phase's bits
/// for a seed, and from one seed two of them are one noise twice as loud. The
/// noises of the layers count on: 0 to 2 in the first, 3 to 5 in the next. Any
/// other wave starts at the same place in every layer: a layer sounds the same
/// bit for bit wherever it stands.
const APART: f64 = 1.0 / @as(f64, 1 << 20);

pub const VoiceManager = struct {
    pool: *voice.VoicePool,
    sample_rate: f32,
    age_counter: u32 = 0,

    // Phase modes of the three oscillators of each layer: 0=fixed,
    // 1=random, 2=free-running (set by the engine each block; WP-499).
    phase_modes: [voice.MAX_LAYERS][3]u2 = [_][3]u2{.{ 0, 0, 0 }} ** voice.MAX_LAYERS,
    /// How many periods of oscillator 1 a period of the sub is (2, 4 or 8),
    /// as each layer has its sub octave when a note starts.
    sub_divs: [voice.MAX_LAYERS]f32 = [_]f32{2.0} ** voice.MAX_LAYERS,
    /// The pitch of oscillators 2 and 3 over that of oscillator 1, by their
    /// octave and detune, as each layer has them when a note starts.
    pitch_ratios: [voice.MAX_LAYERS][2]f32 = [_][2]f32{.{ 1.0, 1.0 }} ** voice.MAX_LAYERS,
    /// Which oscillators play noise, as each layer has them when a note starts.
    noise: [voice.MAX_LAYERS][3]bool = [_][3]bool{.{ false, false, false }} ** voice.MAX_LAYERS,
    /// The phase knob (osc*_uni_phase) and the number of voices of each
    /// oscillator's unison at a note start, per layer (#470, start_phases).
    uni_phase: [voice.MAX_LAYERS][3]f32 = [_][3]f32{.{ 0.5, 0.5, 0.5 }} ** voice.MAX_LAYERS,
    uni_count: [voice.MAX_LAYERS][3]usize = [_][3]usize{.{ 1, 1, 1 }} ** voice.MAX_LAYERS,
    /// The most notes of each layer that sound at a time (voice_limit), as
    /// the layer has it when a note starts; 0: as many as there are voices.
    note_limit: [voice.MAX_LAYERS]u8 = [_]u8{0} ** voice.MAX_LAYERS,
    /// The age of the note each voice played its last block of, as the
    /// engine keeps it: a voice of another age has not sounded yet.
    heard: ?*const [voice.MAX_VOICES]u32 = null,
    // xorshift32 PRNG for random phase (audio-safe: no heap, no branches, deterministic)
    prng_state: u32 = PRNG_START,
    /// The voices that stand somewhere in their cycles, from a note they
    /// played: one that has not played yet gets its place with its first
    /// note. Set for all of them at power-up, every page of the 512 voices
    /// was touched before a note was heard.
    placed: std.StaticBitSet(voice.MAX_VOICES) = .initEmpty(),
    /// The frequency of each key as the engine's tuning has it (#535,
    /// engine/microtuning.zig); null: standard tuning (midi_to_freq).
    key_hz: ?*const [128]f32 = null,

    // Last CC event (written by audio thread, read by WS broadcast thread)
    last_cc_num: std.atomic.Value(u8) = std.atomic.Value(u8).init(0xFF),
    last_cc_val: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    last_cc_channel: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    last_cc_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init(pool: *voice.VoicePool, sample_rate: f32) VoiceManager {
        return .{
            .pool = pool,
            .sample_rate = sample_rate,
        };
    }

    pub const PRNG_START: u32 = 0x12345678;

    /// The frequency a key sounds at, in the engine's tuning.
    pub inline fn freq_of(self: *const VoiceManager, note: u7) f32 {
        return if (self.key_hz) |table| table[note] else midi_to_freq(note);
    }

    /// The draws from their start, as at power-up (#513). Not the ages:
    /// the engine knows a note has started by an age it has not seen.
    pub fn reset_chance(self: *VoiceManager) void {
        self.prng_state = PRNG_START;
    }

    /// The phases of the voices at rest back where they stand at power-up:
    /// an oscillator in FREE mode starts its next note from where it would
    /// after power-up, not from where the last take left it (#513). The
    /// voices still sounding (a release ringing out) keep theirs: a jump
    /// would click.
    pub fn reset_free_phases(self: *VoiceManager) void {
        for (&self.pool.hot, 0..) |*hot, c| {
            for (0..voice.CHUNK_SIZE) |si| {
                if (!hot.active[si]) self.placed.unset(c * voice.CHUNK_SIZE + si);
            }
        }
    }

    /// xorshift32 PRNG → f32 in [0, 1). Audio-safe: no heap, no branches.
    pub fn random_phase(self: *VoiceManager) f32 {
        var x = self.prng_state;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.prng_state = x;
        return @as(f32, @floatFromInt(x >> 1)) / @as(f32, @floatFromInt(@as(u32, 0x7FFFFFFF)));
    }

    /// Where oscillator 1 starts with the phase mode FIX: at the same place
    /// each time a key is struck, at another for the next key, so that the
    /// peaks of a chord's notes do not fall together.
    fn fixed_phase_for(note: u7) f32 {
        var x: u32 = @as(u32, note) *% 0x9E3779B9 +% 0x12345678;
        x ^= x >> 16;
        x *%= 0x85EBCA6B;
        x ^= x >> 13;
        return @as(f32, @floatFromInt(x >> 8)) / @as(f32, @floatFromInt(@as(u32, 0x00FFFFFF)));
    }

    /// Activate a voice for the given note.
    /// Takes a free voice; a voice that has to end for it is faded out.
    /// note_id: CLAP note_id for per-note expression lookup (-1 for MIDI).
    pub fn note_on(self: *VoiceManager, note: u7, velocity: u7, layer: u2, note_id: i32) void {
        _ = self.note_on_at(note, velocity, layer, note_id);
    }

    /// note_on, and the voice the note was given (#541: what the note
    /// brings besides is kept for that voice, engine/voice_mod.zig).
    pub fn note_on_at(self: *VoiceManager, note: u7, velocity: u7, layer: u2, note_id: i32) voice.VoiceIndex {
        // The same key again while its last note still sounds (held, or
        // ringing out): that note fades out within a few milliseconds and
        // the new one gets a voice of its own. Notes of one key do not pile
        // up (a Launchkey 61 repeats its note-ons while a key is held).
        //
        // The old voice used to be switched off from one sample to the
        // next, to keep the gain that went by the number of voices from
        // pumping. That gain is gone, and the switch was a click whenever
        // the old note still had a level: every repeated note with a
        // release.
        //
        // One pass over the pool: the voices of this key are told to fade,
        // and what the rest of the decision needs is counted.
        var first_free: ?voice.VoiceIndex = null;
        var free: u32 = 0;
        var fading: u32 = 0;
        var oldest: ?voice.VoiceIndex = null;
        var oldest_age: u32 = 0;
        for (&self.pool.hot, &self.pool.cold, 0..) |*hot, *cold, ci| {
            for (0..voice.CHUNK_SIZE) |si| {
                const at: voice.VoiceIndex = @intCast(ci * voice.CHUNK_SIZE + si);
                if (!hot.active[si]) {
                    free += 1;
                    if (first_free == null) first_free = at;
                } else if (hot.env_stage[si] == .choke) {
                    // On its way out already.
                    fading += 1;
                } else if (cold.note[si] == note and cold.layer[si] == layer and !distinct_mpe_notes(note_id, cold.note_id[si])) {
                    hot.env_stage[si] = .choke;
                    fading += 1;
                } else if (oldest == null or cold.age[si] > oldest_age) {
                    oldest_age = cold.age[si];
                    oldest = at;
                }
            }
        }

        // A layer at its limit: notes of it give way, faded out like these.
        if (self.note_limit[layer] > 0) fading += self.make_room(note, layer);

        // With the pool nearly full the oldest voice gives way now, faded
        // out, so that the notes that follow find a voice that is free. A
        // voice that is fading already is as good as free in a few
        // milliseconds and counts. Only when notes come faster than voices
        // fade is one taken as it is, and then the quietest of those on
        // their way out.
        if (free + fading <= VOICE_RESERVE) {
            if (oldest) |giving_way| {
                const old = voice.VoicePool.voice_loc(giving_way);
                self.pool.hot[old.chunk].env_stage[old.slot] = .choke;
            }
        }
        const idx: voice.VoiceIndex = first_free orelse self.pool.steal_quietest();
        const loc = voice.VoicePool.voice_loc(idx);
        const c = loc.chunk;
        const s = loc.slot;

        // Activate voice
        self.pool.hot[c].active[s] = true;
        self.pool.hot[c].env_stage[s] = .attack;
        self.pool.hot[c].env_value[s] = 0.0;
        self.pool.hot[c].amplitude[s] = @as(f32, @floatFromInt(velocity)) / 127.0;

        // Phase increment: freq / sample_rate
        const freq = self.freq_of(note);
        self.pool.hot[c].phase_inc[s] = freq / self.sample_rate;

        if (!self.placed.isSet(idx)) {
            self.placed.set(idx);
            self.pool.spread_phases(idx);
        }
        // Phase init per-OSC (0=fixed, 1=random, 2=free-running→keep), as
        // the layer of the note has it. The fixed ones stand where their
        // pitches bring them in the time oscillator 1 takes to its place: on
        // every key the same wave, begun at another place of it. Each had a
        // place of its own per key, and two oscillators of one pitch all but
        // cancelled on some keys.
        const modes = self.phase_modes[layer];
        // In double precision: 64 cycles on, six octaves up, a single has no
        // room for APART.
        const ratios = [2]f64{ self.pitch_ratios[layer][0], self.pitch_ratios[layer][1] };
        const fixed: f64 = fixed_phase_for(note);
        var apart: [3]f64 = undefined;
        for (&apart, self.noise[layer], 0..) |*a, noise, k| {
            a.* = APART * @as(f64, @floatFromInt(k + if (noise) 3 * @as(usize, layer) else 0));
        }
        self.pool.hot[c].phase[s] = switch (modes[0]) {
            1 => self.random_phase(),
            2 => self.pool.hot[c].phase[s], // free-running: don't reset
            else => unison.wrap_phase(fixed + apart[0]),
        };
        self.pool.hot[c].osc2_phase[s] = switch (modes[1]) {
            1 => self.random_phase(),
            2 => self.pool.hot[c].osc2_phase[s],
            else => unison.wrap_phase(fixed * ratios[0] + apart[1]),
        };
        self.pool.hot[c].osc3_phase[s] = switch (modes[2]) {
            1 => self.random_phase(),
            2 => self.pool.hot[c].osc3_phase[s],
            else => unison.wrap_phase(fixed * ratios[1] + apart[2]),
        };
        self.pool.hot[c].prev_output[s] = 0.0;
        // The sub, by oscillator 1's mode (it plays oscillator 1's note an
        // octave or more down): FIX in step with it, its phase over the
        // divisor, so that the two keep the same shape note after note;
        // RND anywhere; FREE where it was. It was never set: every note's
        // sub went on where the last note of its voice had stopped (#513).
        self.pool.cold[c].sub_phase[s] = switch (modes[0]) {
            1 => self.random_phase(),
            2 => self.pool.cold[c].sub_phase[s],
            else => self.pool.hot[c].phase[s] / self.sub_divs[layer],
        };

        // The side voices of each unison, by the oscillator's phase mode
        // and its phase knob (#470): FIX the same at every note, RND within
        // the knob, FREE where they were.
        const spreads = self.uni_phase[layer];
        const counts = self.uni_count[layer];
        unison.start_phases(modes[0], spreads[0], counts[0], self.pool.hot[c].phase[s], &self.pool.cold[c].uni_phases1[s], self);
        unison.start_phases(modes[1], spreads[1], counts[1], self.pool.hot[c].osc2_phase[s], &self.pool.cold[c].uni_phases2[s], self);
        unison.start_phases(modes[2], spreads[2], counts[2], self.pool.hot[c].osc3_phase[s], &self.pool.cold[c].uni_phases3[s], self);

        // Reset filter state (prevents transient artifacts from previous note)
        self.pool.cold[c].flt_state[s] = .{0.0} ** 16;
        self.pool.cold[c].flt2_state[s] = .{0.0} ** 4;
        // The right channel of a stereo voice has filters of its own; they
        // kept what the note before had left in them.
        self.pool.cold[c].flt_state_r[s] = .{0.0} ** 16;
        self.pool.cold[c].flt2_state_r[s] = .{0.0} ** 4;
        self.pool.cold[c].xmod_dc_x2[s] = 0.0;
        self.pool.cold[c].xmod_dc_y2[s] = 0.0;
        self.pool.cold[c].xmod_dc_x3[s] = 0.0;
        self.pool.cold[c].xmod_dc_y3[s] = 0.0;
        self.pool.cold[c].xmod_dc_x2_r[s] = 0.0;
        self.pool.cold[c].xmod_dc_y2_r[s] = 0.0;
        self.pool.cold[c].xmod_dc_x3_r[s] = 0.0;
        self.pool.cold[c].xmod_dc_y3_r[s] = 0.0;
        self.pool.cold[c].xmod_dc_sides[s] = .{ false, false };
        // The corrections of the slave's jumps under hard sync: a stolen
        // voice carried up to 32 samples of the old note's into the new
        // one, a step of up to 2 at its start (#530).
        self.pool.cold[c].blep_state2[s] = .{};
        self.pool.cold[c].blep_state3[s] = .{};
        self.pool.cold[c].sync_blep2[s] = .{};
        self.pool.cold[c].sync_blep3[s] = .{};

        // Metadata
        self.pool.cold[c].note[s] = note;
        self.pool.cold[c].velocity[s] = velocity;
        self.pool.cold[c].note_id[s] = note_id;
        self.pool.cold[c].host_id[s] = @max(note_id, -1);
        self.pool.cold[c].host_channel[s] = -1;
        self.pool.cold[c].layer[s] = layer;
        // steal_oldest returns max age → first-allocated must have highest age
        self.age_counter +%= 1;
        // Never 0: the age would be NO_NOTE_AGE (once in 2^32 notes).
        if (self.age_counter == 0) self.age_counter = 1;
        self.pool.cold[c].age[s] = std.math.maxInt(u32) - self.age_counter;
        return idx;
    }

    /// Tell the notes of `layer` to fade that are too many for `note` to
    /// come within the layer's limit: one, or more after the limit was
    /// lowered. Notes that fade already do not count. Returns how many.
    fn make_room(self: *VoiceManager, note: u7, layer: u2) u32 {
        // Those of the layer that sound, once: with a limit that was lowered
        // under many notes each that goes is looked for among these alone.
        var list: [voice.MAX_VOICES]voice.VoiceIndex = undefined;
        var sounding: usize = 0;
        for (&self.pool.hot, &self.pool.cold, 0..) |*hot, *cold, ci| {
            for (0..voice.CHUNK_SIZE) |si| {
                if (!hot.active[si] or cold.layer[si] != layer or hot.env_stage[si] == .choke) continue;
                list[sounding] = @intCast(ci * voice.CHUNK_SIZE + si);
                sounding += 1;
            }
        }
        var told: u32 = 0;
        while (sounding >= self.note_limit[layer] and sounding > 0) : (told += 1) {
            const which = self.next_to_go(note, list[0..sounding]);
            const loc = voice.VoicePool.voice_loc(list[which]);
            self.pool.hot[loc.chunk].env_stage[loc.slot] = .choke;
            sounding -= 1;
            // In order, as they were: of two that are equal the first goes.
            std.mem.copyForwards(voice.VoiceIndex, list[which..sounding], list[which + 1 .. sounding + 1]);
        }
        return told;
    }

    /// Which of the notes in `list` gives way to `note`, its place there:
    /// a note let go before one that is held, the quietest of them (envelope
    /// times velocity: the least is missed); else the oldest that is held,
    /// but not the lowest of all, the new one among them, while there is
    /// another: the bass carries the chord. A note struck and let go between
    /// two blocks counts as held until it has sounded: it has no level yet,
    /// and would be the quietest before anyone heard it. A held note that has
    /// decayed to a sustain of 0 (a pluck) is silent and counts as let go:
    /// as the bass it would keep its place for good, and one that is heard
    /// would give way.
    fn next_to_go(self: *const VoiceManager, note: u7, list: []const voice.VoiceIndex) usize {
        var quietest: ?usize = null;
        var level: f32 = 0.0;
        var oldest: ?usize = null;
        var oldest_age: u32 = 0;
        var lowest: ?usize = null;
        var lowest_note: u8 = note;
        for (list, 0..) |v, i| {
            const loc = voice.VoicePool.voice_loc(v);
            const hot = &self.pool.hot[loc.chunk];
            const cold = &self.pool.cold[loc.chunk];
            const unheard = if (self.heard) |h| h[v] != cold.age[loc.slot] else false;
            const decayed = hot.env_stage[loc.slot] == .sustain and hot.env_value[loc.slot] == 0.0;
            if (decayed or (hot.env_stage[loc.slot] == .release and !unheard)) {
                const own = hot.env_value[loc.slot] * hot.amplitude[loc.slot];
                if (quietest == null or own < level) {
                    quietest = i;
                    level = own;
                }
                continue;
            }
            var at = i;
            if (cold.note[loc.slot] < lowest_note) {
                // It is the bass; the one that was competes with the rest.
                lowest_note = cold.note[loc.slot];
                const before = lowest;
                lowest = i;
                at = before orelse continue;
            }
            const other = voice.VoicePool.voice_loc(list[at]);
            const age = self.pool.cold[other.chunk].age[other.slot];
            if (oldest == null or age > oldest_age) {
                oldest = at;
                oldest_age = age;
            }
        }
        return quietest orelse oldest orelse lowest orelse 0;
    }

    /// A mono voice goes on with another note (engine/mono.zig): the same
    /// voice, its oscillators and filters as they are, its age kept (it is
    /// not a new note to the engine). Its pitch is the new key's; a voice
    /// that was in its release sounds on.
    pub fn retarget(self: *VoiceManager, idx: voice.VoiceIndex, note: u7, velocity: u7, note_id: i32) void {
        const loc = voice.VoicePool.voice_loc(idx);
        const c = loc.chunk;
        const s = loc.slot;
        self.pool.cold[c].note[s] = note;
        self.pool.cold[c].velocity[s] = velocity;
        self.pool.cold[c].note_id[s] = note_id;
        self.pool.cold[c].host_id[s] = @max(note_id, -1);
        self.pool.cold[c].host_channel[s] = -1;
        self.pool.hot[c].phase_inc[s] = self.freq_of(note) / self.sample_rate;
        if (self.pool.hot[c].env_stage[s] == .release) self.pool.hot[c].env_stage[s] = .attack;
    }

    /// One voice into its release (the mono voice of a layer, its last key up).
    pub fn release_voice(self: *VoiceManager, idx: voice.VoiceIndex) void {
        const loc = voice.VoicePool.voice_loc(idx);
        const hot = &self.pool.hot[loc.chunk];
        if (hot.active[loc.slot] and hot.env_stage[loc.slot] != .choke) hot.env_stage[loc.slot] = .release;
    }

    /// A note let go in a layer: by its MPE id, the voice of that note
    /// alone (another channel may hold the same key); else as note_off_in.
    pub fn note_off_note(self: *VoiceManager, note: u7, layer: u2, note_id: i32) void {
        if (!is_mpe_note_id(note_id)) return self.note_off_in(note, layer);
        for (&self.pool.hot, &self.pool.cold) |*hot, *cold| {
            for (0..voice.CHUNK_SIZE) |s| {
                if (hot.active[s] and cold.layer[s] == layer and cold.note_id[s] == note_id and hot.env_stage[s] != .choke) {
                    hot.env_stage[s] = .release;
                }
            }
        }
    }

    /// Release all active voices matching the given note.
    pub fn note_off(self: *VoiceManager, note: u7) void {
        self.note_off_in(note, null);
    }

    /// Release the voices of a note in one layer (null: in every layer).
    pub fn note_off_in(self: *VoiceManager, note: u7, layer: ?u2) void {
        for (&self.pool.hot, &self.pool.cold) |*hot, *cold| {
            for (0..voice.CHUNK_SIZE) |s| {
                if (layer) |l| {
                    if (cold.layer[s] != l) continue;
                }
                // A voice that is fading out already keeps doing so.
                if (hot.active[s] and cold.note[s] == note and hot.env_stage[s] != .choke) {
                    hot.env_stage[s] = .release;
                }
            }
        }
    }

    /// End voices now, faded out within a few milliseconds, whatever their
    /// release is (all sound off; CLAP note choke: a closed hi-hat that
    /// stops the open one).
    /// `key` null: every key. `note_id` below 0: every note of the key,
    /// `channel` below 0: on every channel. A voice without an id or a
    /// channel of its own (MIDI gives no id, the arpeggiator neither) is
    /// found by its key alone.
    pub fn choke(self: *VoiceManager, key: ?u7, note_id: i32, channel: i16) void {
        self.choke_in(key, note_id, channel, null);
    }

    /// `choke` in one layer (null: in every layer).
    pub fn choke_in(self: *VoiceManager, key: ?u7, note_id: i32, channel: i16, layer: ?u2) void {
        for (&self.pool.hot, &self.pool.cold) |*hot, *cold| {
            for (0..voice.CHUNK_SIZE) |s| {
                if (!hot.active[s]) continue;
                if (layer) |l| {
                    if (cold.layer[s] != l) continue;
                }
                if (!cold.is_named(s, key, note_id, channel)) continue;
                hot.env_stage[s] = .choke;
            }
        }
    }

    /// The keys of one layer are let go: its voices go into their release.
    pub fn all_notes_off_in(self: *VoiceManager, layer: u2) void {
        for (&self.pool.hot, &self.pool.cold) |*hot, *cold| {
            for (0..voice.CHUNK_SIZE) |s| {
                if (hot.active[s] and cold.layer[s] == layer and hot.env_stage[s] != .choke) {
                    hot.env_stage[s] = .release;
                }
            }
        }
    }

    /// Every key is let go: the voices go into their release (All Notes Off).
    pub fn all_notes_off(self: *VoiceManager) void {
        for (&self.pool.hot) |*hot| {
            for (0..voice.CHUNK_SIZE) |s| {
                if (hot.active[s] and hot.env_stage[s] != .choke) {
                    hot.env_stage[s] = .release;
                }
            }
        }
    }

    /// Parse and dispatch a MIDI message (1-3 bytes).
    pub fn handle_midi(self: *VoiceManager, data: []const u8) void {
        if (data.len < 1) return;
        const status = data[0] & 0xF0;

        switch (status) {
            0x90 => {
                // Note On (velocity 0 = Note Off)
                if (data.len < 3) return;
                const note: u7 = @intCast(data[1] & 0x7F);
                const vel: u7 = @intCast(data[2] & 0x7F);
                if (vel == 0) {
                    self.note_off(note);
                } else {
                    self.note_on(note, vel, 0, -1);
                }
            },
            0x80 => {
                // Note Off
                if (data.len < 3) return;
                const note: u7 = @intCast(data[1] & 0x7F);
                self.note_off(note);
            },
            0xB0 => {
                // Control Change
                if (data.len < 3) return;
                const cc = data[1] & 0x7F;
                const cc_val = data[2] & 0x7F;
                const channel = data[0] & 0x0F;
                // All sound off ends what sounds now; all notes off lets
                // it ring out. (Both were a release.)
                if (cc == 120) self.choke(null, -1, -1);
                if (cc == 123) self.all_notes_off();
                // Store for WS forwarding (read by metering broadcast thread)
                self.last_cc_num.store(cc, .release);
                self.last_cc_val.store(cc_val, .release);
                self.last_cc_channel.store(channel, .release);
                _ = self.last_cc_seq.fetchAdd(1, .release);
            },
            else => {}, // Pitch bend, aftertouch etc. — not handled yet
        }
    }

    /// Count currently active voices.
    /// True while any voice is sounding (also in its release).
    pub fn any_active(self: *const VoiceManager) bool {
        // An engine at rest asks this for every block, also for the blocks
        // of a few samples between automation points. The flags of a chunk
        // are read as one word instead of byte by byte.
        var any: Flags = 0;
        for (&self.pool.hot) |*chunk| any |= flags_of(chunk);
        return any != 0;
    }

    /// The `active` flags of a chunk as one word: a byte a voice, 0 or 1.
    const Flags = std.meta.Int(.unsigned, voice.CHUNK_SIZE * 8);

    inline fn flags_of(chunk: anytype) Flags {
        return @as(*align(1) const Flags, @ptrCast(&chunk.active)).*;
    }

    /// One bit for each layer that has a sounding voice.
    pub fn layers_active(self: *const VoiceManager) u8 {
        var layers: u8 = 0;
        for (&self.pool.hot, &self.pool.cold) |*hot, *cold| {
            // Every block asks this, at rest too: a chunk without a voice is one look.
            var left = flags_of(hot);
            while (left != 0) : (left &= left - 1) {
                layers |= @as(u8, 1) << @as(u3, @intCast(cold.layer[@ctz(left) / 8]));
            }
        }
        return layers;
    }

    pub fn active_count(self: *const VoiceManager) u32 {
        var count: u32 = 0;
        for (&self.pool.hot) |*chunk| {
            count += @popCount(flags_of(chunk));
        }
        return count;
    }

    /// Build a 128-bit bitmask of currently active MIDI notes.
    /// Bit N (0-127) is set if at least one voice is playing note N.
    /// Layout: 16 bytes, LSB first — byte 0 bit 0 = note 0, byte 15 bit 7 = note 127.
    /// Safe to call from monitor thread (reads hot[].active + cold[].note).
    pub fn activeNotesBitmask(self: *const VoiceManager) [16]u8 {
        var mask: [16]u8 = [_]u8{0} ** 16;
        for (&self.pool.hot, &self.pool.cold) |*hot, *cold| {
            for (0..voice.CHUNK_SIZE) |s| {
                // A voice in its release or fading out is no key that is held.
                if (hot.active[s] and hot.env_stage[s] != .release and hot.env_stage[s] != .choke) {
                    const note = cold.note[s];
                    mask[note >> 3] |= @as(u8, 1) << @intCast(note & 7);
                }
            }
        }
        return mask;
    }
};

/// Convert MIDI note number to frequency in Hz.
/// A4 (note 69) = 440 Hz, equal temperament.
pub inline fn midi_to_freq(note: u7) f32 {
    return 440.0 * std.math.exp2((@as(f32, @floatFromInt(note)) - 69.0) / 12.0);
}

// ── Tests ─────────────────────────────────────────────────────────────

test "AC-1: note_on allocates voice" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.note_on(60, 127, 0, -1);

    try std.testing.expect(pool.hot[0].active[0]);
    try std.testing.expectEqual(@as(u8, 60), pool.cold[0].note[0]);
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[0]);
    try std.testing.expect(pool.hot[0].phase_inc[0] > 0.0);
    try std.testing.expectEqual(@as(u32, 1), mgr.active_count());
}

test "AC-2: note_off releases matching voices" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.note_on(60, 100, 0, -1);
    mgr.note_on(64, 100, 0, -1);
    mgr.note_on(67, 100, 0, -1);

    mgr.note_off(60);

    // Voice 0 (note 60) should be in release
    try std.testing.expectEqual(voice.EnvStage.release, pool.hot[0].env_stage[0]);
    // Voices 1, 2 (notes 64, 67) should still be in attack
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[1]);
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[2]);
}

test "AC-3: voice stealing when pool full" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    // Fill every voice: each key once in a layer, as many layers as it takes
    for (0..voice.MAX_VOICES) |i| {
        mgr.note_on(@intCast(i % 128), 100, @intCast(i / 128), -1);
    }
    try std.testing.expectEqual(@as(u32, voice.MAX_VOICES), mgr.active_count());

    // While the pool filled up, the oldest voices were told to fade out as
    // soon as only the reserve was free: one for each note after that (the
    // last four of the 128).
    var fading: u32 = 0;
    for (&pool.hot) |*chunk| {
        for (0..voice.CHUNK_SIZE) |s| {
            if (chunk.active[s] and chunk.env_stage[s] == .choke) fading += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, VOICE_RESERVE), fading);
    try std.testing.expectEqual(voice.EnvStage.choke, pool.hot[0].env_stage[0]);

    // No voice is free (nothing has run that would let the fading ones end):
    // the next note takes one of those that are on their way out, here the
    // first, voice 0.
    mgr.note_on(72, 127, 1, -1);
    try std.testing.expectEqual(@as(u8, 72), pool.cold[0].note[0]);
    try std.testing.expectEqual(@as(u8, 1), pool.cold[0].layer[0]);
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[0]);
    try std.testing.expectEqual(@as(u32, voice.MAX_VOICES), mgr.active_count());
}

/// The notes of `layer` that sound and are not fading, lowest first, into `out`.
fn sounding_notes(pool: *const voice.VoicePool, layer: u2, out: *[128]u7) []const u7 {
    var n: usize = 0;
    for (&pool.hot, &pool.cold) |*hot, *cold| for (0..voice.CHUNK_SIZE) |s| {
        if (!hot.active[s] or hot.env_stage[s] == .choke or cold.layer[s] != layer) continue;
        out[n] = @intCast(cold.note[s]);
        n += 1;
    };
    std.mem.sortUnstable(u7, out[0..n], {}, std.sort.asc(u7));
    return out[0..n];
}

/// The voice that plays `note` in `layer`, its stage and level set.
fn stand(pool: *voice.VoicePool, note: u7, stage: voice.EnvStage, level: f32) void {
    for (&pool.hot, &pool.cold) |*hot, *cold| for (0..voice.CHUNK_SIZE) |s| {
        if (!hot.active[s] or cold.note[s] != note) continue;
        hot.env_stage[s] = stage;
        hot.env_value[s] = level;
    };
}

test "voice limit: a layer sounds as many notes as it is let, the others what they like; 0 is no limit" {
    var out: [128]u7 = undefined;
    for ([_]u8{ 1, 2, 8 }) |limit| {
        var pool: voice.VoicePool = undefined;
        pool.init();
        var mgr = VoiceManager.init(&pool, 44100.0);
        mgr.note_limit[1] = limit;
        for (0..limit + 3) |i| {
            mgr.note_on(@intCast(60 + i), 100, 1, -1);
            mgr.note_on(@intCast(60 + i), 100, 2, -1);
            try std.testing.expectEqual(@min(i + 1, limit), sounding_notes(&pool, 1, &out).len);
        }
        try std.testing.expectEqual(@as(usize, limit + 3), sounding_notes(&pool, 2, &out).len);
    }
}

test "voice limit: notes let go give way first, the quietest of them; then the oldest held, never the bass" {
    var out: [128]u7 = undefined;
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);
    // The oldest is the bass, the next oldest 67; 72 and 76 are let go, 76 the younger and quieter one.
    for ([_]u7{ 48, 67, 64, 72, 76 }) |n| mgr.note_on(n, 100, 0, -1);
    for ([_]u7{ 48, 67, 64 }) |n| stand(&pool, n, .sustain, 0.1);
    stand(&pool, 72, .release, 0.6);
    stand(&pool, 76, .release, 0.3);
    mgr.note_limit[0] = 5;
    mgr.note_on(79, 100, 0, -1);
    try std.testing.expectEqualSlices(u7, &.{ 48, 64, 67, 72, 79 }, sounding_notes(&pool, 0, &out));
    mgr.note_on(81, 100, 0, -1);
    try std.testing.expectEqualSlices(u7, &.{ 48, 64, 67, 79, 81 }, sounding_notes(&pool, 0, &out));
    // All held: 48 is the oldest and the bass, 67 the next.
    mgr.note_on(83, 100, 0, -1);
    try std.testing.expectEqualSlices(u7, &.{ 48, 64, 79, 81, 83 }, sounding_notes(&pool, 0, &out));
    // A new bass: the one before it is a note like the others, and the oldest.
    mgr.note_on(36, 100, 0, -1);
    try std.testing.expectEqualSlices(u7, &.{ 36, 64, 79, 81, 83 }, sounding_notes(&pool, 0, &out));
    // The key of a note that sounds: that note gives way, and no other.
    mgr.note_on(64, 100, 0, -1);
    try std.testing.expectEqualSlices(u7, &.{ 36, 64, 79, 81, 83 }, sounding_notes(&pool, 0, &out));
    // The limit lowered under the sound: with the next note all that are too many go.
    mgr.note_limit[0] = 2;
    mgr.note_on(85, 100, 0, -1);
    try std.testing.expectEqualSlices(u7, &.{ 36, 85 }, sounding_notes(&pool, 0, &out));
    // One note: the bass goes too.
    mgr.note_limit[0] = 1;
    mgr.note_on(88, 100, 0, -1);
    try std.testing.expectEqualSlices(u7, &.{88}, sounding_notes(&pool, 0, &out));
}

test "a voice that is taken is the quietest of those on their way out" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);
    for (0..voice.MAX_VOICES) |i| mgr.note_on(@intCast(i % 128), 100, @intCast(i / 128), -1);
    // As the engine would leave them: all sustaining, three in release at different levels.
    for (&pool.hot) |*chunk| {
        for (0..voice.CHUNK_SIZE) |s| {
            chunk.env_stage[s] = .sustain;
            chunk.env_value[s] = 0.8;
        }
    }
    pool.hot[2].env_stage[1] = .release;
    pool.hot[2].env_value[1] = 0.3;
    pool.hot[5].env_stage[4] = .release;
    pool.hot[5].env_value[4] = 0.01;
    pool.hot[9].env_stage[0] = .release;
    pool.hot[9].env_value[0] = 0.2;
    try std.testing.expectEqual(@as(voice.VoiceIndex, 5 * voice.CHUNK_SIZE + 4), pool.steal_quietest());
    // A voice that fades out but is still loud does not go before a quiet one in its release:
    // what is heard of taking a voice is its level at that moment.
    pool.hot[7].env_stage[3] = .choke;
    pool.hot[7].env_value[3] = 0.5;
    try std.testing.expectEqual(@as(voice.VoiceIndex, 5 * voice.CHUNK_SIZE + 4), pool.steal_quietest());
    // Quieter than all of them: it goes. And the level is the envelope times the velocity.
    pool.hot[7].env_value[3] = 0.005;
    try std.testing.expectEqual(@as(voice.VoiceIndex, 7 * voice.CHUNK_SIZE + 3), pool.steal_quietest());
    pool.hot[9].amplitude[0] = pool.hot[9].amplitude[0] * 0.01; // a soft note at 0.2 of its envelope
    try std.testing.expectEqual(@as(voice.VoiceIndex, 9 * voice.CHUNK_SIZE + 0), pool.steal_quietest());
    // Equally quiet: the fading one, also when a voice in its release is met first.
    pool.hot[9].amplitude[0] = pool.hot[7].amplitude[3];
    pool.hot[9].env_value[0] = 0.005;
    pool.hot[5].env_value[4] = 0.005;
    try std.testing.expectEqual(@as(voice.VoiceIndex, 7 * voice.CHUNK_SIZE + 3), pool.steal_quietest());
    // The age no note has is never given, also when the counter comes round.
    mgr.age_counter = std.math.maxInt(u32);
    mgr.note_on(60, 100, 2, -1);
    try std.testing.expect(pool.cold[0].age[0] != NO_NOTE_AGE);
    for (&pool.cold) |*chunk| {
        for (chunk.age) |age| try std.testing.expect(age != NO_NOTE_AGE);
    }
    // Nothing on its way out: the oldest.
    for (&pool.hot) |*chunk| {
        for (0..voice.CHUNK_SIZE) |s| chunk.env_stage[s] = .sustain;
    }
    try std.testing.expectEqual(@as(voice.VoiceIndex, 0), pool.steal_quietest());
}

test "AC-4: handle_midi parses 0x90 3C 7F as note_on(60, 127)" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.handle_midi(&[_]u8{ 0x90, 0x3C, 0x7F });

    try std.testing.expect(pool.hot[0].active[0]);
    try std.testing.expectEqual(@as(u8, 60), pool.cold[0].note[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), pool.hot[0].amplitude[0], 0.01);
}

test "handle_midi: velocity 0 triggers note_off" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.handle_midi(&[_]u8{ 0x90, 60, 100 }); // note on
    mgr.handle_midi(&[_]u8{ 0x90, 60, 0 }); // velocity 0 = note off

    try std.testing.expectEqual(voice.EnvStage.release, pool.hot[0].env_stage[0]);
}

test "handle_midi: 0x80 triggers note_off" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.handle_midi(&[_]u8{ 0x90, 60, 100 });
    mgr.handle_midi(&[_]u8{ 0x80, 60, 0 });

    try std.testing.expectEqual(voice.EnvStage.release, pool.hot[0].env_stage[0]);
}

test "midi_to_freq: A4 = 440Hz" {
    const freq = midi_to_freq(69);
    try std.testing.expectApproxEqAbs(@as(f32, 440.0), freq, 0.01);
}

test "midi_to_freq: C4 = ~261.6Hz" {
    const freq = midi_to_freq(60);
    try std.testing.expectApproxEqAbs(@as(f32, 261.626), freq, 0.1);
}

test "midi_to_freq: A3 = 220Hz" {
    const freq = midi_to_freq(57);
    try std.testing.expectApproxEqAbs(@as(f32, 220.0), freq, 0.01);
}

test "note_on sets correct phase_inc for A4" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.note_on(69, 100, 0, -1); // A4 = 440Hz

    const expected_inc: f32 = 440.0 / 44100.0;
    try std.testing.expectApproxEqAbs(expected_inc, pool.hot[0].phase_inc[0], 1e-6);
}

test "the same key again fades the old voice and takes a new one" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.note_on(60, 100, 0, -1);
    mgr.note_on(60, 100, 0, -1);

    // The first note fades out, the second has a voice of its own. Struck a
    // third time, the second fades too: one voice of a key sounds on.
    try std.testing.expectEqual(@as(u32, 2), mgr.active_count());
    try std.testing.expectEqual(voice.EnvStage.choke, pool.hot[0].env_stage[0]);
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[1]);
    mgr.note_on(60, 100, 0, -1);
    try std.testing.expectEqual(voice.EnvStage.choke, pool.hot[0].env_stage[1]);
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[2]);
    // Another layer has its own note of that key.
    mgr.note_on(60, 100, 1, -1);
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[2]);
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[3]);

    // A choke of the key ends all of them.
    mgr.choke(60, -1, -1);
    for (0..4) |s| try std.testing.expectEqual(voice.EnvStage.choke, pool.hot[0].env_stage[s]);
}

test "a choke finds its voices by key, by the id of the note, or both" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);
    mgr.note_on(60, 100, 0, 5); // slot 0
    mgr.note_on(64, 100, 0, 6); // slot 1
    mgr.note_on(62, 100, 0, -1); // slot 2: from MIDI, no id of its own
    const stage = &pool.hot[0].env_stage;

    // The key with the id of another note: not this one.
    mgr.choke(60, 99, -1);
    try std.testing.expectEqual(voice.EnvStage.attack, stage[0]);
    // An id alone: that note, and not the one that has no id.
    mgr.choke(null, 6, -1);
    try std.testing.expectEqual(voice.EnvStage.attack, stage[0]);
    try std.testing.expectEqual(voice.EnvStage.choke, stage[1]);
    try std.testing.expectEqual(voice.EnvStage.attack, stage[2]);
    // A key and an id, the voice of the key has none: found by its key.
    mgr.choke(62, 42, -1);
    try std.testing.expectEqual(voice.EnvStage.choke, stage[2]);
    // The key and its id.
    mgr.choke(60, 5, -1);
    try std.testing.expectEqual(voice.EnvStage.choke, stage[0]);

    // All sound off chokes, all notes off releases; a note-off does not take a fading voice back.
    mgr.note_on(70, 100, 0, -1); // slot 3
    mgr.note_on(71, 100, 0, -1); // slot 4
    mgr.handle_midi(&[_]u8{ 0xB0, 123, 0 });
    try std.testing.expectEqual(voice.EnvStage.release, stage[3]);
    try std.testing.expectEqual(voice.EnvStage.choke, stage[0]);
    mgr.handle_midi(&[_]u8{ 0xB0, 120, 0 });
    try std.testing.expectEqual(voice.EnvStage.choke, stage[3]);
    try std.testing.expectEqual(voice.EnvStage.choke, stage[4]);
    mgr.note_off(70);
    try std.testing.expectEqual(voice.EnvStage.choke, stage[3]);
}

test "note_off releases the sounding voice of a key and leaves a fading one alone" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.note_on(60, 100, 0, -1);
    // The second note-on of the key fades the first out and takes slot 1.
    mgr.note_on(60, 90, 0, -1);
    mgr.note_on(64, 80, 0, -1);

    mgr.note_off(60);

    // The first voice keeps fading out, the second goes into its release.
    try std.testing.expectEqual(voice.EnvStage.choke, pool.hot[0].env_stage[0]);
    try std.testing.expectEqual(voice.EnvStage.release, pool.hot[0].env_stage[1]);
    // Note 64 (slot 2) still in attack
    try std.testing.expectEqual(voice.EnvStage.attack, pool.hot[0].env_stage[2]);
}

test "age: first note_on has highest age (oldest → stolen first)" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    mgr.note_on(60, 100, 0, -1);
    mgr.note_on(64, 100, 0, -1);
    mgr.note_on(67, 100, 0, -1);

    // First allocated voice has highest age (steal_oldest finds max age)
    try std.testing.expect(pool.cold[0].age[0] > pool.cold[0].age[1]);
    try std.testing.expect(pool.cold[0].age[1] > pool.cold[0].age[2]);
}

test "benchmark: note_on allocation" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    // Warmup
    for (0..1000) |_| {
        pool.init();
        mgr.age_counter = 0;
        mgr.note_on(60, 100, 0, -1);
    }

    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        pool.init();
        mgr.age_counter = 0;
        var timer = try std.time.Timer.start();
        mgr.note_on(60, 100, 0, -1);
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&pool);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));

    const threshold: f64 = if (@import("builtin").mode == .Debug) 50000.0 else 2000.0;

    std.debug.print("\n  [WP-019] note_on allocation — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns\n", .{median_ns});
    std.debug.print("    Threshold: < {d:.0}ns (Issue #21: < 200ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(median_ns < threshold);
}

test "benchmark: note_off release" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    // Warmup
    for (0..1000) |_| {
        pool.init();
        mgr.age_counter = 0;
        mgr.note_on(60, 100, 0, -1);
        mgr.note_off(60);
    }

    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        pool.init();
        mgr.age_counter = 0;
        mgr.note_on(60, 100, 0, -1);
        var timer = try std.time.Timer.start();
        mgr.note_off(60);
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&pool);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));

    const threshold: f64 = if (@import("builtin").mode == .Debug) 50000.0 else 2000.0;

    std.debug.print("\n  [WP-019] note_off release — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns\n", .{median_ns});
    std.debug.print("    Threshold: < {d:.0}ns (Issue #21: < 100ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(median_ns < threshold);
}

test "benchmark: voice stealing (pool full)" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var mgr = VoiceManager.init(&pool, 44100.0);

    // Fill pool
    for (0..voice.MAX_VOICES) |i| {
        mgr.note_on(@intCast(i % 128), 100, @intCast(i / 128), -1);
    }

    // Warmup steal
    for (0..1000) |_| {
        mgr.note_on(72, 100, 0, -1);
    }

    const runs = 5;
    var times: [runs]u64 = undefined;
    for (&times) |*t| {
        var timer = try std.time.Timer.start();
        mgr.note_on(72, 100, 0, -1);
        t.* = timer.read();
        std.mem.doNotOptimizeAway(&pool);
    }
    std.mem.sortUnstable(u64, &times, {}, std.sort.asc(u64));
    const median_ns = @as(f64, @floatFromInt(times[runs / 2]));

    const threshold: f64 = if (@import("builtin").mode == .Debug) 50000.0 else 3000.0;

    std.debug.print("\n  [WP-019] voice stealing (pool full) — {d} Runs\n", .{runs});
    std.debug.print("    median: {d:.1}ns\n", .{median_ns});
    std.debug.print("    Threshold: < {d:.0}ns (Issue #21: < 500ns, angepasst: Laptop-Varianz)\n", .{threshold});

    try std.testing.expect(median_ns < threshold);
}

test "any_active sees every slot of every chunk" {
    var pool: voice.VoicePool = undefined;
    pool.init();
    var manager = VoiceManager.init(&pool, 48000.0);
    try std.testing.expect(!manager.any_active());
    for (0..voice.NUM_CHUNKS) |chunk| {
        for (0..voice.CHUNK_SIZE) |slot| {
            pool.hot[chunk].active[slot] = true;
            try std.testing.expect(manager.any_active());
            pool.hot[chunk].active[slot] = false;
            try std.testing.expect(!manager.any_active());
        }
    }
    manager.note_on(60, 100, 0, -1);
    try std.testing.expect(manager.any_active());
}

test "a new note starts with the filters of both channels at rest" {
    const pool = try std.testing.allocator.create(voice.VoicePool);
    defer std.testing.allocator.destroy(pool);
    pool.init();
    // What an earlier note left behind in every slot.
    for (&pool.cold) |*chunk| {
        for (0..voice.CHUNK_SIZE) |slot| {
            chunk.flt_state[slot] = .{0.25} ** 16;
            chunk.flt2_state[slot] = .{0.25} ** 4;
            chunk.flt_state_r[slot] = .{0.25} ** 16;
            chunk.flt2_state_r[slot] = .{0.25} ** 4;
        }
    }
    var mgr = VoiceManager.init(pool, 44100.0);
    mgr.note_on(60, 100, 0, -1);
    var started: usize = 0;
    for (&pool.hot, &pool.cold) |*hot, *cold| {
        for (0..voice.CHUNK_SIZE) |slot| {
            if (!hot.active[slot]) continue;
            started += 1;
            for (cold.flt_state[slot]) |v| try std.testing.expectEqual(@as(f64, 0.0), v);
            for (cold.flt2_state[slot]) |v| try std.testing.expectEqual(@as(f64, 0.0), v);
            for (cold.flt_state_r[slot]) |v| try std.testing.expectEqual(@as(f64, 0.0), v);
            for (cold.flt2_state_r[slot]) |v| try std.testing.expectEqual(@as(f64, 0.0), v);
        }
    }
    try std.testing.expect(started >= 1);
}

test "layers_active and active_count give what a look at every slot gives, for each slot alone and for many (#442)" {
    const pool = try std.testing.allocator.create(voice.VoicePool);
    defer std.testing.allocator.destroy(pool);
    pool.init();
    const mgr = VoiceManager.init(pool, 44100.0);
    const total = pool.hot.len * voice.CHUNK_SIZE;
    var prng = std.Random.DefaultPrng.init(442);
    const random = prng.random();
    for (0..total + 200) |round| {
        var layers: u8 = 0;
        var count: u32 = 0;
        for (&pool.hot, &pool.cold, 0..) |*hot, *cold, c| for (0..voice.CHUNK_SIZE) |slot| {
            const on = if (round < total) c * voice.CHUNK_SIZE + slot == round else random.boolean();
            cold.layer[slot] = @intCast(random.uintLessThan(usize, 4));
            hot.active[slot] = on;
            if (!on) continue;
            layers |= @as(u8, 1) << @intCast(cold.layer[slot]);
            count += 1;
        };
        try std.testing.expectEqual(layers, mgr.layers_active());
        try std.testing.expectEqual(count, mgr.active_count());
        try std.testing.expect(mgr.any_active() == (count > 0));
    }
}
