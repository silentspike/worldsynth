const std = @import("std");
const clap_process = @import("clap_process.zig");
const voice = @import("../dsp/voice.zig");
const engine_mod = @import("../engine/engine.zig");
const host_keys = @import("../engine/host_keys.zig");

// ── The end of a host's note (CLAP NOTE_END) ────────────────────────
// A note lives on after its note-off, in its release. A host that
// modulates each note by itself keeps a voice of its own for it, and can
// let go of that voice only when the plugin says the note is over. This
// keeps the host's notes by their address and says so, once for each, when
// the last voice that plays it is silent and the note cannot sound again by
// itself: a held key whose voice was taken is over in a poly layer, and not
// in a mono one, which comes back to it.
//
// The notes of a chord and of the arpeggiator have no address of their own:
// the note of the key that started them ends when that key comes up.

/// A note as the host named it.
const Note = struct {
    key: u8,
    channel: i16,
    note_id: i32,
};

pub const NoteEnds = struct {
    notes: [CAPACITY]Note = undefined,
    count: usize = 0,
    /// The host took no more events: it has to be called again.
    waiting: bool = false,

    /// Between two callbacks each note here has a voice that sounds or a key
    /// down on its channel. (It was a key for each note, whatever its
    /// channel: the notes past 768 were never over for the host.)
    pub const CAPACITY = 128 * host_keys.CHANNELS + voice.MAX_VOICES;

    /// An event of the host, before the engine takes it.
    pub fn take(self: *NoteEnds, hdr: *const clap_process.clap_event_header_t, out: ?*const clap_process.clap_output_events_t) void {
        if (hdr.space_id != clap_process.CLAP_CORE_EVENT_SPACE_ID or hdr.type != clap_process.CLAP_EVENT_NOTE_ON) return;
        const event: *const clap_process.clap_event_note_t = @ptrCast(@alignCast(hdr));
        if (event.key < 0 or event.key > 127) return;
        const note = Note{ .key = @intCast(event.key), .channel = event.channel, .note_id = event.note_id };
        // A host without ids strikes the same address again: one note to it.
        for (self.notes[0..self.count]) |known| if (std.meta.eql(known, note)) return;
        if (self.count == CAPACITY) {
            // Only within one callback that strikes notes by the thousand:
            // over at once for the host, which would keep its voice for ever
            // otherwise. At sample 0, before whatever else goes out.
            if (out) |events| _ = push(events, note, 0);
            return;
        }
        self.notes[self.count] = note;
        self.count += 1;
    }

    /// Switched off, or reset: every voice is gone, and the host knows.
    pub fn forget(self: *NoteEnds) void {
        self.count = 0;
        self.waiting = false;
    }

    /// After a callback was rendered: each note that is over goes to the
    /// host, at the callback's last sample. What the host does not take
    /// stays for the next callback.
    pub fn report(self: *NoteEnds, engine: *const engine_mod.Engine, out: ?*const clap_process.clap_output_events_t, frames: u32) void {
        self.waiting = false;
        if (self.count == 0) return;
        const events = out orelse return;
        var kept: usize = 0;
        for (0..self.count) |i| {
            const note = self.notes[i];
            const returns = host_keys.may_return(engine, @intCast(note.key)) and
                host_keys.holds(engine, @intCast(note.key), .{ .id = note.note_id, .channel = note.channel });
            if (!returns and !sounds(engine, note)) {
                if (push(events, note, frames -| 1)) continue;
                self.waiting = true;
            }
            self.notes[kept] = note;
            kept += 1;
        }
        self.count = kept;
    }
};

/// Whether a voice plays the note, held or in its release.
fn sounds(engine: *const engine_mod.Engine, note: Note) bool {
    for (&engine.voice_pool.hot, &engine.voice_pool.cold) |*hot, *cold| {
        for (0..voice.CHUNK_SIZE) |s| {
            if (hot.active[s] and cold.note[s] == note.key and cold.host_id[s] == note.note_id and cold.host_channel[s] == note.channel) return true;
        }
    }
    return false;
}

fn push(out: *const clap_process.clap_output_events_t, note: Note, at: u32) bool {
    const event = clap_process.clap_event_note_t{
        .header = .{
            .size = @sizeOf(clap_process.clap_event_note_t),
            .time = at,
            .space_id = clap_process.CLAP_CORE_EVENT_SPACE_ID,
            .type = clap_process.CLAP_EVENT_NOTE_END,
            .flags = 0,
        },
        .note_id = note.note_id,
        .port_index = 0,
        .channel = note.channel,
        .key = note.key,
        .velocity = 0.0,
    };
    return out.try_push(out, &event.header);
}
