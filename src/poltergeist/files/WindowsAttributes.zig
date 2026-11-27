//! **The real Windows read-only attribute, not `Stat.permissions`** (task
//! 3493). On a real machine `attrib +R` was not seen by
//! `std.Io.File.Stat.permissions`: the file stayed editable, the atomic
//! write replaced it and the R attribute was lost. The standard library's
//! `Permissions.readOnly`/`setReadOnly` also do not compile on a Windows
//! target (they name `std.os.windows.FILE_ATTRIBUTE_READONLY`, which does not
//! exist there), so this module asks the platform directly.
//!
//! `GetFileAttributesW` is the Win32 call that answers exactly the question
//! (`FILE_ATTRIBUTE_READONLY`), and `windows.FILE.ATTRIBUTE` carries that bit
//! in Zig 0.16. **A query that fails is an error, never `false`**: a caller
//! must not read "I could not ask" as "it is writable".
//!
//! Only imported on Windows; POSIX keeps `Stat.permissions` (where the mode
//! bits are the answer).

const std = @import("std");
const windows = std.os.windows;

const INVALID_FILE_ATTRIBUTES: windows.DWORD = 0xFFFFFFFF;

extern "kernel32" fn GetFileAttributesW(
    lpFileName: [*:0]const u16,
) callconv(.winapi) windows.DWORD;

extern "kernel32" fn SetFileAttributesW(
    lpFileName: [*:0]const u16,
    dwFileAttributes: windows.DWORD,
) callconv(.winapi) windows.BOOL;

pub const Error = error{
    /// The path is not valid UTF-8 for Win32.
    InvalidUtf8,
    OutOfMemory,
    /// `GetFileAttributesW` answered INVALID_FILE_ATTRIBUTES (not found,
    /// access denied, or another Win32 failure). **Not `false`.**
    Unavailable,
};

/// Set or clear `FILE_ATTRIBUTE_READONLY` on the path. **For the tests**
/// (the product never makes a file read-only); the same Win32 call and the
/// same attribute bit the query reads.
pub fn setReadOnly(path: []const u8, read_only: bool) Error!void {
    const w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(w);
    const attr = GetFileAttributesW(w.ptr);
    if (attr == INVALID_FILE_ATTRIBUTES) return error.Unavailable;
    const bit: windows.DWORD = 0x00000001;
    const next = if (read_only) attr | bit else attr & ~bit;
    if (!SetFileAttributesW(w.ptr, next).toBool()) return error.Unavailable;
}

/// Whether the path carries `FILE_ATTRIBUTE_READONLY`.
pub fn readOnly(path: []const u8) Error!bool {
    const w = try std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, path);
    defer std.heap.page_allocator.free(w);
    const attr = GetFileAttributesW(w.ptr);
    if (attr == INVALID_FILE_ATTRIBUTES) return error.Unavailable;
    const bits: windows.FILE.ATTRIBUTE = @bitCast(attr);
    return bits.READONLY;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "3493: Windows asks the real attribute, and a failed query is not writable" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ro.txt", .data = "keep\n" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "ro.txt", testing.allocator);
    defer testing.allocator.free(path);
    const w = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, path);
    defer testing.allocator.free(w);

    const before = GetFileAttributesW(w.ptr);
    try testing.expect(before != INVALID_FILE_ATTRIBUTES);
    const readonly_bit: windows.DWORD = 0x00000001;
    try testing.expect(SetFileAttributesW(w.ptr, before | readonly_bit).toBool());
    try testing.expect(try readOnly(path));
    try testing.expect(SetFileAttributesW(w.ptr, before & ~readonly_bit).toBool());
    try testing.expect(!try readOnly(path));
    // A path that is not there is `Unavailable`, not `false`.
    try testing.expectError(error.Unavailable, readOnly("there-is-no-such-file-3493"));
}
