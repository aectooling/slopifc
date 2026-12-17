const std = @import("std");
const builtin = @import("builtin");
const Cancellation = @import("slopifc").native_edit.session.Cancellation;
const posix = std.posix;
const windows = std.os.windows;

const uses_sigaction = switch (builtin.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos => true,
    else => false,
};

// A process runs one CLI command. Keep the initial reference for its lifetime
// so a console handler already dispatched on another thread can finish safely.
var cancellation: Cancellation = .{};

pub fn token() *Cancellation {
    return &cancellation;
}

pub const Scope = struct {
    previous: if (uses_sigaction) posix.Sigaction else void,

    pub fn init() !Scope {
        if (builtin.os.tag == .windows) {
            if (SetConsoleCtrlHandler(onConsoleControl, .TRUE) == .FALSE)
                return error.ConsoleControlHandlerFailed;
        } else if (uses_sigaction) {
            var previous: posix.Sigaction = undefined;
            posix.sigaction(.INT, &.{
                .handler = .{ .handler = onInterrupt },
                .mask = posix.sigemptyset(),
                .flags = 0,
            }, &previous);
            return .{ .previous = previous };
        }
        return .{ .previous = {} };
    }

    pub fn deinit(self: *const Scope) void {
        if (builtin.os.tag == .windows) {
            _ = SetConsoleCtrlHandler(onConsoleControl, .FALSE);
        } else if (uses_sigaction) {
            posix.sigaction(.INT, &self.previous, null);
        }
    }
};

fn onInterrupt(_: posix.SIG) callconv(.c) void {
    // Compare polls this flag. The handler cannot take the native job locks.
    cancellation.requested.store(1, .release);
}

fn onConsoleControl(event: windows.DWORD) callconv(.winapi) windows.BOOL {
    const ctrl_c_event = 0;
    const ctrl_break_event = 1;
    if (event != ctrl_c_event and event != ctrl_break_event) return .FALSE;
    cancellation.requested.store(1, .release);
    return .TRUE;
}

extern "kernel32" fn SetConsoleCtrlHandler(
    handler: *const fn (windows.DWORD) callconv(.winapi) windows.BOOL,
    add: windows.BOOL,
) callconv(.winapi) windows.BOOL;
