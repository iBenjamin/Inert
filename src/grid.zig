const std = @import("std");

/// Packed color: 3 bytes data + 2-bit kind tag = 26 bits.
/// We store as 4 bytes for alignment.
pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    kind: Kind = .default,

    pub const Kind = enum(u2) {
        default = 0,
        indexed = 1,
        rgb = 2,
    };

    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.kind == b.kind;
    }

    pub fn fromIndex(idx: u8) Color {
        return .{ .r = idx, .g = 0, .b = 0, .kind = .indexed };
    }

    pub fn fromRgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b, .kind = .rgb };
    }
};

/// Cell attributes packed into a single byte.
pub const Attrs = packed struct {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
    inverse: bool = false,
    dim: bool = false,
    _pad: u2 = 0,
};

/// A single terminal cell. Target: ≤16 bytes, cache-line friendly.
/// char (4) + flags (1) + fg (4) + bg (4) + attrs (1) = 14 bytes + padding.
pub const Cell = struct {
    char: u21 = 0,
    wide: bool = false,
    wide_spacer: bool = false,
    fg: Color = .{},
    bg: Color = .{},
    attrs: Attrs = .{},

    pub fn clear(self: *Cell) void {
        self.* = .{};
    }
};

/// Grid: flat array, row-major, ring buffer for scrolling.
/// scroll_top is the index of the topmost visible row in the ring.
/// Row i on screen maps to cells[(scroll_top + i) % rows * cols .. +cols].
pub const Grid = struct {
    cells: []Cell,
    cols: u16,
    rows: u16,
    scroll_top: u16 = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16) !Grid {
        const total = @as(usize, cols) * @as(usize, rows);
        const cells = try allocator.alloc(Cell, total);
        @memset(cells, Cell{});
        return .{
            .cells = cells,
            .cols = cols,
            .rows = rows,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Grid) void {
        self.allocator.free(self.cells);
    }

    /// Get pointer to row `row` (0-indexed from top of visible area).
    pub fn getRow(self: *Grid, row: u16) []Cell {
        const actual = (@as(usize, self.scroll_top) + @as(usize, row)) % @as(usize, self.rows);
        const start = actual * @as(usize, self.cols);
        return self.cells[start..][0..self.cols];
    }

    /// Get pointer to a single cell.
    pub fn getCell(self: *Grid, col: u16, row: u16) *Cell {
        return &self.getRow(row)[col];
    }

    /// Clear a row to empty cells.
    pub fn clearRow(self: *Grid, row: u16) void {
        @memset(self.getRow(row), Cell{});
    }

    /// Scroll up by one line: advance scroll_top, clear the new bottom row.
    pub fn scrollUp(self: *Grid) void {
        self.scroll_top = @intCast((@as(usize, self.scroll_top) + 1) % @as(usize, self.rows));
        self.clearRow(self.rows - 1);
    }

    /// Scroll down by one line within a region [top..bottom].
    pub fn scrollDownRegion(self: *Grid, top: u16, bottom: u16) void {
        // Move rows down: copy from bottom-1 to top, each row down one.
        var r: u16 = bottom;
        while (r > top) : (r -= 1) {
            const src = self.getRow(r - 1);
            const dst = self.getRow(r);
            @memcpy(dst, src);
        }
        self.clearRow(top);
    }

    /// Scroll up within a region [top..bottom].
    pub fn scrollUpRegion(self: *Grid, top: u16, bottom: u16) void {
        var r: u16 = top;
        while (r < bottom) : (r += 1) {
            const src = self.getRow(r + 1);
            const dst = self.getRow(r);
            @memcpy(dst, src);
        }
        self.clearRow(bottom);
    }

    /// Resize grid. Allocates new buffer, copies what fits.
    pub fn resize(self: *Grid, new_cols: u16, new_rows: u16) !void {
        const total = @as(usize, new_cols) * @as(usize, new_rows);
        const new_cells = try self.allocator.alloc(Cell, total);
        @memset(new_cells, Cell{});

        // Copy existing content that fits
        const copy_rows = @min(self.rows, new_rows);
        const copy_cols = @min(self.cols, new_cols);
        for (0..copy_rows) |r| {
            const src = self.getRow(@intCast(r));
            const dst_start = r * @as(usize, new_cols);
            @memcpy(new_cells[dst_start..][0..copy_cols], src[0..copy_cols]);
        }

        self.allocator.free(self.cells);
        self.cells = new_cells;
        self.cols = new_cols;
        self.rows = new_rows;
        self.scroll_top = 0;
    }

    /// Clear entire grid.
    pub fn clear(self: *Grid) void {
        @memset(self.cells, Cell{});
        self.scroll_top = 0;
    }
};

// --- Tests ---

test "Cell size" {
    // Cell should be reasonably small
    try std.testing.expect(@sizeOf(Cell) <= 24);
}

test "Grid basic ops" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    // Write and read
    grid.getCell(0, 0).char = 'A';
    try std.testing.expectEqual('A', grid.getCell(0, 0).char);

    // Scroll up
    grid.getCell(0, 0).char = 'X';
    grid.scrollUp();
    // Old row 1 is now row 0
    try std.testing.expectEqual(@as(u21, 0), grid.getCell(0, grid.rows - 1).char);
}

test "Grid resize" {
    var grid = try Grid.init(std.testing.allocator, 80, 24);
    defer grid.deinit();

    grid.getCell(5, 3).char = 'Z';
    try grid.resize(40, 12);
    try std.testing.expectEqual('Z', grid.getCell(5, 3).char);
    try std.testing.expectEqual(@as(u16, 40), grid.cols);
    try std.testing.expectEqual(@as(u16, 12), grid.rows);
}
