const std = @import("std");

// -- Quality Tiers (WP-187, #545) --------------------------------------------
// Ultra = same sound but better (less aliasing), NOT a different synth.
//
// What a tier does, and nothing more:
// - the wave warps of oscillator 1 (fold, clip, bitcrush ...) of the analog,
//   wavetable and phase distortion oscillators run at 1x (Eco), 2x (High) or
//   4x (Ultra). A note keeps the tier it started with: its oscillators are
//   delayed by the latency of the oversampler, 0, 23 or 34 samples, so that
//   oscillator 1 is heard with the rest (engine.zig, os_latency).
// - the distortion effect takes the tier for its own oversampling.
// Phase warps only move the lookup phase (the tables are mip-mapped) and
// need none.

pub const QualityTier = enum(u2) {
    eco = 0, // 1x everywhere
    high = 1, // 2x at non-linearities
    ultra = 2, // 4x at non-linearities
};

/// Convert a param value (f64, 0-2) to a QualityTier enum.
pub fn from_param(value: f64) QualityTier {
    const clamped = std.math.clamp(value, 0.0, 2.0);
    const rounded: u2 = @intFromFloat(@round(clamped)); // a host's automation passes between the tiers
    return @enumFromInt(rounded);
}

// -- Tests ------------------------------------------------------------------

test "quality tier enum has 3 values" {
    try std.testing.expectEqual(@as(u2, 0), @intFromEnum(QualityTier.eco));
    try std.testing.expectEqual(@as(u2, 1), @intFromEnum(QualityTier.high));
    try std.testing.expectEqual(@as(u2, 2), @intFromEnum(QualityTier.ultra));
}

test "quality from_param clamps correctly" {
    try std.testing.expectEqual(QualityTier.eco, from_param(0.0));
    try std.testing.expectEqual(QualityTier.high, from_param(1.0));
    try std.testing.expectEqual(QualityTier.ultra, from_param(2.0));
    try std.testing.expectEqual(QualityTier.ultra, from_param(5.0));
    try std.testing.expectEqual(QualityTier.eco, from_param(-1.0));
    // Between two tiers the nearer one, as the window shows it.
    try std.testing.expectEqual(QualityTier.ultra, from_param(1.9));
    try std.testing.expectEqual(QualityTier.eco, from_param(0.4));
}
