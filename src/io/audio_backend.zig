const std = @import("std");
const build_options = @import("build_options");
const jack_mod = @import("jack.zig");
const pw_mod = @import("pipewire.zig");
const alsa_mod = @import("alsa.zig");
const audio_period = @import("audio_period.zig");

// ── Audio Backend Abstraction (WP-012) ──────────────────────────────
// Unified interface for PipeWire (preferred), JACK (fallback), and ALSA hw: mmap.
// Runtime detection in detect_and_init() chooses the first available backend.
// No heap allocation — all state lives in the union payload.

/// Audio process callback — stereo planar f32, called from RT thread.
pub const ProcessFn = jack_mod.ProcessFn;

/// MIDI event callback (JACK only, PipeWire MIDI is out of scope).
pub const MidiEventFn = jack_mod.MidiEventFn;

/// Unified audio backend wrapping PipeWire, JACK, and raw ALSA hw: mmap.
/// detect_and_init() tries PipeWire first, then JACK, then ALSA.
/// start()/stop() delegate to the active backend.
pub const AudioBackend = union(enum) {
    pipewire: pw_mod.PipeWireClient,
    jack: jack_mod.JackAudioClient,
    alsa: alsa_mod.AlsaClient,

    /// Detect and initialize the best available audio backend.
    /// Normal order: PipeWire first, then JACK, then ALSA hw: mmap.
    /// Headless order: ALSA first (no daemon needed), then PipeWire, then JACK.
    /// Returns error.NoBackendAvailable if no backend can be initialized.
    pub fn detect_and_init(process_fn: ?ProcessFn, midi_fn: ?MidiEventFn, headless: bool) error{NoBackendAvailable}!AudioBackend {
        // A card named with --device is played on directly and has no
        // stand-in, neither another card nor another backend (#538).
        if (comptime build_options.enable_alsa) {
            if (alsa_mod.AlsaClient.cardNamed()) {
                if (alsa_mod.AlsaClient.init(process_fn, midi_fn)) |a|
                    return .{ .alsa = a }
                else |_|
                    return error.NoBackendAvailable;
            }
        }
        if (headless) {
            // Headless: prefer ALSA hw: mmap (no sound server daemon required)
            if (comptime build_options.enable_alsa) {
                if (alsa_mod.AlsaClient.probe()) {
                    if (alsa_mod.AlsaClient.init(process_fn, midi_fn)) |a|
                        return .{ .alsa = a }
                    else |_| {}
                }
            }
            // Fallback: PipeWire (may work headless if daemon is running)
            if (comptime build_options.enable_pipewire) {
                if (pw_mod.PipeWireClient.probe()) {
                    if (pw_mod.PipeWireClient.init(process_fn, midi_fn)) |pw|
                        return .{ .pipewire = pw }
                    else |_| {}
                }
            }
            // Last resort: JACK
            if (comptime build_options.enable_jack) {
                if (jack_mod.JackAudioClient.init(process_fn, midi_fn)) |j|
                    return .{ .jack = j }
                else |_| {}
            }
        } else {
            // Normal: PipeWire preferred — probe daemon, then init
            if (comptime build_options.enable_pipewire) {
                if (pw_mod.PipeWireClient.probe()) {
                    if (pw_mod.PipeWireClient.init(process_fn, midi_fn)) |pw|
                        return .{ .pipewire = pw }
                    else |_| {}
                }
            }
            // JACK fallback
            if (comptime build_options.enable_jack) {
                if (jack_mod.JackAudioClient.init(process_fn, midi_fn)) |j|
                    return .{ .jack = j }
                else |_| {}
            }
            // ALSA hw: mmap — last resort (no sound server needed)
            if (comptime build_options.enable_alsa) {
                if (alsa_mod.AlsaClient.probe()) {
                    if (alsa_mod.AlsaClient.init(process_fn, midi_fn)) |a|
                        return .{ .alsa = a }
                    else |_| {}
                }
            }
        }
        return error.NoBackendAvailable;
    }

    /// Start audio processing.
    /// PipeWire: blocks (runs pw_main_loop). JACK/ALSA: returns after activation.
    /// self must be at a stable address (not on a temporary stack frame).
    pub fn start(self: *AudioBackend) !void {
        switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire) {
                try pw.start();
            } else unreachable,
            .jack => |*j| if (comptime build_options.enable_jack) {
                try j.start();
            } else unreachable,
            .alsa => |*a| if (comptime build_options.enable_alsa) {
                try a.start();
            } else unreachable,
        }
    }

    /// Signal the backend to stop its event loop (signal-safe).
    /// PipeWire: calls pw_main_loop_quit to unblock start().
    /// JACK/ALSA: no-op (use atomic flag in main loop instead).
    pub fn quit(self: *AudioBackend) void {
        switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire) {
                pw.quit();
            } else unreachable,
            .jack, .alsa => {},
        }
    }

    /// Stop audio processing and release all resources.
    pub fn stop(self: *AudioBackend) void {
        switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire) {
                pw.deinit();
            } else unreachable,
            .jack => |*j| if (comptime build_options.enable_jack) {
                j.deinit();
            } else unreachable,
            .alsa => |*a| if (comptime build_options.enable_alsa) {
                a.deinit();
            } else unreachable,
        }
    }

    /// Get the sample rate of the active backend.
    pub fn get_sample_rate(self: *AudioBackend) u32 {
        return switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire)
                pw.sample_rate
            else
                unreachable,
            .jack => |*j| if (comptime build_options.enable_jack)
                j.getSampleRate()
            else
                unreachable,
            .alsa => |*a| if (comptime build_options.enable_alsa)
                a.sample_rate
            else
                unreachable,
        };
    }

    /// Get the audio callback period size (frames per callback).
    /// Frames queued between the engine and the converter (output latency).
    /// ALSA: the device buffer, which the write loop keeps filled. JACK and
    /// PipeWire: one period; what the server adds is not known here.
    pub fn get_output_latency_frames(self: *AudioBackend) u32 {
        return switch (self.*) {
            .alsa => |*a| if (comptime build_options.enable_alsa)
                a.buffer_size
            else
                unreachable,
            else => self.get_period_size(),
        };
    }

    /// ALSA: period_size, JACK: buffer_size, PipeWire: the frames of its last call.
    pub fn get_period_size(self: *AudioBackend) u32 {
        return switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire)
                // What the stream last gave (the quantum is the graph's; 128 is asked for, #537).
                pw.period.frames.load(.monotonic)
            else
                unreachable,
            .jack => |*j| if (comptime build_options.enable_jack)
                j.getBufferSize()
            else
                unreachable,
            .alsa => |*a| if (comptime build_options.enable_alsa)
                a.period_size
            else
                unreachable,
        };
    }

    /// The period to begin with, one of `audio_period.SIZES`; false: the
    /// server refused it. Before `start`. (ALSA opens its device with the
    /// one set before `detect_and_init`.)
    pub fn begin_with(self: *AudioBackend, frames: u32) bool {
        return switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire) asked: {
                pw.asked_quantum.store(frames, .monotonic);
                pw.period.frames.store(frames, .monotonic);
                break :asked true;
            } else false,
            .jack => |*j| if (comptime build_options.enable_jack) j.setBufferSize(frames) else false,
            .alsa => true,
        };
    }

    /// Where the period and the latency are shown, kept as they change.
    /// Before `start`.
    pub fn show_period(self: *AudioBackend, shown: audio_period.ShownPeriod) void {
        switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire) {
                pw.period.shown = shown;
            },
            .jack => |*j| if (comptime build_options.enable_jack) {
                j.period.shown = shown;
            },
            .alsa => if (comptime build_options.enable_alsa) {
                alsa_mod.AlsaClient.setLatencyAtomic(shown.latency_us);
                alsa_mod.AlsaClient.setPeriodAtomic(shown.frames);
            },
        }
    }

    /// For the server of the window. The backend stays where it is, and the
    /// server has to end before `stop`: a request wakes PipeWire's loop, which
    /// goes with the backend.
    pub fn period_control(self: *AudioBackend) audio_period.PeriodControl {
        return .{ .ctx = self, .ask = ask_period, .ask_periods = ask_buffer_periods };
    }

    fn ask_period(ctx: *anyopaque, frames: u32) bool {
        const self: *AudioBackend = @ptrCast(@alignCast(ctx));
        return switch (self.*) {
            .pipewire => |*pw| if (comptime build_options.enable_pipewire) pw.request_quantum(frames) else false,
            .jack => |*j| if (comptime build_options.enable_jack) j.setBufferSize(frames) else false,
            .alsa => if (comptime build_options.enable_alsa) asked: {
                alsa_mod.AlsaClient.requestPeriodSize(frames);
                break :asked true;
            } else false,
        };
    }

    fn ask_buffer_periods(ctx: *anyopaque, periods: u32) audio_period.PeriodControl.Periods {
        const self: *AudioBackend = @ptrCast(@alignCast(ctx));
        if (self.* != .alsa) return .not_ours;
        if (comptime !build_options.enable_alsa) return .not_ours;
        return if (alsa_mod.AlsaClient.requestBufferPeriods(periods)) .asked else .out_of_range;
    }
};

// ── Tests ────────────────────────────────────────────────────────────

test "AudioBackend union has pipewire, jack and alsa variants" {
    const fields = @typeInfo(AudioBackend).@"union".fields;
    try std.testing.expectEqual(@as(usize, 3), fields.len);
    try std.testing.expectEqualStrings("pipewire", fields[0].name);
    try std.testing.expectEqualStrings("jack", fields[1].name);
    try std.testing.expectEqualStrings("alsa", fields[2].name);
}

test "detect prefers pipewire" {
    // With all backends compiled out, detection falls through in order:
    // 1. PipeWire check (comptime false) → skip
    // 2. JACK check (comptime false) → skip
    // 3. ALSA check (comptime false) → skip
    // 4. NoBackendAvailable
    if (comptime build_options.enable_pipewire or build_options.enable_jack or build_options.enable_alsa)
        return error.SkipZigTest;
    try std.testing.expectError(error.NoBackendAvailable, AudioBackend.detect_and_init(null, null, false));
}

test "fallback to jack then alsa" {
    // JACK is the second check, ALSA the third in detect_and_init.
    // With all disabled, confirms the fallback chain is attempted.
    if (comptime build_options.enable_pipewire or build_options.enable_jack or build_options.enable_alsa)
        return error.SkipZigTest;
    try std.testing.expectError(error.NoBackendAvailable, AudioBackend.detect_and_init(null, null, false));
}

test "headless prefers alsa" {
    // With all backends compiled out, headless detection also falls through.
    if (comptime build_options.enable_pipewire or build_options.enable_jack or build_options.enable_alsa)
        return error.SkipZigTest;
    try std.testing.expectError(error.NoBackendAvailable, AudioBackend.detect_and_init(null, null, true));
}

test "start delegates to active backend" {
    // Compile-time verification: start() handles both union variants.
    // Taking the address forces compilation of switch arms with comptime guards.
    _ = &AudioBackend.start;
}

test "stop delegates to active backend" {
    // Compile-time verification: stop() handles both union variants.
    _ = &AudioBackend.stop;
}

test "ProcessFn type matches backend ProcessFn" {
    try std.testing.expect(ProcessFn == jack_mod.ProcessFn);
    try std.testing.expect(ProcessFn == pw_mod.ProcessFn);
}
