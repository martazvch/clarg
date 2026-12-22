const std = @import("std");
const help = @import("help.zig");

msg: [MAXLEN]u8,
len: usize,

const Self = @This();
const MAXLEN: usize = 2048;
pub const empty: Self = .{ .msg = undefined, .len = 0 };
pub const Error = std.Io.Writer.Error;

pub fn print(self: *Self, comptime fmt: []const u8, args: anytype) Error!void {
    var writer = std.Io.Writer.fixed(&self.msg);
    try writer.print(fmt, args);
    self.len = writer.end;
}

/// Gets diagnostic message
pub fn report(self: *const Self) []const u8 {
    return self.msg[0..self.len];
}

fn write(self: *const Self, writer: *std.Io.File.Writer) Error!void {
    try writer.interface.writeAll("\x1b[0;31mError:\x1b[0;37m ");
    try writer.interface.writeAll(self.report());
    try writer.interface.writeByte('\n');
}

/// Gets diagnostic's message written to file (can be stdout, stderr, any file, ...)
pub fn reportToFile(self: *const Self, io: std.Io, file: std.Io.File) Error!void {
    var writer = file.writer(io, &.{});
    try self.write(&writer);
    writer.flush() catch return error.WriteFailed;
}

/// Gets diagnostic's message and help written to file (can be stdout, stderr, any file, ...)
pub fn reportAndPrintHelpToFile(self: *const Self, Args: type, io: std.Io, file: std.Io.File) Error!void {
    var writer = file.writer(io, &.{});
    try self.write(&writer);
    try writer.interface.writeByte('\n');
    try help.help(Args, &writer.interface);
    writer.flush() catch return error.WriteFailed;
}
