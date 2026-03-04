const std = @import("std");

const c = @cImport({
    @cInclude("CoreText/CoreText.h");
    @cInclude("CoreGraphics/CoreGraphics.h");
    @cInclude("CoreFoundation/CoreFoundation.h");
});

pub const GlyphBitmap = struct {
    data: []u8,
    width: u32,
    height: u32,
    bearing_x: i32,
    bearing_y: i32,
    advance: f64,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *GlyphBitmap) void {
        self.allocator.free(self.data);
    }
};

pub const Font = struct {
    ct_font: c.CTFontRef,
    cell_width: f64,
    cell_height: f64,
    ascent: f64,
    descent: f64,
    leading: f64,
    size: f64,

    pub fn init(family_name: ?[]const u8, size: f64) !Font {
        const name_ref = blk: {
            if (family_name) |name| {
                break :blk c.CFStringCreateWithBytes(
                    null,
                    name.ptr,
                    @intCast(name.len),
                    c.kCFStringEncodingUTF8,
                    0, // not external representation
                );
            } else {
                // Default to Menlo
                break :blk c.CFStringCreateWithCString(null, "Menlo", c.kCFStringEncodingUTF8);
            }
        };
        defer if (name_ref) |r| c.CFRelease(r);

        const ct_font = c.CTFontCreateWithName(name_ref, size, null) orelse
            return error.FontCreationFailed;

        const ascent = c.CTFontGetAscent(ct_font);
        const descent = c.CTFontGetDescent(ct_font);
        const leading = c.CTFontGetLeading(ct_font);
        const cell_height = @ceil(ascent + descent + leading);

        // Measure cell width using "M" glyph
        const cell_width = measureMonospaceWidth(ct_font);

        return .{
            .ct_font = ct_font,
            .cell_width = cell_width,
            .cell_height = cell_height,
            .ascent = ascent,
            .descent = descent,
            .leading = leading,
            .size = size,
        };
    }

    pub fn deinit(self: *Font) void {
        c.CFRelease(self.ct_font);
    }

    /// Rasterize a single glyph to a grayscale bitmap.
    pub fn rasterizeGlyph(self: *Font, allocator: std.mem.Allocator, codepoint: u21) !GlyphBitmap {
        // Get glyph index for codepoint
        var chars: [2]u16 = undefined;
        var glyphs: [2]c.CGGlyph = undefined;
        const char_count: usize = if (codepoint >= 0x10000) 2 else 1;

        if (codepoint >= 0x10000) {
            // Surrogate pair
            const cp = codepoint - 0x10000;
            chars[0] = @intCast(0xD800 + (cp >> 10));
            chars[1] = @intCast(0xDC00 + (cp & 0x3FF));
        } else {
            chars[0] = @intCast(codepoint);
        }

        _ = c.CTFontGetGlyphsForCharacters(self.ct_font, &chars, &glyphs, @intCast(char_count));

        // Get glyph bounding rect and advance
        var bounding: c.CGRect = undefined;
        _ = c.CTFontGetBoundingRectsForGlyphs(self.ct_font, c.kCTFontOrientationDefault, &glyphs, &bounding, 1);

        var advance_cg: c.CGSize = undefined;
        _ = c.CTFontGetAdvancesForGlyphs(self.ct_font, c.kCTFontOrientationDefault, &glyphs, &advance_cg, 1);

        // Calculate bitmap dimensions with padding
        const bmp_width: u32 = @intFromFloat(@max(1.0, @ceil(bounding.size.width + 2.0)));
        const bmp_height: u32 = @intFromFloat(@max(1.0, @ceil(bounding.size.height + 2.0)));

        // Allocate grayscale bitmap
        const data = try allocator.alloc(u8, bmp_width * bmp_height);
        @memset(data, 0);

        // Create CGContext for rendering
        const color_space = c.CGColorSpaceCreateDeviceGray();
        defer c.CGColorSpaceRelease(color_space);

        const ctx = c.CGBitmapContextCreate(
            data.ptr,
            bmp_width,
            bmp_height,
            8,
            bmp_width,
            color_space,
            c.kCGImageAlphaNone,
        ) orelse {
            allocator.free(data);
            return error.ContextCreationFailed;
        };
        defer c.CGContextRelease(ctx);

        // Set up rendering
        c.CGContextSetGrayFillColor(ctx, 1.0, 1.0);
        c.CGContextSetAllowsFontSmoothing(ctx, true);
        c.CGContextSetShouldSmoothFonts(ctx, true);
        c.CGContextSetAllowsAntialiasing(ctx, true);
        c.CGContextSetShouldAntialias(ctx, true);

        // Position the glyph
        const origin_x = -bounding.origin.x + 1.0;
        const origin_y = -bounding.origin.y + 1.0;
        const position = c.CGPoint{ .x = origin_x, .y = origin_y };

        c.CTFontDrawGlyphs(self.ct_font, &glyphs, &position, 1, ctx);

        const bearing_x: i32 = @intFromFloat(@floor(bounding.origin.x));
        const bearing_y: i32 = @intFromFloat(@ceil(bounding.origin.y + bounding.size.height));

        return .{
            .data = data,
            .width = bmp_width,
            .height = bmp_height,
            .bearing_x = bearing_x,
            .bearing_y = bearing_y,
            .advance = advance_cg.width,
            .allocator = allocator,
        };
    }
};

fn measureMonospaceWidth(ct_font: c.CTFontRef) f64 {
    var ch: u16 = 'M';
    var glyph: c.CGGlyph = 0;
    _ = c.CTFontGetGlyphsForCharacters(ct_font, &ch, &glyph, 1);
    var advance: c.CGSize = undefined;
    _ = c.CTFontGetAdvancesForGlyphs(ct_font, c.kCTFontOrientationDefault, &glyph, &advance, 1);
    return @ceil(advance.width);
}
