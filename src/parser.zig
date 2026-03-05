const std = @import("std");

/// VT Parser — Paul Williams state machine.
/// Pure function: feed(byte) → ?Action. No side effects, no allocations.

pub const MAX_PARAMS = 16;
pub const MAX_OSC = 8192;

pub const Action = union(enum) {
    /// Print a visible character
    print: u21,
    /// C0/C1 control character
    execute: u8,
    /// CSI dispatch: final char + params + intermediates
    csi_dispatch: CsiAction,
    /// ESC dispatch: final char + intermediates
    esc_dispatch: EscAction,
    /// OSC string complete
    osc_dispatch: OscAction,
};

pub const CsiAction = struct {
    final: u8,
    params: []const u16,
    params_len: u8,
    intermediates: [2]u8 = .{ 0, 0 },
    intermediates_len: u8 = 0,
    private_marker: u8 = 0,

    /// Get param at index with default value.
    pub fn getParam(self: CsiAction, idx: usize, default: u16) u16 {
        if (idx < self.params_len) {
            const v = self.params[idx];
            return if (v == 0) default else v;
        }
        return default;
    }
};

pub const EscAction = struct {
    final: u8,
    intermediates: [2]u8 = .{ 0, 0 },
    intermediates_len: u8 = 0,
};

pub const OscAction = struct {
    data: []const u8,
    len: u16,
};

const State = enum {
    ground,
    escape,
    escape_intermediate,
    csi_entry,
    csi_param,
    csi_intermediate,
    osc_string,
    // DCS/SOS/PM/APC — we ignore their content, just consume until ST
    dcs_passthrough,
};

pub const Parser = struct {
    state: State = .ground,
    params: [MAX_PARAMS]u16 = [_]u16{0} ** MAX_PARAMS,
    params_len: u8 = 0,
    intermediates: [2]u8 = .{ 0, 0 },
    intermediates_len: u8 = 0,
    private_marker: u8 = 0,
    osc_buf: [MAX_OSC]u8 = undefined,
    osc_len: u16 = 0,
    // ESC pending inside OSC/DCS string (for ESC \ ST terminator)
    esc_pending: bool = false,

    // UTF-8 decoding state
    utf8_buf: [4]u8 = undefined,
    utf8_idx: u3 = 0,
    utf8_remaining: u3 = 0,

    pub fn feed(self: *Parser, byte: u8) ?Action {
        // Handle UTF-8 multi-byte sequences in ground state
        if (self.utf8_remaining > 0) {
            return self.feedUtf8(byte);
        }

        // Handle ESC pending inside string states (OSC/DCS)
        if (self.esc_pending) {
            self.esc_pending = false;
            if (byte == '\\') {
                // ST — dispatch or end string
                if (self.state == .osc_string) {
                    self.state = .ground;
                    return .{ .osc_dispatch = .{
                        .data = &self.osc_buf,
                        .len = self.osc_len,
                    } };
                }
                self.state = .ground;
                return null;
            }
            // Not ST — the ESC starts a new escape sequence, abandon current string
            self.transitionEscape();
            return self.stateEscape(byte);
        }

        // In OSC/DCS string states, intercept ESC before anywhere transition
        if ((self.state == .osc_string or self.state == .dcs_passthrough) and byte == 0x1B) {
            self.esc_pending = true;
            return null;
        }

        // Anywhere transitions: these override current state
        switch (byte) {
            0x18, 0x1A => {
                self.state = .ground;
                return .{ .execute = byte };
            },
            0x1B => {
                self.transitionEscape();
                return null;
            },
            else => {},
        }

        return switch (self.state) {
            .ground => self.stateGround(byte),
            .escape => self.stateEscape(byte),
            .escape_intermediate => self.stateEscapeIntermediate(byte),
            .csi_entry => self.stateCsiEntry(byte),
            .csi_param => self.stateCsiParam(byte),
            .csi_intermediate => self.stateCsiIntermediate(byte),
            .osc_string => self.stateOscString(byte),
            .dcs_passthrough => self.stateDcsPassthrough(byte),
        };
    }

    fn stateGround(self: *Parser, byte: u8) ?Action {
        if (byte < 0x20) {
            // C0 control
            return .{ .execute = byte };
        }
        if (byte == 0x7F) {
            // DEL — ignore in ground
            return null;
        }
        // Printable ASCII or start of UTF-8
        if (byte < 0x80) {
            return .{ .print = @as(u21, byte) };
        }
        // UTF-8 lead byte
        return self.startUtf8(byte);
    }

    fn startUtf8(self: *Parser, byte: u8) ?Action {
        if (byte & 0xE0 == 0xC0) {
            self.utf8_buf[0] = byte;
            self.utf8_idx = 1;
            self.utf8_remaining = 1;
        } else if (byte & 0xF0 == 0xE0) {
            self.utf8_buf[0] = byte;
            self.utf8_idx = 1;
            self.utf8_remaining = 2;
        } else if (byte & 0xF8 == 0xF0) {
            self.utf8_buf[0] = byte;
            self.utf8_idx = 1;
            self.utf8_remaining = 3;
        } else {
            // Invalid UTF-8 lead, emit replacement
            return .{ .print = 0xFFFD };
        }
        return null;
    }

    fn feedUtf8(self: *Parser, byte: u8) ?Action {
        if (byte & 0xC0 != 0x80) {
            // Invalid continuation byte — emit replacement and reprocess
            self.utf8_remaining = 0;
            return .{ .print = 0xFFFD };
        }
        self.utf8_buf[self.utf8_idx] = byte;
        self.utf8_idx += 1;
        self.utf8_remaining -= 1;
        if (self.utf8_remaining == 0) {
            const len = self.utf8_idx;
            const cp = std.unicode.utf8Decode(self.utf8_buf[0..len]) catch return .{ .print = 0xFFFD };
            return .{ .print = cp };
        }
        return null;
    }

    fn transitionEscape(self: *Parser) void {
        self.state = .escape;
        self.intermediates_len = 0;
        self.intermediates = .{ 0, 0 };
    }

    fn stateEscape(self: *Parser, byte: u8) ?Action {
        switch (byte) {
            0x00...0x17, 0x19, 0x1C...0x1F => {
                return .{ .execute = byte };
            },
            '[' => {
                self.transitionCsiEntry();
                return null;
            },
            ']' => {
                self.state = .osc_string;
                self.osc_len = 0;
                return null;
            },
            'P', 'X', '^', '_' => {
                // DCS/SOS/PM/APC — consume until ST
                self.state = .dcs_passthrough;
                return null;
            },
            0x20...0x2F => {
                self.addIntermediate(byte);
                self.state = .escape_intermediate;
                return null;
            },
            0x7F => return null, // DEL ignore
            else => {
                if (byte >= 0x30 and byte <= 0x7E) {
                    self.state = .ground;
                    return .{ .esc_dispatch = .{
                        .final = byte,
                        .intermediates = self.intermediates,
                        .intermediates_len = self.intermediates_len,
                    } };
                }
                self.state = .ground;
                return null;
            },
        }
    }

    fn stateEscapeIntermediate(self: *Parser, byte: u8) ?Action {
        switch (byte) {
            0x00...0x17, 0x19, 0x1C...0x1F => {
                return .{ .execute = byte };
            },
            0x20...0x2F => {
                self.addIntermediate(byte);
                return null;
            },
            0x30...0x7E => {
                self.state = .ground;
                return .{ .esc_dispatch = .{
                    .final = byte,
                    .intermediates = self.intermediates,
                    .intermediates_len = self.intermediates_len,
                } };
            },
            0x7F => return null,
            else => {
                self.state = .ground;
                return null;
            },
        }
    }

    fn transitionCsiEntry(self: *Parser) void {
        self.state = .csi_entry;
        self.params = [_]u16{0} ** MAX_PARAMS;
        self.params_len = 0;
        self.intermediates_len = 0;
        self.intermediates = .{ 0, 0 };
        self.private_marker = 0;
    }

    fn stateCsiEntry(self: *Parser, byte: u8) ?Action {
        switch (byte) {
            0x00...0x17, 0x19, 0x1C...0x1F => {
                return .{ .execute = byte };
            },
            '?' => {
                self.private_marker = '?';
                self.state = .csi_param;
                return null;
            },
            '>' => {
                self.private_marker = '>';
                self.state = .csi_param;
                return null;
            },
            0x30...0x39 => {
                // Digit — start parameter
                self.params_len = 1;
                self.params[0] = byte - '0';
                self.state = .csi_param;
                return null;
            },
            ';' => {
                self.params_len = 2;
                self.state = .csi_param;
                return null;
            },
            0x20...0x2F => {
                self.addIntermediate(byte);
                self.state = .csi_intermediate;
                return null;
            },
            0x40...0x7E => {
                return self.dispatchCsi(byte);
            },
            0x7F => return null,
            else => {
                self.state = .ground;
                return null;
            },
        }
    }

    fn stateCsiParam(self: *Parser, byte: u8) ?Action {
        switch (byte) {
            0x00...0x17, 0x19, 0x1C...0x1F => {
                return .{ .execute = byte };
            },
            0x30...0x39 => {
                // Digit — accumulate parameter
                if (self.params_len == 0) self.params_len = 1;
                const idx = self.params_len - 1;
                if (idx < MAX_PARAMS) {
                    self.params[idx] = std.math.mul(u16, self.params[idx], 10) catch std.math.maxInt(u16);
                    self.params[idx] = std.math.add(u16, self.params[idx], byte - '0') catch std.math.maxInt(u16);
                }
                return null;
            },
            ';' => {
                if (self.params_len < MAX_PARAMS) {
                    self.params_len += 1;
                }
                return null;
            },
            ':' => {
                // Sub-parameter separator (e.g., SGR colon form) — treat like ';' for now
                if (self.params_len < MAX_PARAMS) {
                    self.params_len += 1;
                }
                return null;
            },
            0x20...0x2F => {
                self.addIntermediate(byte);
                self.state = .csi_intermediate;
                return null;
            },
            0x40...0x7E => {
                return self.dispatchCsi(byte);
            },
            0x7F => return null,
            else => {
                self.state = .ground;
                return null;
            },
        }
    }

    fn stateCsiIntermediate(self: *Parser, byte: u8) ?Action {
        switch (byte) {
            0x00...0x17, 0x19, 0x1C...0x1F => {
                return .{ .execute = byte };
            },
            0x20...0x2F => {
                self.addIntermediate(byte);
                return null;
            },
            0x40...0x7E => {
                return self.dispatchCsi(byte);
            },
            0x7F => return null,
            else => {
                self.state = .ground;
                return null;
            },
        }
    }

    fn stateOscString(self: *Parser, byte: u8) ?Action {
        switch (byte) {
            // ST = ESC \ — the ESC is handled by anywhere transition, then we get '\'
            // BEL terminates OSC
            0x07 => {
                self.state = .ground;
                return .{ .osc_dispatch = .{
                    .data = &self.osc_buf,
                    .len = self.osc_len,
                } };
            },
            // ESC followed by '\' — ESC caught by anywhere, but in osc_string
            // we need to handle ST (0x9C) too
            0x9C => {
                self.state = .ground;
                return .{ .osc_dispatch = .{
                    .data = &self.osc_buf,
                    .len = self.osc_len,
                } };
            },
            else => {
                if (self.osc_len < MAX_OSC) {
                    self.osc_buf[self.osc_len] = byte;
                    self.osc_len += 1;
                }
                return null;
            },
        }
    }

    fn stateDcsPassthrough(self: *Parser, byte: u8) ?Action {
        // Just consume until ST
        switch (byte) {
            0x07, 0x9C => {
                self.state = .ground;
                return null;
            },
            else => return null,
        }
    }

    fn dispatchCsi(self: *Parser, final: u8) Action {
        const action = Action{ .csi_dispatch = .{
            .final = final,
            .params = &self.params,
            .params_len = self.params_len,
            .intermediates = self.intermediates,
            .intermediates_len = self.intermediates_len,
            .private_marker = self.private_marker,
        } };
        self.state = .ground;
        return action;
    }

    fn addIntermediate(self: *Parser, byte: u8) void {
        if (self.intermediates_len < 2) {
            self.intermediates[self.intermediates_len] = byte;
            self.intermediates_len += 1;
        }
    }
};

// --- Tests ---

test "parse simple text" {
    var p = Parser{};
    const result = p.feed('A');
    try std.testing.expect(result != null);
    switch (result.?) {
        .print => |cp| try std.testing.expectEqual(@as(u21, 'A'), cp),
        else => return error.UnexpectedAction,
    }
}

test "parse CSI cursor move" {
    // ESC [ 10 ; 5 H
    var p = Parser{};
    try std.testing.expect(p.feed(0x1B) == null); // ESC
    try std.testing.expect(p.feed('[') == null); // CSI
    try std.testing.expect(p.feed('1') == null); // param
    try std.testing.expect(p.feed('0') == null);
    try std.testing.expect(p.feed(';') == null); // separator
    try std.testing.expect(p.feed('5') == null); // param
    const result = p.feed('H'); // final
    try std.testing.expect(result != null);
    switch (result.?) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'H'), csi.final);
            try std.testing.expectEqual(@as(u16, 10), csi.getParam(0, 1));
            try std.testing.expectEqual(@as(u16, 5), csi.getParam(1, 1));
        },
        else => return error.UnexpectedAction,
    }
}

test "parse SGR color" {
    // ESC [ 31 m — red foreground
    var p = Parser{};
    _ = p.feed(0x1B);
    _ = p.feed('[');
    _ = p.feed('3');
    _ = p.feed('1');
    const result = p.feed('m');
    try std.testing.expect(result != null);
    switch (result.?) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'm'), csi.final);
            try std.testing.expectEqual(@as(u16, 31), csi.getParam(0, 0));
        },
        else => return error.UnexpectedAction,
    }
}

test "parse DECSET" {
    // ESC [ ? 25 h — show cursor
    var p = Parser{};
    _ = p.feed(0x1B);
    _ = p.feed('[');
    _ = p.feed('?');
    _ = p.feed('2');
    _ = p.feed('5');
    const result = p.feed('h');
    try std.testing.expect(result != null);
    switch (result.?) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'h'), csi.final);
            try std.testing.expectEqual(@as(u8, '?'), csi.private_marker);
            try std.testing.expectEqual(@as(u16, 25), csi.getParam(0, 0));
        },
        else => return error.UnexpectedAction,
    }
}

test "parse CR LF" {
    var p = Parser{};
    const cr = p.feed(0x0D);
    try std.testing.expect(cr != null);
    switch (cr.?) {
        .execute => |b| try std.testing.expectEqual(@as(u8, 0x0D), b),
        else => return error.UnexpectedAction,
    }
}

test "parse UTF-8" {
    var p = Parser{};
    // '中' = U+4E2D = 0xE4 0xB8 0xAD
    try std.testing.expect(p.feed(0xE4) == null);
    try std.testing.expect(p.feed(0xB8) == null);
    const result = p.feed(0xAD);
    try std.testing.expect(result != null);
    switch (result.?) {
        .print => |cp| try std.testing.expectEqual(@as(u21, 0x4E2D), cp),
        else => return error.UnexpectedAction,
    }
}
