const std = @import("std");
const clap_process = @import("clap_process.zig");
const voice = @import("../dsp/voice.zig");
const engine_mod = @import("../engine/engine.zig");

// ── The end of a host's note (CLAP NOTE_END) ────────────────────────
// A note lives on after its note-off, in its release. A host that
// modulates each note by itself keeps a voice of its own for it, and can
// let go of that voice only when the plugin says the note is over. This
// keeps the host's notes by their address and says so, once for each,
// when its key is up and the last voice that plays it is silent.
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

    /// Each note here has a key that is down or a voice that sounds; a key
    /// more may come down for each in one callback.
    /// The list is cleared at the end of a callback: of more notes than this in
    /// one callback, the rest are not reported.
    const CAPACITY = 2 * 128 + voice.MAX_VOICES;

    /// An event of the host, before the engine takes it.
    pub fn take(self: *NoteEnds, hdr: *const clap_process.clap_event_header_t) void {
        if (hdr.space_id != clap_process.CLAP_CORE_EVENT_SPACE_ID or hdr.type != clap_process.CLAP_EVENT_NOTE_ON) return;
        const event: *const clap_process.clap_event_note_t = @ptrCast(@alignCast(hdr));
        if (event.key < 0 or event.key > 127) return;
        const note = Note{ .key = @intCast(event.key), .channel = event.channel, .note_id = event.note_id };
        // A host without ids strikes the same address again: one note to it.
        for (self.notes[0..self.count]) |known| if (std.meta.eql(known, note)) return;
        if (self.count == CAPACITY) return;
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
        var sounding = std.StaticBitSet(CAPACITY).initEmpty();
        for (&engine.voice_pool.hot, &engine.voice_pool.cold) |*hot, *cold| {
            for (0..voice.CHUNK_SIZE) |s| {
                if (!hot.active[s]) continue;
                for (self.notes[0..self.count], 0..) |note, i| {
                    if (note.key != cold.note[s] or note.note_id != cold.note_id[s] or note.channel != cold.host_channel[s]) continue;
                    sounding.set(i);
                    break;
                }
            }
        }
        var kept: usize = 0;
        for (0..self.count) |i| {
            const note = self.notes[i];
            const held = engine.key_layers[note.key] != 0 and engine.key_note_id[note.key] == note.note_id and engine.key_channel[note.key] == note.channel;
            if (!held and !sounding.isSet(i)) {
                if (push(events, note, frames -| 1)) continue;
                self.waiting = true;
            }
            self.notes[kept] = note;
            kept += 1;
        }
        self.count = kept;
    }
};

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
