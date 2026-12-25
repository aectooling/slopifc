//! All errors that can surface from the parser. Designed so callers can
//! switch on a single type and pick a user-facing message.

const std = @import("std");

pub const Error = error{
    /// The file didn't look like STEP at all (no `ISO-10303-21;` header).
    NotStep,
    /// Couldn't find the closing `ENDSEC;`/`END-ISO-10303-21;`.
    UnexpectedEof,
    /// A character couldn't be decoded in the source encoding.
    InvalidEncoding,
    /// Generic catch-all for malformed STEP tokens.
    MalformedToken,
    /// A valid token cannot be represented by the documented public type.
    ValueOutOfRange,
    /// Aggregate or typed-value nesting exceeded the documented parser limit.
    NestingLimit,
    /// A fixed parser capacity was exhausted without an allocator failure.
    ResourceLimit,
    /// The syntax is valid Part 21 but outside the supported exchange profile.
    UnsupportedFeature,
    /// A schema-dependent operation cannot bind the declared identifier.
    UnsupportedSchema,
    /// Two DATA records declared the same `#id`.
    DuplicateId,
    /// A reference (#NNN) didn't point to a real instance.
    UnknownRef,
    /// Required IFC structure (e.g. header) was missing.
    MissingSection,
    /// The file's FILE_SCHEMA() name isn't a schema we know about.
    UnknownSchema,
    /// File-system error: file not found, permission denied, etc.
    FileNotFound,
    AccessDenied,
    IsDir,
    BadPathName,
    IoError,
    /// The input file exceeded the size limit the caller passed to
    /// `readFileAlloc`. The CLI's default entry point (`parseFile`)
    /// no longer sets a limit, so this only fires for callers that pass
    /// one — typically the FFI shims or tests.
    FileTooBig,
    /// We ran out of memory mid-parse. Recoverable in principle; usually
    /// indicates the file is huge and we should retry with a bigger arena.
    OutOfMemory,
};

/// Turn a parser error into a one-line user-facing message.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        Error.NotStep => "not a STEP file (missing ISO-10303-21; header)",
        Error.UnexpectedEof => "unexpected end of file inside ISO-10303-21 data",
        Error.InvalidEncoding => "invalid character encoding (expected ASCII or BOM-marked UTF-8)",
        Error.MalformedToken => "malformed STEP token",
        Error.ValueOutOfRange => "STEP value is outside the supported range",
        Error.NestingLimit => "STEP aggregate nesting limit exceeded",
        Error.ResourceLimit => "parser resource limit exceeded",
        Error.UnsupportedFeature => "unsupported ISO 10303-21 feature",
        Error.UnsupportedSchema => "unsupported FILE_SCHEMA identifier",
        Error.DuplicateId => "duplicate STEP record id",
        Error.UnknownRef => "reference to unknown instance",
        Error.MissingSection => "required STEP section missing",
        Error.UnknownSchema => "unknown FILE_SCHEMA in header",
        Error.FileNotFound => "file not found",
        Error.AccessDenied => "permission denied",
        Error.IsDir => "path is a directory, not a file",
        Error.BadPathName => "the path is not valid",
        Error.IoError => "I/O error reading file",
        Error.FileTooBig => "input file exceeds the size limit passed to the reader",
        Error.OutOfMemory => "out of memory",
    };
}
