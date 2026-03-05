const std = @import("std");
const Grid = @import("grid.zig").Grid;
const Cell = @import("grid.zig").Cell;
const Color = @import("grid.zig").Color;
const Attrs = @import("grid.zig").Attrs;
const Parser = @import("parser.zig").Parser;
const Action = @import("parser.zig").Action;

pub const Cursor = struct {
    col: u16 = 0,
    row: u16 = 0,
    visible: bool = true,
    // Saved cursor (DECSC/DECRC)
    saved_col: u16 = 0,
    saved_row: u16 = 0,
};

pub const Charset = enum { ascii, drawing };

pub const Terminal = struct {
    grid: Grid,
    alt_grid: ?Grid = null,
    cursor: Cursor = .{},
    parser: Parser = .{},
    pen: PenState = .{},
    modes: Modes = .{},
    // Scroll region (1-indexed internally stored as 0-indexed)
    scroll_top: u16 = 0,
    scroll_bottom: u16 = 0, // 0 means "use rows - 1"
    dirty: DirtyTracker,
    allocator: std.mem.Allocator,
    // Callback for writing to PTY (e.g., for DSR responses)
    write_fn: ?*const fn (data: []const u8) void = null,
    // VT100 charset state
    charset_g0: Charset = .ascii,
    charset_g1: Charset = .ascii,
    active_charset: enum { g0, g1 } = .g0,
    // Clipboard callback (OSC 52) — data is base64, decoded by caller
    clipboard_fn: ?*const fn (data: [*]const u8, len: usize) void = null,
    // Window title (OSC 0/1/2)
    title_buf: [256]u8 = undefined,
    title_len: u16 = 0,

    const PenState = struct {
        fg: Color = .{},
        bg: Color = .{},
        attrs: Attrs = .{},
    };

    const Modes = struct {
        auto_wrap: bool = true,
        cursor_visible: bool = true,
        alt_screen: bool = false,
        bracketed_paste: bool = false,
        mouse_tracking: bool = false,
        mouse_sgr: bool = false,
        cursor_keys_app: bool = false, // DECCKM
        keypad_app: bool = false, // DECKPAM/DECKPNM
    };

    const DirtyTracker = struct {
        lines: []bool,
        any: bool = false,

        fn init(allocator: std.mem.Allocator, num_rows: u16) !DirtyTracker {
            const lines = try allocator.alloc(bool, num_rows);
            @memset(lines, true);
            return .{ .lines = lines, .any = true };
        }

        fn deinit(self: *DirtyTracker, allocator: std.mem.Allocator) void {
            allocator.free(self.lines);
        }

        fn markLine(self: *DirtyTracker, row: u16) void {
            if (row < self.lines.len) {
                self.lines[row] = true;
                self.any = true;
            }
        }

        fn markAll(self: *DirtyTracker) void {
            @memset(self.lines, true);
            self.any = true;
        }

        pub fn clearAll(self: *DirtyTracker) void {
            @memset(self.lines, false);
            self.any = false;
        }

        fn resize(self: *DirtyTracker, allocator: std.mem.Allocator, num_rows: u16) !void {
            allocator.free(self.lines);
            self.lines = try allocator.alloc(bool, num_rows);
            self.markAll();
        }
    };

    pub fn init(allocator: std.mem.Allocator, num_cols: u16, num_rows: u16) !Terminal {
        var grid = try Grid.init(allocator, num_cols, num_rows);
        errdefer grid.deinit();
        const dirty = try DirtyTracker.init(allocator, num_rows);
        return .{
            .grid = grid,
            .dirty = dirty,
            .scroll_bottom = num_rows - 1,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Terminal) void {
        self.grid.deinit();
        if (self.alt_grid) |*ag| ag.deinit();
        self.dirty.deinit(self.allocator);
    }

    /// Feed raw bytes from PTY into parser → terminal state.
    pub fn feed(self: *Terminal, data: []const u8) void {
        for (data) |byte| {
            if (self.parser.feed(byte)) |action| {
                self.handleAction(action);
            }
        }
    }

    fn handleAction(self: *Terminal, action: Action) void {
        switch (action) {
            .print => |cp| self.printChar(cp),
            .execute => |byte| self.executeControl(byte),
            .csi_dispatch => |csi| self.executeCsi(csi),
            .esc_dispatch => |esc| self.executeEsc(esc),
            .osc_dispatch => |osc| self.executeOsc(osc),
        }
    }

    fn activeCharset(self: *Terminal) Charset {
        return switch (self.active_charset) {
            .g0 => self.charset_g0,
            .g1 => self.charset_g1,
        };
    }

    fn cols(self: *Terminal) u16 {
        return self.grid.cols;
    }

    fn rows(self: *Terminal) u16 {
        return self.grid.rows;
    }

    fn scrollBottom(self: *Terminal) u16 {
        return if (self.scroll_bottom == 0) self.rows() - 1 else self.scroll_bottom;
    }

    /// VT100 DEC Special Graphics character set mapping (0x60-0x7E → Unicode)
    const drawing_map = blk: {
        var m = [_]u21{0} ** 128;
        m['j'] = 0x2518; // ┘
        m['k'] = 0x2510; // ┐
        m['l'] = 0x250C; // ┌
        m['m'] = 0x2514; // └
        m['n'] = 0x253C; // ┼
        m['q'] = 0x2500; // ─
        m['t'] = 0x251C; // ├
        m['u'] = 0x2524; // ┤
        m['v'] = 0x2534; // ┴
        m['w'] = 0x252C; // ┬
        m['x'] = 0x2502; // │
        m['a'] = 0x2592; // ▒
        m['f'] = 0x00B0; // °
        m['g'] = 0x00B1; // ±
        m['o'] = 0x23BA; // ⎺
        m['p'] = 0x23BB; // ⎻
        m['r'] = 0x23BC; // ⎼
        m['s'] = 0x23BD; // ⎽
        m['`'] = 0x25C6; // ◆
        m['~'] = 0x00B7; // ·
        m[','] = 0x2190; // ←
        m['+'] = 0x2192; // →
        m['.'] = 0x2193; // ↓
        m['-'] = 0x2191; // ↑
        m['h'] = 0x2592; // ▒
        m['i'] = 0x2603; // ☃
        m['0'] = 0x2588; // █
        m['y'] = 0x2264; // ≤
        m['z'] = 0x2265; // ≥
        m['{'] = 0x03C0; // π
        m['|'] = 0x2260; // ≠
        m['}'] = 0x00A3; // £
        break :blk m;
    };

    fn printChar(self: *Terminal, cp_raw: u21) void {
        // Apply charset mapping
        const cp = if (self.activeCharset() == .drawing and cp_raw >= 0x60 and cp_raw <= 0x7E)
            (if (drawing_map[cp_raw] != 0) drawing_map[cp_raw] else cp_raw)
        else
            cp_raw;
        const wide = isWide(cp);
        const width: u16 = if (wide) 2 else 1;

        // Auto-wrap: if cursor + char width exceeds right edge, wrap
        if (self.cursor.col + width > self.cols()) {
            if (self.modes.auto_wrap) {
                self.cursor.col = 0;
                self.linefeed();
            } else {
                self.cursor.col = self.cols() - width;
            }
        }

        const cell = self.grid.getCell(self.cursor.col, self.cursor.row);
        cell.char = cp;
        cell.fg = self.pen.fg;
        cell.bg = self.pen.bg;
        cell.attrs = self.pen.attrs;
        cell.wide = wide;
        cell.wide_spacer = false;

        self.dirty.markLine(self.cursor.row);
        self.cursor.col += 1;

        // Wide char: place spacer in the next cell
        if (wide and self.cursor.col < self.cols()) {
            const spacer = self.grid.getCell(self.cursor.col, self.cursor.row);
            spacer.char = 0;
            spacer.fg = self.pen.fg;
            spacer.bg = self.pen.bg;
            spacer.attrs = self.pen.attrs;
            spacer.wide = false;
            spacer.wide_spacer = true;
            self.cursor.col += 1;
        }
    }

    fn executeControl(self: *Terminal, byte: u8) void {
        switch (byte) {
            0x07 => {}, // BEL — ignore (no bell in a minimal terminal)
            0x08 => { // BS — backspace
                if (self.cursor.col > 0) self.cursor.col -= 1;
            },
            0x09 => { // HT — horizontal tab
                self.cursor.col = @min(self.cols() - 1, (self.cursor.col / 8 + 1) * 8);
            },
            0x0A, 0x0B, 0x0C => { // LF, VT, FF — all treated as newline
                self.linefeed();
            },
            0x0D => { // CR — carriage return
                self.cursor.col = 0;
            },
            0x0E => self.active_charset = .g1, // SO — switch to G1
            0x0F => self.active_charset = .g0, // SI — switch to G0
            else => {},
        }
    }

    fn linefeed(self: *Terminal) void {
        if (self.cursor.row >= self.scrollBottom()) {
            // At bottom of scroll region — scroll up
            if (self.scroll_top == 0 and self.scrollBottom() == self.rows() - 1) {
                self.grid.scrollUp();
                self.dirty.markAll();
            } else {
                self.grid.scrollUpRegion(self.scroll_top, self.scrollBottom());
                self.dirty.markAll();
            }
        } else {
            self.cursor.row += 1;
        }
    }

    fn executeCsi(self: *Terminal, csi: @import("parser.zig").CsiAction) void {
        if (csi.private_marker == '?') {
            self.executeCsiPrivate(csi);
            return;
        }

        switch (csi.final) {
            'A' => { // CUU — cursor up
                const n = csi.getParam(0, 1);
                self.cursor.row -|= n;
            },
            'B' => { // CUD — cursor down
                const n = csi.getParam(0, 1);
                self.cursor.row = @min(self.rows() - 1, self.cursor.row + n);
            },
            'C' => { // CUF — cursor forward
                const n = csi.getParam(0, 1);
                self.cursor.col = @min(self.cols() - 1, self.cursor.col + n);
            },
            'D' => { // CUB — cursor backward
                const n = csi.getParam(0, 1);
                self.cursor.col -|= n;
            },
            'E' => { // CNL — cursor next line
                const n = csi.getParam(0, 1);
                self.cursor.row = @min(self.rows() - 1, self.cursor.row + n);
                self.cursor.col = 0;
            },
            'F' => { // CPL — cursor previous line
                const n = csi.getParam(0, 1);
                self.cursor.row -|= n;
                self.cursor.col = 0;
            },
            'G' => { // CHA — cursor horizontal absolute
                const n = csi.getParam(0, 1);
                self.cursor.col = @min(self.cols() - 1, n -| 1);
            },
            'H', 'f' => { // CUP — cursor position
                const row = csi.getParam(0, 1);
                const col = csi.getParam(1, 1);
                self.cursor.row = @min(self.rows() - 1, row -| 1);
                self.cursor.col = @min(self.cols() - 1, col -| 1);
            },
            'J' => self.eraseDisplay(csi.getParam(0, 0)),
            'K' => self.eraseLine(csi.getParam(0, 0)),
            'L' => { // IL — insert lines
                const n = csi.getParam(0, 1);
                self.insertLines(n);
            },
            'M' => { // DL — delete lines
                const n = csi.getParam(0, 1);
                self.deleteLines(n);
            },
            'P' => { // DCH — delete characters
                const n = csi.getParam(0, 1);
                self.deleteChars(n);
            },
            '@' => { // ICH — insert characters
                const n = csi.getParam(0, 1);
                self.insertChars(n);
            },
            'X' => { // ECH — erase characters
                const n = csi.getParam(0, 1);
                self.eraseChars(n);
            },
            'd' => { // VPA — line position absolute
                const n = csi.getParam(0, 1);
                self.cursor.row = @min(self.rows() - 1, n -| 1);
            },
            'm' => self.executeSgr(csi),
            'n' => { // DSR — device status report
                if (csi.getParam(0, 0) == 6) {
                    // CPR — cursor position report
                    self.sendCursorPosition();
                }
            },
            'r' => { // DECSTBM — set scrolling region
                const top = csi.getParam(0, 1);
                const bot = csi.getParam(1, self.rows());
                self.scroll_top = top -| 1;
                self.scroll_bottom = @min(self.rows() - 1, bot - 1);
                self.cursor.col = 0;
                self.cursor.row = 0;
            },
            'S' => { // SU — scroll up
                const n = csi.getParam(0, 1);
                for (0..n) |_| {
                    self.grid.scrollUpRegion(self.scroll_top, self.scrollBottom());
                }
                self.dirty.markAll();
            },
            'T' => { // SD — scroll down
                const n = csi.getParam(0, 1);
                for (0..n) |_| {
                    self.grid.scrollDownRegion(self.scroll_top, self.scrollBottom());
                }
                self.dirty.markAll();
            },
            else => {}, // Unhandled CSI — ignore
        }
    }

    fn executeCsiPrivate(self: *Terminal, csi: @import("parser.zig").CsiAction) void {
        const mode = csi.getParam(0, 0);
        const set = csi.final == 'h';

        switch (mode) {
            1 => self.modes.cursor_keys_app = set, // DECCKM
            7 => self.modes.auto_wrap = set,
            25 => {
                self.modes.cursor_visible = set;
                self.cursor.visible = set;
            },
            1049 => { // Alternate screen buffer
                if (set) {
                    self.enterAltScreen();
                } else {
                    self.leaveAltScreen();
                }
            },
            1000, 1002, 1003 => self.modes.mouse_tracking = set,
            1006 => self.modes.mouse_sgr = set,
            2004 => self.modes.bracketed_paste = set,
            else => {},
        }
    }

    fn executeEsc(self: *Terminal, esc: @import("parser.zig").EscAction) void {
        // Handle charset designation: ESC ( X / ESC ) X
        if (esc.intermediates_len == 1) {
            switch (esc.intermediates[0]) {
                '(' => { // G0 charset
                    self.charset_g0 = if (esc.final == '0') .drawing else .ascii;
                    return;
                },
                ')' => { // G1 charset
                    self.charset_g1 = if (esc.final == '0') .drawing else .ascii;
                    return;
                },
                else => {},
            }
        }

        switch (esc.final) {
            '7' => { // DECSC — save cursor
                self.cursor.saved_col = self.cursor.col;
                self.cursor.saved_row = self.cursor.row;
            },
            '8' => { // DECRC — restore cursor
                self.cursor.col = self.cursor.saved_col;
                self.cursor.row = self.cursor.saved_row;
            },
            'D' => { // IND — index (move down, scroll if at bottom)
                self.linefeed();
            },
            'E' => { // NEL — next line
                self.cursor.col = 0;
                self.linefeed();
            },
            'M' => { // RI — reverse index
                if (self.cursor.row <= self.scroll_top) {
                    self.grid.scrollDownRegion(self.scroll_top, self.scrollBottom());
                    self.dirty.markAll();
                } else {
                    self.cursor.row -= 1;
                }
            },
            '=' => self.modes.keypad_app = true, // DECKPAM
            '>' => self.modes.keypad_app = false, // DECKPNM
            'c' => { // RIS — full reset
                self.reset();
            },
            else => {},
        }
    }

    fn executeOsc(self: *Terminal, osc: @import("parser.zig").OscAction) void {
        const data = osc.data[0..osc.len];
        // Find the ';' separator
        var sep: usize = 0;
        while (sep < data.len and data[sep] != ';') : (sep += 1) {}
        if (sep >= data.len) return;
        const cmd_str = data[0..sep];
        const cmd = std.fmt.parseInt(u16, cmd_str, 10) catch return;

        switch (cmd) {
            0, 1, 2 => {
                // Set window title
                const title = data[sep + 1 ..];
                const len = @min(title.len, self.title_buf.len);
                @memcpy(self.title_buf[0..len], title[0..len]);
                self.title_len = @intCast(len);
            },
            52 => {
                // OSC 52: clipboard set — format "52;<selection>;<base64-data>"
                const payload = data[sep + 1 ..];
                var sep2: usize = 0;
                while (sep2 < payload.len and payload[sep2] != ';') : (sep2 += 1) {}
                if (sep2 >= payload.len) return;
                const b64 = payload[sep2 + 1 ..];
                if (b64.len == 0) return;
                if (b64[0] == '?') return; // query — not supported
                if (self.clipboard_fn) |cb| {
                    cb(b64.ptr, b64.len);
                }
            },
            else => {},
        }
    }

    /// Construct an empty cell with current pen background.
    fn eraseCell(self: *Terminal) Cell {
        return .{ .bg = self.pen.bg };
    }

    fn eraseDisplay(self: *Terminal, mode: u16) void {
        const blank = self.eraseCell();
        switch (mode) {
            0 => { // Erase below (including cursor)
                self.eraseLine(0);
                var r = self.cursor.row + 1;
                while (r < self.rows()) : (r += 1) {
                    @memset(self.grid.getRow(r), blank);
                    self.dirty.markLine(r);
                }
            },
            1 => { // Erase above (including cursor)
                var r: u16 = 0;
                while (r < self.cursor.row) : (r += 1) {
                    @memset(self.grid.getRow(r), blank);
                    self.dirty.markLine(r);
                }
                self.eraseLine(1);
            },
            2, 3 => { // Erase all (3 = erase all + scrollback, we have no scrollback)
                self.grid.clear();
                self.dirty.markAll();
            },
            else => {},
        }
    }

    fn eraseLine(self: *Terminal, mode: u16) void {
        const row = self.grid.getRow(self.cursor.row);
        const blank = self.eraseCell();
        switch (mode) {
            0 => { // Erase to right (including cursor)
                @memset(row[self.cursor.col..], blank);
            },
            1 => { // Erase to left (including cursor)
                const end = @min(@as(usize, self.cursor.col) + 1, row.len);
                @memset(row[0..end], blank);
            },
            2 => { // Erase entire line
                @memset(row, blank);
            },
            else => {},
        }
        self.dirty.markLine(self.cursor.row);
    }

    fn insertLines(self: *Terminal, count: u16) void {
        const bot = self.scrollBottom();
        const blank = self.eraseCell();
        var n = count;
        while (n > 0) : (n -= 1) {
            self.grid.scrollDownRegion(self.cursor.row, bot);
            // scrollDownRegion clears the top row of the region; fill with pen bg
            @memset(self.grid.getRow(self.cursor.row), blank);
        }
        self.dirty.markAll();
    }

    fn deleteLines(self: *Terminal, count: u16) void {
        const bot = self.scrollBottom();
        const blank = self.eraseCell();
        var n = count;
        while (n > 0) : (n -= 1) {
            self.grid.scrollUpRegion(self.cursor.row, bot);
            // scrollUpRegion clears the bottom row; fill with pen bg
            @memset(self.grid.getRow(bot), blank);
        }
        self.dirty.markAll();
    }

    fn deleteChars(self: *Terminal, count: u16) void {
        const row = self.grid.getRow(self.cursor.row);
        const col = self.cursor.col;
        const n = @min(count, self.cols() - col);
        const src_start = col + n;
        if (src_start < self.cols()) {
            std.mem.copyForwards(Cell, row[col..self.cols() - n], row[src_start..self.cols()]);
        }
        @memset(row[self.cols() - n..], self.eraseCell());
        self.dirty.markLine(self.cursor.row);
    }

    fn insertChars(self: *Terminal, count: u16) void {
        const row = self.grid.getRow(self.cursor.row);
        const col = self.cursor.col;
        const n = @min(count, self.cols() - col);
        const dst_end = self.cols();
        if (col + n < dst_end) {
            std.mem.copyBackwards(Cell, row[col + n..dst_end], row[col..dst_end - n]);
        }
        @memset(row[col..col + n], self.eraseCell());
        self.dirty.markLine(self.cursor.row);
    }

    fn eraseChars(self: *Terminal, count: u16) void {
        const row = self.grid.getRow(self.cursor.row);
        const end = @min(@as(usize, self.cursor.col) + count, self.cols());
        @memset(row[self.cursor.col..end], self.eraseCell());
        self.dirty.markLine(self.cursor.row);
    }

    fn executeSgr(self: *Terminal, csi: @import("parser.zig").CsiAction) void {
        if (csi.params_len == 0) {
            // ESC[m — reset
            self.pen = .{};
            return;
        }

        var i: u8 = 0;
        while (i < csi.params_len) {
            const p = csi.params[i];
            switch (p) {
                0 => self.pen = .{},
                1 => self.pen.attrs.bold = true,
                2 => self.pen.attrs.dim = true,
                3 => self.pen.attrs.italic = true,
                4 => self.pen.attrs.underline = true,
                7 => self.pen.attrs.inverse = true,
                9 => self.pen.attrs.strikethrough = true,
                22 => { self.pen.attrs.bold = false; self.pen.attrs.dim = false; },
                23 => self.pen.attrs.italic = false,
                24 => self.pen.attrs.underline = false,
                27 => self.pen.attrs.inverse = false,
                29 => self.pen.attrs.strikethrough = false,
                // Standard foreground colors (30-37)
                30...37 => self.pen.fg = Color.fromIndex(@intCast(p - 30)),
                38 => {
                    i += 1;
                    self.parseSgrColor(csi, &i, true);
                    continue;
                },
                39 => self.pen.fg = .{},
                // Standard background colors (40-47)
                40...47 => self.pen.bg = Color.fromIndex(@intCast(p - 40)),
                48 => {
                    i += 1;
                    self.parseSgrColor(csi, &i, false);
                    continue;
                },
                49 => self.pen.bg = .{},
                // Bright foreground (90-97)
                90...97 => self.pen.fg = Color.fromIndex(@intCast(p - 90 + 8)),
                // Bright background (100-107)
                100...107 => self.pen.bg = Color.fromIndex(@intCast(p - 100 + 8)),
                else => {},
            }
            i += 1;
        }
    }

    fn parseSgrColor(self: *Terminal, csi: @import("parser.zig").CsiAction, i: *u8, is_fg: bool) void {
        if (i.* >= csi.params_len) return;
        const sub = csi.params[i.*];
        switch (sub) {
            5 => { // 256-color: 38;5;n or 48;5;n
                i.* += 1;
                if (i.* < csi.params_len) {
                    const idx: u8 = @intCast(@min(csi.params[i.*], 255));
                    const color = Color.fromIndex(idx);
                    if (is_fg) self.pen.fg = color else self.pen.bg = color;
                    i.* += 1;
                }
            },
            2 => { // 24-bit: 38;2;r;g;b or 48;2;r;g;b
                i.* += 1;
                if (i.* + 2 < csi.params_len) {
                    const r: u8 = @intCast(@min(csi.params[i.*], 255));
                    const g: u8 = @intCast(@min(csi.params[i.* + 1], 255));
                    const b: u8 = @intCast(@min(csi.params[i.* + 2], 255));
                    const color = Color.fromRgb(r, g, b);
                    if (is_fg) self.pen.fg = color else self.pen.bg = color;
                    i.* += 3;
                }
            },
            else => { i.* += 1; },
        }
    }

    fn enterAltScreen(self: *Terminal) void {
        if (self.modes.alt_screen) return;
        self.modes.alt_screen = true;
        // Save main grid, create alt grid
        self.alt_grid = self.grid;
        self.grid = Grid.init(self.allocator, self.cols(), self.rows()) catch return;
        self.cursor.col = 0;
        self.cursor.row = 0;
        self.dirty.markAll();
    }

    fn leaveAltScreen(self: *Terminal) void {
        if (!self.modes.alt_screen) return;
        self.modes.alt_screen = false;
        // Restore main grid
        self.grid.deinit();
        if (self.alt_grid) |ag| {
            self.grid = ag;
            self.alt_grid = null;
        }
        self.dirty.markAll();
    }

    fn sendCursorPosition(self: *Terminal) void {
        if (self.write_fn) |wf| {
            var buf: [32]u8 = undefined;
            const response = std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{ self.cursor.row + 1, self.cursor.col + 1 }) catch return;
            wf(response);
        }
    }

    fn reset(self: *Terminal) void {
        self.cursor = .{};
        self.pen = .{};
        self.modes = .{};
        self.scroll_top = 0;
        self.scroll_bottom = self.rows() - 1;
        self.charset_g0 = .ascii;
        self.charset_g1 = .ascii;
        self.active_charset = .g0;
        self.title_len = 0;
        self.grid.clear();
        self.dirty.markAll();
    }

    /// Resize terminal.
    pub fn resize(self: *Terminal, new_cols: u16, new_rows: u16) !void {
        try self.grid.resize(new_cols, new_rows);
        try self.dirty.resize(self.allocator, new_rows);
        self.scroll_top = 0;
        self.scroll_bottom = new_rows - 1;
        self.cursor.col = @min(self.cursor.col, new_cols -| 1);
        self.cursor.row = @min(self.cursor.row, new_rows -| 1);
    }
};

/// East Asian Width detection. Returns true for characters that occupy 2 cells.
/// Covers CJK Unified Ideographs, Hangul, Katakana/Hiragana wide forms,
/// fullwidth forms, and common emoji ranges.
fn isWide(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x115F) // Hangul Jamo
        or (cp >= 0x2E80 and cp <= 0x303E) // CJK Radicals, Kangxi, CJK Symbols
        or (cp >= 0x3040 and cp <= 0x33BF) // Hiragana, Katakana, CJK Compatibility
        or (cp >= 0x3400 and cp <= 0x4DBF) // CJK Unified Ideographs Extension A
        or (cp >= 0x4E00 and cp <= 0x9FFF) // CJK Unified Ideographs
        or (cp >= 0xA000 and cp <= 0xA4CF) // Yi Syllables, Yi Radicals
        or (cp >= 0xAC00 and cp <= 0xD7AF) // Hangul Syllables
        or (cp >= 0xF900 and cp <= 0xFAFF) // CJK Compatibility Ideographs
        or (cp >= 0xFE10 and cp <= 0xFE6F) // Vertical forms, CJK Compatibility Forms, Small Form Variants
        or (cp >= 0xFF01 and cp <= 0xFF60) // Fullwidth Latin, Halfwidth CJK punctuation
        or (cp >= 0xFFE0 and cp <= 0xFFE6) // Fullwidth signs
        or (cp >= 0x1F000 and cp <= 0x1FBFF) // Emoji and symbols
        or (cp >= 0x20000 and cp <= 0x3FFFF); // CJK Unified Ideographs Extensions B-G
}

// --- Tests ---

test "Terminal print and cursor" {
    var term = try Terminal.init(std.testing.allocator, 80, 24);
    defer term.deinit();

    term.feed("Hello");
    try std.testing.expectEqual(@as(u16, 5), term.cursor.col);
    try std.testing.expectEqual(@as(u16, 0), term.cursor.row);
    try std.testing.expectEqual(@as(u21, 'H'), term.grid.getCell(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'o'), term.grid.getCell(4, 0).char);
}

test "Terminal CR LF" {
    var term = try Terminal.init(std.testing.allocator, 80, 24);
    defer term.deinit();

    term.feed("AB\r\nCD");
    try std.testing.expectEqual(@as(u21, 'A'), term.grid.getCell(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'C'), term.grid.getCell(0, 1).char);
    try std.testing.expectEqual(@as(u21, 'D'), term.grid.getCell(1, 1).char);
}

test "Terminal CUP" {
    var term = try Terminal.init(std.testing.allocator, 80, 24);
    defer term.deinit();

    // ESC[5;10H — cursor to row 5, col 10
    term.feed("\x1b[5;10H");
    try std.testing.expectEqual(@as(u16, 4), term.cursor.row);
    try std.testing.expectEqual(@as(u16, 9), term.cursor.col);
}

test "Terminal erase line" {
    var term = try Terminal.init(std.testing.allocator, 80, 24);
    defer term.deinit();

    term.feed("ABCDE\x1b[3G\x1b[K");
    // Cursor at col 2, erase to right
    try std.testing.expectEqual(@as(u21, 'A'), term.grid.getCell(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'B'), term.grid.getCell(1, 0).char);
    try std.testing.expectEqual(@as(u21, 0), term.grid.getCell(2, 0).char);
}

test "Terminal SGR color" {
    var term = try Terminal.init(std.testing.allocator, 80, 24);
    defer term.deinit();

    // Set red foreground, print, then reset
    term.feed("\x1b[31mX\x1b[0m");
    const cell = term.grid.getCell(0, 0);
    try std.testing.expectEqual(@as(u21, 'X'), cell.char);
    try std.testing.expectEqual(Color.Kind.indexed, cell.fg.kind);
    try std.testing.expectEqual(@as(u8, 1), cell.fg.r); // index 1 = red
}
