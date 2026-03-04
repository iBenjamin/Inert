const std = @import("std");

pub const Config = struct {
    font_family: ?[]const u8 = null,
    font_size: f64 = 14.0,
    bg_r: u8 = 0x1e,
    bg_g: u8 = 0x1e,
    bg_b: u8 = 0x2e,
    bg_a: f64 = 1.0,
    fg_r: u8 = 0xcc,
    fg_g: u8 = 0xcc,
    fg_b: u8 = 0xcc,
    shell: ?[]const u8 = null,

    pub fn load(allocator: std.mem.Allocator) Config {
        var config = Config{};
        const home = std.posix.getenv("HOME") orelse return config;
        var path_buf: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/.config/inert/config", .{home}) catch return config;

        const file = std.fs.openFileAbsolute(path, .{}) catch return config;
        defer file.close();

        var buf: [4096]u8 = undefined;
        const n = file.readAll(&buf) catch return config;
        const content = buf[0..n];

        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;

            if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
                const key = std.mem.trim(u8, trimmed[0..eq], " \t");
                const val = std.mem.trim(u8, trimmed[eq + 1..], " \t");
                config.applyKeyValue(allocator, key, val);
            }
        }
        return config;
    }

    fn applyKeyValue(self: *Config, allocator: std.mem.Allocator, key: []const u8, val: []const u8) void {
        if (std.mem.eql(u8, key, "font-family")) {
            self.font_family = allocator.dupe(u8, val) catch null;
        } else if (std.mem.eql(u8, key, "font-size")) {
            self.font_size = std.fmt.parseFloat(f64, val) catch 14.0;
        } else if (std.mem.eql(u8, key, "background")) {
            parseHexColor(val, &self.bg_r, &self.bg_g, &self.bg_b);
        } else if (std.mem.eql(u8, key, "foreground")) {
            parseHexColor(val, &self.fg_r, &self.fg_g, &self.fg_b);
        } else if (std.mem.eql(u8, key, "opacity")) {
            self.bg_a = std.fmt.parseFloat(f64, val) catch 1.0;
        } else if (std.mem.eql(u8, key, "shell")) {
            self.shell = allocator.dupe(u8, val) catch null;
        }
    }

    fn parseHexColor(val: []const u8, r: *u8, g: *u8, b: *u8) void {
        // Accept "#RRGGBB" or "RRGGBB"
        const hex = if (val.len > 0 and val[0] == '#') val[1..] else val;
        if (hex.len != 6) return;
        r.* = std.fmt.parseInt(u8, hex[0..2], 16) catch return;
        g.* = std.fmt.parseInt(u8, hex[2..4], 16) catch return;
        b.* = std.fmt.parseInt(u8, hex[4..6], 16) catch return;
    }
};
