const std = @import("std");
const Error = @import("error.zig").Error;

pub const DiagnosticCode = enum(u32) {
    not_step = 1,
    unexpected_eof = 2,
    invalid_encoding = 3,
    malformed_token = 4,
    value_out_of_range = 5,
    nesting_limit = 6,
    resource_limit = 7,
    unsupported_feature = 8,
    missing_section = 9,
    unsupported_schema = 10,
    unknown_entity = 100,
    abstract_entity = 101,
    attribute_count = 102,
    attribute_type = 103,
    required_value = 104,
    illegal_derived = 105,
    duplicate_id = 106,
    dangling_reference = 107,
    ambiguous_reference = 108,
    wrong_reference_target = 109,
    unsupported_validation_feature = 110,
    cancelled = 111,
    work_budget_exhausted = 112,
    duplicate_aggregate = 113,
    duplicate_unique = 114,
    /// A validation run stopped at its working-memory limit (budget v2 run control).
    memory_limit_exceeded = 115,
    reference_cycle = 116,
};

pub const DiagnosticPhase = enum(u8) { parse = 1, bind = 2, validate = 3 };
pub const Severity = enum(u8) { warning = 1, error_ = 2 };

pub const Diagnostic = struct {
    code: DiagnosticCode,
    phase: DiagnosticPhase,
    severity: Severity,
    byte_offset: ?u64 = null,
    byte_length: ?u64 = null,
    instance_id: ?u64 = null,
    attribute_path: ?[]const u8 = null,
    declared_schema_name: ?[]const u8 = null,
    schema_release: ?[]const u8 = null,
    rule_id: ?[]const u8 = null,
    message: []const u8,

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        if (self.attribute_path) |value| allocator.free(value);
        if (self.declared_schema_name) |value| allocator.free(value);
        if (self.schema_release) |value| allocator.free(value);
        if (self.rule_id) |value| allocator.free(value);
        allocator.free(self.message);
        self.* = undefined;
    }
};

pub fn codeForParserError(err: Error) DiagnosticCode {
    return switch (err) {
        error.NotStep => .not_step,
        error.UnexpectedEof => .unexpected_eof,
        error.InvalidEncoding => .invalid_encoding,
        error.MalformedToken => .malformed_token,
        error.ValueOutOfRange => .value_out_of_range,
        error.NestingLimit => .nesting_limit,
        error.ResourceLimit => .resource_limit,
        error.UnsupportedFeature => .unsupported_feature,
        error.MissingSection => .missing_section,
        error.UnsupportedSchema, error.UnknownSchema => .unsupported_schema,
        error.DuplicateId => .duplicate_id,
        error.UnknownRef => .dangling_reference,
        error.FileNotFound, error.AccessDenied, error.IsDir, error.BadPathName, error.IoError, error.FileTooBig, error.OutOfMemory => .resource_limit,
    };
}
