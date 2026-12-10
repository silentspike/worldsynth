//! SHA-256 with the SHA extension (#556), an object of its own.
//!
//! The product is built for x86-64-v3, which has no SHA extension, and the
//! standard library chooses SHA-NI only when it is compiled for it: the
//! content store hashed in software, 50 ms for 2 MB on the appliance whose
//! CPU has the extension. build.zig (sha256Object) builds this file for
//! x86-64-v3 with SHA, always for release; cas.zig calls it only when the
//! CPU has both.

const std = @import("std");

export fn worldsynth_sha256_ni(data: [*]const u8, len: usize, out: *[32]u8) callconv(.c) void {
    std.crypto.hash.sha2.Sha256.hash(data[0..len], out, .{});
}
