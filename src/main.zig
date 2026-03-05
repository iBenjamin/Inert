const std = @import("std");
const Terminal = @import("terminal.zig").Terminal;
const Pty = @import("pty.zig").Pty;
const Grid = @import("grid.zig").Grid;

/// Opaque handle for C API.
const InertTerminal = struct {
    terminal: Terminal,
    pty: Pty,
    io_thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    mutex: std.Thread.Mutex = .{},
    allocator: std.mem.Allocator,
};

// C API functions — exported with C calling convention, no name mangling.

export fn inert_terminal_new(cols: u16, rows: u16) ?*InertTerminal {
    const allocator = std.heap.c_allocator;
    const handle = allocator.create(InertTerminal) catch return null;

    var terminal = Terminal.init(allocator, cols, rows) catch {
        allocator.destroy(handle);
        return null;
    };

    var pty = Pty.spawn(null, cols, rows) catch {
        terminal.deinit();
        allocator.destroy(handle);
        return null;
    };

    handle.* = .{
        .terminal = terminal,
        .pty = pty,
        .allocator = allocator,
    };

    // Start IO thread
    handle.io_thread = std.Thread.spawn(.{}, ioThreadFn, .{handle}) catch {
        pty.deinit();
        terminal.deinit();
        allocator.destroy(handle);
        return null;
    };

    return handle;
}

export fn inert_terminal_destroy(handle: ?*InertTerminal) void {
    const h = handle orelse return;
    h.running.store(false, .release);
    if (h.io_thread) |t| t.join();
    h.pty.deinit();
    h.terminal.deinit();
    h.allocator.destroy(h);
}

export fn inert_terminal_resize(handle: ?*InertTerminal, cols: u16, rows: u16) void {
    const h = handle orelse return;
    h.mutex.lock();
    defer h.mutex.unlock();
    h.terminal.resize(cols, rows) catch return;
    h.pty.resize(cols, rows) catch return;
}

export fn inert_terminal_key_input(handle: ?*InertTerminal, data: [*]const u8, len: usize) void {
    const h = handle orelse return;
    h.pty.write(data[0..len]) catch return;
}

/// Get pointer to cell data for rendering. Caller must hold lock.
export fn inert_terminal_lock(handle: ?*InertTerminal) void {
    const h = handle orelse return;
    h.mutex.lock();
}

export fn inert_terminal_unlock(handle: ?*InertTerminal) void {
    const h = handle orelse return;
    h.mutex.unlock();
}

/// Get pointer to raw cell array. Only valid between lock/unlock.
export fn inert_terminal_get_cells(handle: ?*InertTerminal) ?[*]const u8 {
    const h = handle orelse return null;
    return @ptrCast(h.terminal.grid.cells.ptr);
}

export fn inert_terminal_get_cols(handle: ?*InertTerminal) u16 {
    const h = handle orelse return 0;
    return h.terminal.grid.cols;
}

export fn inert_terminal_get_rows(handle: ?*InertTerminal) u16 {
    const h = handle orelse return 0;
    return h.terminal.grid.rows;
}

export fn inert_terminal_get_cursor_col(handle: ?*InertTerminal) u16 {
    const h = handle orelse return 0;
    return h.terminal.cursor.col;
}

export fn inert_terminal_get_cursor_row(handle: ?*InertTerminal) u16 {
    const h = handle orelse return 0;
    return h.terminal.cursor.row;
}

export fn inert_terminal_get_cursor_visible(handle: ?*InertTerminal) bool {
    const h = handle orelse return false;
    return h.terminal.cursor.visible;
}

export fn inert_terminal_get_scroll_top(handle: ?*InertTerminal) u16 {
    const h = handle orelse return 0;
    return h.terminal.grid.scroll_top;
}

export fn inert_terminal_is_dirty(handle: ?*InertTerminal) bool {
    const h = handle orelse return false;
    return h.terminal.dirty.any;
}

export fn inert_terminal_clear_dirty(handle: ?*InertTerminal) void {
    const h = handle orelse return;
    h.terminal.dirty.clearAll();
}

/// Query bracketed paste mode
export fn inert_terminal_get_bracketed_paste(handle: ?*InertTerminal) bool {
    const h = handle orelse return false;
    return h.terminal.modes.bracketed_paste;
}

/// Query cursor key application mode (DECCKM)
export fn inert_terminal_get_cursor_key_mode(handle: ?*InertTerminal) bool {
    const h = handle orelse return false;
    return h.terminal.modes.cursor_keys_app;
}

/// Get window title pointer (valid between lock/unlock)
export fn inert_terminal_get_title(handle: ?*InertTerminal) ?[*]const u8 {
    const h = handle orelse return null;
    if (h.terminal.title_len == 0) return null;
    return &h.terminal.title_buf;
}

/// Get window title length
export fn inert_terminal_get_title_len(handle: ?*InertTerminal) u16 {
    const h = handle orelse return 0;
    return h.terminal.title_len;
}

/// Mouse input for SGR mouse mode
export fn inert_terminal_mouse_input(handle: ?*InertTerminal, button: u8, col: u16, row: u16, pressed: bool) void {
    const h = handle orelse return;
    if (!h.terminal.modes.mouse_tracking) return;
    if (!h.terminal.modes.mouse_sgr) return;

    // SGR mouse: \e[<button;col;row;M (press) or m (release)
    var buf: [32]u8 = undefined;
    const suffix: u8 = if (pressed) 'M' else 'm';
    const response = std.fmt.bufPrint(&buf, "\x1b[<{d};{d};{d}{c}", .{ button, col + 1, row + 1, suffix }) catch return;
    h.pty.write(response) catch return;
}

/// Set clipboard callback for OSC 52 support
export fn inert_terminal_set_clipboard_fn(handle: ?*InertTerminal, cb: ?*const fn (data: [*]const u8, len: usize) void) void {
    const h = handle orelse return;
    h.terminal.clipboard_fn = cb;
}

fn ioThreadFn(handle: *InertTerminal) void {
    var buf: [4096]u8 = undefined;
    while (handle.running.load(.acquire)) {
        const n = handle.pty.read(&buf) catch break;
        if (n == 0) {
            // No data available — brief sleep to avoid busy-wait
            std.Thread.sleep(1_000_000); // 1ms
            continue;
        }
        handle.mutex.lock();
        handle.terminal.feed(buf[0..n]);
        handle.mutex.unlock();
    }
}

// Pull in tests from sub-modules
test {
    _ = @import("grid.zig");
    _ = @import("parser.zig");
    _ = @import("terminal.zig");
}
