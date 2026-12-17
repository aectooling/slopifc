//! Primitive ABI status and target traits, independent of memory and descriptors.

const builtin = @import("builtin");

pub const is_wasm = builtin.target.cpu.arch.isWasm();

pub const Status = enum(i32) {
    ok = 0,
    invalid_handle = -1,
    invalid_state = -2,
    invalid_argument = -3,
    out_of_memory = -4,
    parse = -5,
    unsupported_projection = -6,
    range = -7,
    abi_version = -8,
    internal = -9,
    conversion = -10,
    geometry = -11,
    invalid_topology = 98,
    invalid_brep_geometry = 99,
    brep_encoding_unavailable = 100,
};
