const std = @import("std");
const param = @import("param.zig");
const engine_zig = @import("engine.zig");
const host_keys = @import("host_keys.zig");
const mono_mod = @import("mono.zig");
const voice_mod_mod = @import("voice_mod.zig");
const voice = @import("../dsp/voice.zig");
const vm = @import("../dsp/voice_manager.zig");

const Engine = engine_zig.Engine;
const Part = engine_zig.Part;

// ── Where a note goes (#541) ─────────────────────────────────────────
// What comes from MIDI with MPE (the notes and the expressions of the
// member channels, the low bits of the velocity) and how a layer gives a
// note to its voices: in poly each note a voice of its own, in mono and
// legato the layer's one voice (mono.zig), with its velocity to full
// resolution, the pitch it glides from and its MPE channel. The engine's
// part: the calls (handle_midi_event, part_note).

/// What belongs to MPE, done; false for what goes on as before.
pub fn midi_mpe(eng: *Engine, data: []const u8) bool {
    if (data.len < 2) return false;
    const shared = &eng.part_at(0).params_local.values;
    const range = shared[@intFromEnum(param.ParamID.mpe_bend_range)];
    eng.mpe.bend_range = if (range == range) @floatCast(std.math.clamp(range, 0.0, 96.0)) else 48.0;
    switch (eng.mpe.handle(data, shared[@intFromEnum(param.ParamID.mpe_on)] >= 0.5)) {
        .pass => return false,
        .none => {},
        .note => |n| mpe_note(eng, n.on, n.channel, n.key, n.velocity, n.fine, n.member),
        .bend => |b| eng.voice_mod.channel_bend(&eng.voice_pool, b.channel, b.semitones),
        .pressure => |p| eng.voice_mod.channel_pressure_of(&eng.voice_pool, p.channel, p.value),
        .slide => |sl| eng.voice_mod.channel_slide(&eng.voice_pool, sl.channel, sl.value),
        .controllers_reset => |channels| {
            for (0..16) |k| {
                if (channels & @as(u16, 1) << @intCast(k) == 0) continue;
                eng.voice_mod.channel_bend(&eng.voice_pool, @intCast(k), 0.0);
                eng.voice_mod.channel_pressure_of(&eng.voice_pool, @intCast(k), 0.0);
            }
            return false; // and the wheels and the pedal
        },
        .zones_changed => {
            // The specification: a new zone lets every note go, and
            // the members bend 48 semitones again.
            eng.let_go_of_every_key();
            eng.voice_manager.all_notes_off();
            eng.set_param_rt_of(eng.part_at(0), @intFromEnum(param.ParamID.mpe_bend_range), 48.0);
        },
        .bend_range => |st| eng.set_param_rt_of(eng.part_at(0), @intFromEnum(param.ParamID.mpe_bend_range), st),
    }
    return true;
}

/// The slide of a member channel goes to its middle. Another channel's
/// controller 74 is any knob: it is not turned, nor learned from.
pub fn slide_rests(eng: *Engine, channel: u4) void {
    _ = midi_mpe(eng, &.{ 0xB0 | @as(u8, channel), 74, 64 });
}

/// A note on an MPE member channel, or one with the low bits of its
/// velocity (#541). Two channels may hold one key: the key stays held for
/// the layers until the last of them lets go, each note ends by its id.
pub fn mpe_note(eng: *Engine, on: bool, channel: u4, key: u7, velocity: u7, fine: f32, member: bool) void {
    eng.velocity_fine = fine;
    defer eng.velocity_fine = -1.0;
    if (!member) return midi_key(eng, on, channel, key, velocity);
    const bit = @as(u16, 1) << channel;
    if (!on and (eng.mpe_keys[key] | eng.mpe_sustained[key]) & bit == 0) {
        // Let go already, by "all notes off" or a new zone: the key may be
        // another keyboard's by now, and its note is not this channel's to end.
        if (eng.mpe_keys[key] != 0 or eng.host_book.plain[key].channel != channel) return;
        // Struck while MPE was off: an ordinary note-off.
        return midi_key(eng, false, channel, key, 0);
    }
    eng.pending_channel = channel;
    defer eng.pending_channel = voice_mod_mod.NO_CHANNEL;
    if (!on) return channel_off(eng, channel, key);
    eng.host_book.ids[key][channel] = -1;
    eng.pending_name = .{ .channel = channel };
    defer eng.pending_name = .{};
    eng.mpe_sustained[key] &= ~bit;
    eng.mpe_keys[key] |= bit;
    eng.key_event(true, key, velocity, vm.mpe_note_id(channel, key));
}

/// A key by MIDI outside MPE: one note, whatever its channel. MIDI has no
/// ids; where channels hold the key by notes of their own (a host's), the
/// note-off is for that of its channel, and for none where it has none.
pub fn midi_key(eng: *Engine, on: bool, channel: u4, key: u7, velocity: u7) void {
    if (!on and eng.mpe_keys[key] != 0) {
        if (eng.mpe_keys[key] & (@as(u16, 1) << channel) != 0) channel_off(eng, channel, key);
        return;
    }
    host_keys.plain_key(eng, on, key, velocity, .{ .channel = channel });
}

/// The note a channel holds on a key is let go. With the pedal down it
/// sounds on: the pedal holds the note of this channel, not the key, for
/// another channel may strike and let go the same key meanwhile.
pub fn channel_off(eng: *Engine, channel: u4, key: u7) void {
    const bit = @as(u16, 1) << channel;
    eng.mpe_keys[key] &= ~bit;
    if (eng.sustain_down) {
        eng.mpe_sustained[key] |= bit;
        return;
    }
    mpe_release(eng, channel, key);
}

/// The note of a channel on a key is let go: the key with it when no other
/// channel holds it, else that note's voices alone. The key is then still
/// down for its chord, the arpeggiator and the sequencer, and for the one
/// voice of a layer in mono.
pub fn mpe_release(eng: *Engine, channel: u4, key: u7) void {
    const id = vm.mpe_note_id(channel, key);
    if (eng.mpe_keys[key] == 0) return eng.key_event(false, key, 0, id);
    const layers = eng.key_layers[key];
    for (&eng.parts) |*part| {
        if (layers & (@as(u8, 1) << @intCast(part.index)) == 0) continue;
        if (eng.mono[part.index].mode == .poly) eng.voice_manager.note_off_note(key, @intCast(part.index), id);
    }
}

/// A note of a layer to its voices: from a key, a chord or the arpeggiator.
/// In mono and legato the layer's one voice takes it (mono.zig, #541).
pub fn part_note(eng: *Engine, part: *Part, on: bool, note: u7, velocity: u7, note_id: i32) void {
    const down = on and velocity > 0;
    // A key the tuning leaves out (a .kbm's 'x', or beyond the audible) plays nothing (#535).
    if (down and !eng.tuning.keys.plays(note)) return;
    const held = mono_mod.Held{ .key = note, .velocity = velocity, .velocity_fine = eng.velocity_fine, .note_id = note_id, .channel = eng.pending_channel, .name = eng.pending_name };
    const mode = mono_mod.mode_of(part.params_local.values[@intFromEnum(param.ParamID.voice_mode)]);
    const layer = &eng.mono[part.index];
    if (mode != layer.mode) {
        // The layer plays another way now, while keys may be held: what
        // it played is let go, so that no note is left without its
        // note-off (a poly note let go in mono, a mono voice in poly).
        eng.voice_manager.all_notes_off_in(@intCast(part.index));
        layer.forget();
        layer.voice = null;
        layer.mode = mode;
    }
    if (mode != .poly) return mono_note(eng, part, down, held, mode);
    // Poly: the keys are counted (a glide only for legato playing asks
    // whether another is held), and each note has a voice of its own.
    const legato = layer.held() > 0;
    _ = layer.key(down, held, .poly, .last, false);
    if (down) {
        const idx = eng.voice_manager.note_on_at(note, velocity, @intCast(part.index), note_id);
        host_keys.name_voice(eng, idx, held.name);
        eng.voice_mod.assign(idx, part.index, note, velocity, note_info(eng, part, held, legato));
        Engine.note_begins(part, velocity);
    } else {
        eng.voice_manager.note_off_note(note, @intCast(part.index), note_id);
    }
}

/// What a note brings to its voice (#541): its velocity to its full
/// resolution, the pitch it glides from, its MPE channel and what that
/// channel holds (MPE sends it before the note).
pub fn note_info(eng: *Engine, part: *const Part, held: mono_mod.Held, legato: bool) voice_mod_mod.NoteInfo {
    const v = &part.params_local.values;
    var info = voice_mod_mod.NoteInfo{ .velocity = held.velocity_fine };
    const only_legato = v[@intFromEnum(param.ParamID.glide_legato)] >= 0.5;
    if (v[@intFromEnum(param.ParamID.glide_time)] > 0.0 and (!only_legato or legato)) {
        info.glide_from = (&eng.voice_mod.parts[part.index]).last_pitch;
    }
    // A slide of the step sequencer (#540): from its note before, in its time.
    if (eng.pending_slide) |slide| {
        info.glide_from = eng.tuning.keys.key_semis(slide.from);
        info.glide_s = slide.seconds;
    }
    if (eng.pending_channel != voice_mod_mod.NO_CHANNEL) {
        const ch = &eng.mpe.channels[eng.pending_channel & 0x0F];
        info.channel = eng.pending_channel;
        info.bend_st = ch.bend * eng.mpe.bend_range;
        info.pressure = ch.pressure;
        info.slide = ch.slide;
    }
    return info;
}

/// A key in a layer in mono or legato: what mono.zig decides, done.
pub fn mono_note(eng: *Engine, part: *Part, down: bool, held: mono_mod.Held, mode: mono_mod.Mode) void {
    const layer = &eng.mono[part.index];
    const priority = mono_mod.priority_of(part.params_local.values[@intFromEnum(param.ParamID.mono_priority)]);
    switch (layer.key(down, held, mode, priority, mono_alive(eng, part))) {
        .none => {},
        .start => |start| {
            const idx = eng.voice_manager.note_on_at(start.held.key, start.held.velocity, @intCast(part.index), start.held.note_id);
            host_keys.name_voice(eng, idx, start.held.name);
            const loc = voice.VoicePool.voice_loc(idx);
            layer.voice = idx;
            layer.age = eng.voice_pool.cold[loc.chunk].age[loc.slot];
            eng.voice_mod.assign(idx, part.index, start.held.key, start.held.velocity, note_info(eng, part, start.held, start.legato));
            Engine.note_begins(part, start.held.velocity);
        },
        .move => |move| mono_move(eng, part, move.to, move.retrigger, move.legato),
        .release => eng.voice_manager.release_voice(@intCast(layer.voice.?)),
    }
}

/// Whether the mono voice of a layer still plays the layer's note.
pub fn mono_alive(eng: *Engine, part: *const Part) bool {
    const layer = &eng.mono[part.index];
    const idx = layer.voice orelse return false;
    const loc = voice.VoicePool.voice_loc(@intCast(idx));
    const hot = &eng.voice_pool.hot[loc.chunk];
    const cold = &eng.voice_pool.cold[loc.chunk];
    return hot.active[loc.slot] and cold.age[loc.slot] == layer.age and cold.layer[loc.slot] == part.index and
        hot.env_stage[loc.slot] != .choke;
}

/// The mono voice of a layer goes to another key: the same voice, its
/// pitch gliding there from where it sounds if a glide is set, its
/// envelopes started again from where they are if `retrigger`.
pub fn mono_move(eng: *Engine, part: *Part, to: mono_mod.Held, retrigger: bool, legato: bool) void {
    const layer = &eng.mono[part.index];
    const idx: voice.VoiceIndex = @intCast(layer.voice.?);
    eng.voice_manager.retarget(idx, to.key, to.velocity, to.note_id);
    host_keys.name_voice(eng, idx, to.name);
    const v = &part.params_local.values;
    const only_legato = v[@intFromEnum(param.ParamID.glide_legato)] >= 0.5;
    const glides = v[@intFromEnum(param.ParamID.glide_time)] > 0.0 and (!only_legato or legato);
    const velocity = if (to.velocity_fine > 0.0) to.velocity_fine else @as(f32, @floatFromInt(to.velocity)) / 127.0;
    var move = voice_mod_mod.Move{
        .note = to.key,
        .velocity = velocity,
        .retrigger = retrigger,
        .glide_from = if (glides) eng.voice_mod.pitch_of(idx) else null,
    };
    // A slide of the step sequencer (#540): from where the voice sounds, in its time.
    if (eng.pending_slide) |slide| {
        move.glide_from = eng.voice_mod.pitch_of(idx);
        move.glide_s = slide.seconds;
    }
    // The key's MPE channel (the finger that holds it): its expression is the voice's.
    if (to.channel != voice_mod_mod.NO_CHANNEL) {
        const ch = &eng.mpe.channels[to.channel & 0x0F];
        move.channel = to.channel;
        move.bend_st = ch.bend * eng.mpe.bend_range;
        move.pressure = ch.pressure;
        move.slide = ch.slide;
    }
    // Struck and moved before its first block: it starts on the new key,
    // with its velocity and its channel.
    if (eng.note_age[idx] != layer.age) return eng.voice_mod.move_before_start(idx, move);
    eng.voice_mod.move_to(idx, part.index, move);
    if (retrigger) Engine.note_begins(part, to.velocity);
}
