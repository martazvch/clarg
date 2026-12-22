const std = @import("std");
const Type = std.builtin.Type;
const Writer = std.Io.Writer;

const Proto = @import("proto.zig").Proto;
const ProtoError = @import("proto.zig").Error;
const utils = @import("utils.zig");
const Span = utils.Span;
const kebabFromSnake = utils.kebabFromSnake;
const snakeFromKebab = utils.snakeFromKebab;

const arg = @import("arg.zig");
const ArgError = arg.Error;
const Diag = @import("Diag.zig");

args: []const [:0]const u8,
current: usize,

const Self = @This();

const Error = error{
    ArgTooLong,
    AlreadyParsed,
    ExpectValue,
    WrongValueType,
    UnknownArg,
    NamedPositional,
    InvalidArg,
    ChainNonBool,
};

pub const AllErrors = Diag.Error || Error || ProtoError || ArgError;

pub var prog: []const u8 = "";

/// Parsing configuration
pub const Config = struct {
    /// Assignment operator (token between name and value)
    op: Op = .equal,
    /// Argument max size (count for both positional argument values and Args structure fields)
    max_size: usize = 128,

    pub const Op = enum {
        equal,
        colon,
        space,

        pub fn eq(self: Op, char: u8) bool {
            return switch (self) {
                .equal => char == '=',
                .colon => char == ':',
                .space => char == ' ',
            };
        }
    };
};

pub fn parse(Args: type, args: []const [:0]const u8, diag: *Diag, comptime config: Config) AllErrors!arg.ParsedArgs(Args) {
    prog = args[0];
    var parser: Self = .{ .args = args[1..], .current = 0 };
    return parser.parseCmd(Args, diag, config);
}

fn at(self: *const Self) []const u8 {
    return self.args[self.current];
}

fn prev(self: *const Self) []const u8 {
    return self.args[self.current - 1];
}

fn parseCmd(self: *Self, Args: type, diag: *Diag, comptime config: Config) AllErrors!arg.ParsedArgs(Args) {
    if (@typeInfo(Args) != .@"struct") {
        @compileError("Arguments type must be a structure");
    }

    try arg.checkArgs(Args, diag);

    const ParsedArgs = arg.ParsedArgs(Args);
    const ArgsProto = Proto(arg.ArgsWithHelp(Args));

    var options_started = false;
    var parsed_positional: usize = 0;
    var res = ParsedArgs{};
    var proto: ArgsProto = .{};
    const info = @typeInfo(arg.ArgsWithHelp(Args)).@"struct";

    cmd: {
        arg: while (self.current < self.args.len) {
            const arg_parsed = self.getNameAndValueRanges(config.op) catch |err| {
                try diag.print("Invalid argument '{s}'", .{self.prev()});
                return err;
            };
            const name = arg_parsed.name;
            const full_name = arg_parsed.full_name;

            // Scratch buffer that allow to manipulating names, switching from kebab case (cli args)
            // to snake case (structure field names)
            if (name.len > config.max_size) {
                try diag.print(
                    \\Argument '{s}' size is too big, current max length is {} but found {}
                    \\You can increase the limit with 'max_size' configuration field
                ,
                    .{ name, config.max_size, name.len },
                );
                return error.ArgTooLong;
            }

            // We don't use `arg.maxLen` because name can be either a field of Arg structure or
            // a positional argument that can be any length. We don't know yet
            var scratch_buf: [config.max_size]u8 = undefined;
            const scratch = scratch_buf[0..name.len];
            @memcpy(scratch, name);
            snakeFromKebab(scratch);

            if (!options_started and arg_parsed.is_cmd) {
                inline for (info.field_names, info.field_types, info.field_attrs) |fname, Field, attr| {
                    if (comptime arg.is(attr, Field, .cmd)) {
                        if (std.mem.eql(u8, fname, scratch)) {
                            @field(res, fname) = try self.parseCmd(Field.Declared, diag, config);
                            break :cmd;
                        }
                    }
                }
            }

            // Allow user to temporarly disable an argument
            if (std.mem.startsWith(u8, full_name, "-/") or std.mem.startsWith(u8, full_name, "--/")) {
                continue :arg;
            }

            options_started = true;

            // Chaining boolean flags like '-xzf'
            if (arg_parsed.is_short and scratch.len > 1) {
                for (scratch) |c| {
                    inline for (info.field_names, info.field_types, info.field_attrs) |fname, Field, attr| {
                        if (matchFieldShort(Field, attr, c)) {
                            try namedFieldStartsWithDash(full_name, diag);
                            try namedNotAlreadyDone(ArgsProto, proto, fname, full_name, diag);
                            try expectNonPositional(Field, attr, full_name, diag);

                            // If it's a boolean flag, no value needed
                            if (Field.Value != bool) {
                                try diag.print(
                                    "Can only chain boolean flags, but '-{s}' is of type '{s}'",
                                    .{ [1]u8{c}, arg.typeStr(Field) },
                                );
                                return error.ChainNonBool;
                            }

                            @field(res, fname) = true;
                        }
                    }
                }

                continue :arg;
            }

            inline for (info.field_names, info.field_types, info.field_attrs) |fname, Field, attr| {
                if (matchField(fname, Field, attr, scratch, arg_parsed.is_short)) {
                    try namedFieldStartsWithDash(full_name, diag);
                    try namedNotAlreadyDone(ArgsProto, proto, fname, full_name, diag);
                    try expectNonPositional(Field, attr, full_name, diag);

                    if (arg_parsed.value) |value| {
                        @field(res, fname) = argValue(Field.Value, value) catch {
                            try diag.print("Expect a value of type '{s}' for argument '{s}'", .{ arg.typeStr(Field), full_name });
                            return error.WrongValueType;
                        };
                    }
                    // If it's a boolean flag, no value needed
                    else if (Field.Value == bool) {
                        @field(res, fname) = true;
                    }
                    // If the value was needed
                    else if (arg.needsValue(Field)) {
                        try diag.print("Expect a value of type '{s}' for argument '{s}'", .{ arg.typeStr(Field), full_name });
                        return error.ExpectValue;
                    }

                    @field(proto.fields, fname).done = true;
                    continue :arg;
                }
            }

            // Positional
            var count: usize = 0;

            inline for (info.field_names, info.field_types, info.field_attrs) |fname, Field, attr| {
                if (attr.defaultValue(Field)) |def| {
                    if (def.positional) {
                        if (count == parsed_positional) {
                            @field(res, fname) = argValue(@field(Field, "Value"), name) catch {
                                try diag.print(
                                    "Expect a value of type '{s}' for positional argument '--{s}'",
                                    .{ arg.typeStr(Field), kebabFromSnake(fname) },
                                );
                                return error.WrongValueType;
                            };

                            parsed_positional += 1;
                            @field(proto.fields, fname).done = true;
                            continue :arg;
                        }

                        count += 1;
                    }
                }
            }

            try diag.print("Unknown argument '{s}'", .{full_name});
            return error.UnknownArg;
        }

        // We check only if help wasn't asked
        if (!@field(proto.fields, "help").done) {
            try proto.validate(diag);
        }
    }

    return res;
}

fn namedFieldStartsWithDash(name: []const u8, diag: *Diag) AllErrors!void {
    // If name matches one of Args's field, it must start with a '-'. We check because
    // it could be given without a dash (like a positional argument) but match an argument
    if (name[0] != '-') {
        try diag.print("Argument must start with '-' or '--', found '{s}'", .{name});
        return error.UnknownArg;
    }
}

fn namedNotAlreadyDone(T: type, proto: T, comptime field_name: []const u8, arg_name: []const u8, diag: *Diag) AllErrors!void {
    if (@field(proto.fields, field_name).done) {
        try diag.print("Already parsed argument '{s}' (or its long/short version)", .{arg_name});
        return error.AlreadyParsed;
    }
}

fn expectNonPositional(Field: type, comptime attr: Type.Struct.FieldAttributes, name: []const u8, diag: *Diag) AllErrors!void {
    // Check if it's a positional, can't use them by their name
    if (attr.defaultValue(Field)) |def| if (def.positional) {
        try diag.print("Can't use '{s}' by it's name as it's a positional argument", .{name});
        return error.NamedPositional;
    };
}

fn matchField(name: []const u8, ty: type, comptime attr: Type.Struct.FieldAttributes, arg_name: []const u8, short: bool) bool {
    if (short) {
        return matchFieldShort(ty, attr, arg_name[0]);
    }

    return std.mem.eql(u8, name, arg_name);
}

// Checks every fields of Args to see if they have a default value. Inside the default value,
// we check if the `short` field was given and try to match name against it
fn matchFieldShort(ty: type, comptime attr: Type.Struct.FieldAttributes, arg_name: u8) bool {
    if (attr.defaultValue(ty)) |def| {
        if (def.short) |short| {
            return short == arg_name;
        }
    }

    return false;
}

fn argValue(T: type, value: []const u8) error{TypeMismatch}!T {
    return switch (T) {
        i64 => std.fmt.parseInt(i64, value, 10) catch error.TypeMismatch,
        f64 => std.fmt.parseFloat(f64, value) catch error.TypeMismatch,
        []const u8 => value,
        else => switch (@typeInfo(T)) {
            .@"enum" => return std.meta.stringToEnum(T, value) orelse error.TypeMismatch,
            else => @panic("Unsupported value type: " ++ @typeName(T)),
        },
    };
}

const ParsedArgRes = struct {
    name: []const u8,
    full_name: []const u8,
    value: ?[]const u8,
    is_short: bool,
    is_cmd: bool,
};

fn advance(self: *Self) []const u8 {
    self.current += 1;
    return self.args[self.current - 1];
}

/// Modifies inplace the text to avoid allocation
fn getNameAndValueRanges(self: *Self, op: Config.Op) Error!ParsedArgRes {
    const State = enum { start, name, value };

    var dashes: usize = 0;
    var current: usize = 0;
    var full_name: []const u8 = undefined;
    var name: []const u8 = undefined;
    var name_start: usize = 0;
    var value: ?[]const u8 = null;

    var text = self.advance();

    s: switch (State.start) {
        .start => {
            // If we reached end of argument but still in start, it's an invalid arg
            if (current == text.len) {
                return error.InvalidArg;
            }

            if (text[current] != '-') {
                name_start = current;
                continue :s .name;
            }

            dashes += 1;
            current += 1;
            continue :s .start;
        },
        .name => {
            name = text[name_start..current];
            full_name = text[0..current];

            if (current == text.len) {
                if (op == .space and self.current < self.args.len) {
                    // If next starts with '-', it's an argument, not a value
                    if (self.at()[0] == '-') {
                        break :s;
                    }

                    current = 0;
                    text = self.advance();
                    continue :s .value;
                }

                break :s;
            }

            if (op.eq(text[current])) {
                current += 1;
                continue :s .value;
            }

            current += 1;
            continue :s .name;
        },
        .value => value = text[current..text.len],
    }

    return .{
        .name = name,
        .full_name = full_name,
        .value = value,
        .is_short = dashes == 1,
        .is_cmd = text[0] != '-',
    };
}
