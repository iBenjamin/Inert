const std = @import("std");
const posix = std.posix;

const c = @cImport({
    @cInclude("util.h");
    @cInclude("sys/ioctl.h");
    @cInclude("signal.h");
    @cInclude("sys/event.h");
    @cInclude("termios.h");
    @cInclude("stdlib.h");
});

pub const Pty = struct {
    master_fd: posix.fd_t,
    child_pid: posix.pid_t,

    pub fn spawn(shell: ?[*:0]const u8, cols: u16, rows: u16) !Pty {
        var ws: c.struct_winsize = .{
            .ws_col = cols,
            .ws_row = rows,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };

        var master_fd: posix.fd_t = undefined;
        const pid = c.forkpty(&master_fd, null, null, &ws);

        if (pid < 0) return error.ForkPtyFailed;

        if (pid == 0) {
            // Launch as login shell (-l) so PATH picks up homebrew etc.
            _ = c.setenv("TERM", "xterm-256color", 1);
            const sh = shell orelse getDefaultShell();
            const argv = [_:null]?[*:0]const u8{ sh, "-l" };
            const env = @as([*:null]const ?[*:0]const u8, @ptrCast(std.c.environ));
            _ = std.c.execve(sh, &argv, env);
            std.c._exit(1);
        }

        // Parent: set non-blocking
        const flags = std.c.fcntl(master_fd, std.c.F.GETFL);
        _ = std.c.fcntl(master_fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));

        return .{
            .master_fd = master_fd,
            .child_pid = pid,
        };
    }

    /// Read available bytes from PTY. Returns 0 on EOF.
    pub fn read(self: *Pty, buf: []u8) !usize {
        const n = posix.read(self.master_fd, buf) catch |err| switch (err) {
            error.WouldBlock => return 0,
            else => return err,
        };
        return n;
    }

    /// Write bytes to PTY (keyboard input).
    pub fn write(self: *Pty, data: []const u8) !void {
        var written: usize = 0;
        while (written < data.len) {
            const n = posix.write(self.master_fd, data[written..]) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            written += n;
        }
    }

    /// Notify PTY of terminal resize.
    pub fn resize(self: *Pty, cols: u16, rows: u16) !void {
        var ws: c.struct_winsize = .{
            .ws_col = cols,
            .ws_row = rows,
            .ws_xpixel = 0,
            .ws_ypixel = 0,
        };
        const TIOCSWINSZ_VAL: c_int = @bitCast(@as(c_uint, 0x80087467));
        if (std.c.ioctl(self.master_fd, TIOCSWINSZ_VAL, @intFromPtr(&ws)) < 0) {
            return error.IoctlFailed;
        }
    }

    pub fn deinit(self: *Pty) void {
        posix.close(self.master_fd);
        // Send SIGHUP to child
        _ = std.c.kill(self.child_pid, c.SIGHUP);
    }
};

fn getDefaultShell() [*:0]const u8 {
    if (std.c.getenv("SHELL")) |sh| return sh;
    return "/bin/zsh";
}
