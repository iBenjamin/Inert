import Cocoa
import Metal
import QuartzCore

// MARK: - GPU Data Types

// Text instance: 16 bytes. Sent per visible glyph only.
// Byte 15 flags: bit0=wide, bit1=underline, bit2=strikethrough
struct GlyphInstance {
    var gridX: UInt16       // 0: grid column
    var gridY: UInt16       // 2: grid row
    var atlasX: UInt16      // 4: atlas pixel X
    var atlasY: UInt16      // 6: atlas pixel Y
    var glyphW: UInt16      // 8: glyph pixel width
    var glyphH: UInt16      // 10: glyph pixel height
    var fgR: UInt8          // 12
    var fgG: UInt8          // 13
    var fgB: UInt8          // 14
    var flags: UInt8        // 15: bit0=wide, bit1=underline, bit2=strikethrough
}

// Uniforms: 80 bytes (16-byte aligned for float4x4)
struct Uniforms {
    // Orthographic projection matrix (top-left origin, Y-down)
    var proj: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
    var cellW: Float
    var cellH: Float
    var gridCols: UInt16
    var gridRows: UInt16
    var _pad: UInt32 = 0
}

// MARK: - Glyph Atlas

final class GlyphAtlas {
    let texture: MTLTexture
    private(set) var cache: [UInt64: (UInt16, UInt16)] = [:]
    private var nextX: Int = 0
    private var nextY: Int = 0
    private var rowHeight: Int
    private var atlasWidth: Int
    private var atlasHeight: Int
    let glyphW: Int
    let glyphH: Int

    private let ctFont: CTFont
    let primaryFont: NSFont
    let boldFont: NSFont
    let italicFont: NSFont
    let boldItalicFont: NSFont
    private var fallbackCache: [UInt32: NSFont] = [:]
    private let scale: CGFloat

    init(device: MTLDevice, font: NSFont, cellWidth: CGFloat, cellHeight: CGFloat, scale: CGFloat) {
        self.primaryFont = font
        self.ctFont = font as CTFont
        self.boldFont = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold)
        let fm = NSFontManager.shared
        self.italicFont = fm.convert(font, toHaveTrait: .italicFontMask)
        self.boldItalicFont = fm.convert(self.boldFont, toHaveTrait: .italicFontMask)
        self.scale = scale
        self.atlasWidth = 1024
        self.atlasHeight = 1024
        self.glyphW = Int(ceil(cellWidth * scale))
        self.glyphH = Int(ceil(cellHeight * scale))
        self.rowHeight = glyphH

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: atlasWidth,
            height: atlasHeight,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .managed
        self.texture = device.makeTexture(descriptor: desc)!

        prerenderSpecialGlyphs(cellWidth: cellWidth, cellHeight: cellHeight)
    }

    /// Returns true if codepoint is a pre-rendered special glyph (Powerline/Box-drawing).
    /// These use primaryFont key regardless of font fallback.
    private func isSpecialGlyph(_ cp: UInt32) -> Bool {
        return (cp >= 0xE0B0 && cp <= 0xE0B6) || (cp >= 0x2500 && cp <= 0x257F)
    }

    func lookup(_ codepoint: UInt32, font: CTFont, wide: Bool) -> (UInt16, UInt16, Int)? {
        let f = isSpecialGlyph(codepoint) ? primaryFont as CTFont : font
        let fontKey = UInt64(UInt(bitPattern: ObjectIdentifier(f as AnyObject)))
        let wBit: UInt64 = wide ? 1 : 0
        let key = (fontKey &<< 21) ^ UInt64(codepoint) ^ (wBit &<< 63)
        if let uv = cache[key] {
            let w = wide ? glyphW * 2 : glyphW
            return (uv.0, uv.1, w)
        }
        return nil
    }

    @discardableResult
    func rasterize(codepoint: UInt32, font drawFont: CTFont, cellWidth: CGFloat, cellHeight: CGFloat, wide: Bool) -> (UInt16, UInt16, Int) {
        let f = isSpecialGlyph(codepoint) ? primaryFont as CTFont : drawFont
        let fontKey = UInt64(UInt(bitPattern: ObjectIdentifier(f as AnyObject)))
        let wBit: UInt64 = wide ? 1 : 0
        let key = (fontKey &<< 21) ^ UInt64(codepoint) ^ (wBit &<< 63)
        let pixW = wide ? glyphW * 2 : glyphW
        if let cached = cache[key] { return (cached.0, cached.1, pixW) }

        if nextX + pixW > atlasWidth {
            nextX = 0
            nextY += rowHeight
        }
        if nextY + glyphH > atlasHeight {
            nextX = 0
            nextY = 0
            cache.removeAll()
        }

        let uv = (UInt16(nextX), UInt16(nextY))
        cache[key] = uv

        var bitmapData = [UInt8](repeating: 0, count: pixW * glyphH)

        let colorSpace = CGColorSpace(name: CGColorSpace.linearGray)!
        guard let ctx = CGContext(
            data: &bitmapData,
            width: pixW, height: glyphH,
            bitsPerComponent: 8, bytesPerRow: pixW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            nextX += pixW
            return (uv.0, uv.1, pixW)
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))

        var glyph: CGGlyph = 0
        if codepoint <= 0xFFFF {
            var unichar = UniChar(codepoint)
            CTFontGetGlyphsForCharacters(f, &unichar, &glyph, 1)
        } else {
            let cp = codepoint - 0x10000
            var unichars: [UniChar] = [UniChar(0xD800 + (cp >> 10)), UniChar(0xDC00 + (cp & 0x3FF))]
            var glyphs: [CGGlyph] = [0, 0]
            CTFontGetGlyphsForCharacters(f, &unichars, &glyphs, 2)
            glyph = glyphs[0]
        }

        let nsFontForDraw = f as NSFont
        var pos = CGPoint(x: 0, y: cellHeight - nsFontForDraw.ascender)
        CTFontDrawGlyphs(f, &glyph, &pos, 1, ctx)

        let region = MTLRegion(origin: MTLOrigin(x: nextX, y: nextY, z: 0),
                               size: MTLSize(width: pixW, height: glyphH, depth: 1))
        texture.replace(region: region, mipmapLevel: 0, withBytes: &bitmapData, bytesPerRow: pixW)

        nextX += pixW
        return (uv.0, uv.1, pixW)
    }

    /// Get styled font variant for bold/italic.
    func styledFont(bold: Bool, italic: Bool) -> NSFont {
        switch (bold, italic) {
        case (true, true): return boldItalicFont
        case (true, false): return boldFont
        case (false, true): return italicFont
        case (false, false): return primaryFont
        }
    }

    func fontForCharacter(_ scalar: Unicode.Scalar) -> NSFont {
        if scalar.value < 0x80 { return primaryFont }
        if let cached = fallbackCache[scalar.value] { return cached }

        let swiftStr = String(scalar)
        var utf16 = Array(swiftStr.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        if CTFontGetGlyphsForCharacters(ctFont, &utf16, &glyphs, utf16.count) {
            fallbackCache[scalar.value] = primaryFont
            return primaryFont
        }

        let cfStr = swiftStr as CFString
        let fallback = CTFontCreateForString(ctFont, cfStr, CFRange(location: 0, length: CFStringGetLength(cfStr)))
        let nsFallback = fallback as NSFont
        let name = nsFallback.fontName.lowercased()
        if name.contains("emoji") || name.contains("color") {
            fallbackCache[scalar.value] = primaryFont
            return primaryFont
        }
        fallbackCache[scalar.value] = nsFallback
        return nsFallback
    }

    // MARK: - Special glyph pre-rendering

    private func prerenderSpecialGlyphs(cellWidth: CGFloat, cellHeight: CGFloat) {
        for cp: UInt32 in [0xE0B0, 0xE0B1, 0xE0B2, 0xE0B3, 0xE0B4, 0xE0B6] {
            prerenderSpecialGlyph(codepoint: cp, cellWidth: cellWidth, cellHeight: cellHeight)
        }
        for cp: UInt32 in 0x2500...0x257F {
            prerenderSpecialGlyph(codepoint: cp, cellWidth: cellWidth, cellHeight: cellHeight)
        }
    }

    private func prerenderSpecialGlyph(codepoint: UInt32, cellWidth: CGFloat, cellHeight: CGFloat) {
        if nextX + glyphW > atlasWidth {
            nextX = 0
            nextY += rowHeight
        }
        if nextY + glyphH > atlasHeight { return }

        let uv = (UInt16(nextX), UInt16(nextY))
        let fontKey = UInt64(UInt(bitPattern: ObjectIdentifier(primaryFont as AnyObject)))
        let key = (fontKey &<< 21) ^ UInt64(codepoint)
        cache[key] = uv

        var bitmapData = [UInt8](repeating: 0, count: glyphW * glyphH)

        let colorSpace = CGColorSpace(name: CGColorSpace.linearGray)!
        guard let ctx = CGContext(
            data: &bitmapData,
            width: glyphW, height: glyphH,
            bitsPerComponent: 8, bytesPerRow: glyphW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            nextX += glyphW
            return
        }

        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
        ctx.setStrokeColor(CGColor(gray: 1.0, alpha: 1.0))
        ctx.setLineWidth(1.0)
        ctx.setLineCap(.square)

        let cw = cellWidth, ch = cellHeight
        let midX = cw / 2, midY = ch / 2

        if codepoint >= 0xE0B0 && codepoint <= 0xE0B6 {
            drawPowerlineToContext(ctx: ctx, codepoint: codepoint, w: cw, h: ch, midY: midY)
        } else if codepoint >= 0x2500 && codepoint <= 0x257F {
            drawBoxToContext(ctx: ctx, codepoint: codepoint, w: cw, h: ch, midX: midX, midY: midY)
        }

        let region = MTLRegion(origin: MTLOrigin(x: nextX, y: nextY, z: 0),
                               size: MTLSize(width: glyphW, height: glyphH, depth: 1))
        texture.replace(region: region, mipmapLevel: 0, withBytes: &bitmapData, bytesPerRow: glyphW)
        nextX += glyphW
    }

    private func drawPowerlineToContext(ctx: CGContext, codepoint: UInt32, w: CGFloat, h: CGFloat, midY: CGFloat) {
        switch codepoint {
        case 0xE0B0:
            ctx.beginPath(); ctx.move(to: CGPoint(x: 0, y: h))
            ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.addLine(to: CGPoint(x: 0, y: 0))
            ctx.closePath(); ctx.fillPath()
        case 0xE0B1:
            ctx.beginPath(); ctx.move(to: CGPoint(x: 0, y: h))
            ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.addLine(to: CGPoint(x: 0, y: 0))
            ctx.strokePath()
        case 0xE0B2:
            ctx.beginPath(); ctx.move(to: CGPoint(x: w, y: h))
            ctx.addLine(to: CGPoint(x: 0, y: midY)); ctx.addLine(to: CGPoint(x: w, y: 0))
            ctx.closePath(); ctx.fillPath()
        case 0xE0B3:
            ctx.beginPath(); ctx.move(to: CGPoint(x: w, y: h))
            ctx.addLine(to: CGPoint(x: 0, y: midY)); ctx.addLine(to: CGPoint(x: w, y: 0))
            ctx.strokePath()
        case 0xE0B4:
            ctx.beginPath()
            ctx.addArc(center: CGPoint(x: 0, y: midY), radius: h / 2,
                       startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
            ctx.closePath(); ctx.fillPath()
        case 0xE0B6:
            ctx.beginPath()
            ctx.addArc(center: CGPoint(x: w, y: midY), radius: h / 2,
                       startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
            ctx.closePath(); ctx.fillPath()
        default: break
        }
    }

    private func drawBoxToContext(ctx: CGContext, codepoint: UInt32, w: CGFloat, h: CGFloat, midX: CGFloat, midY: CGFloat) {
        switch codepoint {
        case 0x2500, 0x2501:
            if codepoint == 0x2501 { ctx.setLineWidth(2.0) }
            ctx.move(to: CGPoint(x: 0, y: midY)); ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
        case 0x2502, 0x2503:
            if codepoint == 0x2503 { ctx.setLineWidth(2.0) }
            ctx.move(to: CGPoint(x: midX, y: 0)); ctx.addLine(to: CGPoint(x: midX, y: h)); ctx.strokePath()
        case 0x250C, 0x250F:
            ctx.move(to: CGPoint(x: midX, y: h)); ctx.addLine(to: CGPoint(x: midX, y: midY))
            ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
        case 0x2510, 0x2513:
            ctx.move(to: CGPoint(x: midX, y: h)); ctx.addLine(to: CGPoint(x: midX, y: midY))
            ctx.addLine(to: CGPoint(x: 0, y: midY)); ctx.strokePath()
        case 0x2514, 0x2517:
            ctx.move(to: CGPoint(x: midX, y: 0)); ctx.addLine(to: CGPoint(x: midX, y: midY))
            ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
        case 0x2518, 0x251B:
            ctx.move(to: CGPoint(x: midX, y: 0)); ctx.addLine(to: CGPoint(x: midX, y: midY))
            ctx.addLine(to: CGPoint(x: 0, y: midY)); ctx.strokePath()
        case 0x251C, 0x2523:
            ctx.move(to: CGPoint(x: midX, y: 0)); ctx.addLine(to: CGPoint(x: midX, y: h)); ctx.strokePath()
            ctx.move(to: CGPoint(x: midX, y: midY)); ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
        case 0x2524, 0x252B:
            ctx.move(to: CGPoint(x: midX, y: 0)); ctx.addLine(to: CGPoint(x: midX, y: h)); ctx.strokePath()
            ctx.move(to: CGPoint(x: midX, y: midY)); ctx.addLine(to: CGPoint(x: 0, y: midY)); ctx.strokePath()
        case 0x252C, 0x2533:
            ctx.move(to: CGPoint(x: 0, y: midY)); ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
            ctx.move(to: CGPoint(x: midX, y: midY)); ctx.addLine(to: CGPoint(x: midX, y: h)); ctx.strokePath()
        case 0x2534, 0x253B:
            ctx.move(to: CGPoint(x: 0, y: midY)); ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
            ctx.move(to: CGPoint(x: midX, y: midY)); ctx.addLine(to: CGPoint(x: midX, y: 0)); ctx.strokePath()
        case 0x253C, 0x254B:
            ctx.move(to: CGPoint(x: 0, y: midY)); ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
            ctx.move(to: CGPoint(x: midX, y: 0)); ctx.addLine(to: CGPoint(x: midX, y: h)); ctx.strokePath()
        case 0x2574:
            ctx.move(to: CGPoint(x: 0, y: midY)); ctx.addLine(to: CGPoint(x: midX, y: midY)); ctx.strokePath()
        case 0x2575:
            ctx.move(to: CGPoint(x: midX, y: midY)); ctx.addLine(to: CGPoint(x: midX, y: 0)); ctx.strokePath()
        case 0x2576:
            ctx.move(to: CGPoint(x: midX, y: midY)); ctx.addLine(to: CGPoint(x: w, y: midY)); ctx.strokePath()
        case 0x2577:
            ctx.move(to: CGPoint(x: midX, y: midY)); ctx.addLine(to: CGPoint(x: midX, y: h)); ctx.strokePath()
        default: break
        }
    }
}

// MARK: - Metal Renderer

final class MetalRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let bgPipeline: MTLRenderPipelineState
    private let textPipeline: MTLRenderPipelineState
    let atlas: GlyphAtlas

    // Triple buffering
    private let maxFramesInFlight = 3
    private let frameSemaphore: DispatchSemaphore
    // BG: flat uchar4 per cell (just RGBA)
    private var bgBuffers: [MTLBuffer]
    // Text: GlyphInstance per visible glyph
    private var glyphBuffers: [MTLBuffer]
    private var uniformBuffers: [MTLBuffer]
    private var frameIndex = 0

    let cellWidth: CGFloat
    let cellHeight: CGFloat
    private let font: NSFont
    private let scale: CGFloat

    // 256-color palette
    static let colorPalette: [(UInt8, UInt8, UInt8)] = {
        var p = [(UInt8, UInt8, UInt8)]()
        p.append((0x00, 0x00, 0x00)); p.append((0xcc, 0x00, 0x00))
        p.append((0x00, 0xcc, 0x00)); p.append((0xcc, 0xcc, 0x00))
        p.append((0x00, 0x00, 0xcc)); p.append((0xcc, 0x00, 0xcc))
        p.append((0x00, 0xcc, 0xcc)); p.append((0xcc, 0xcc, 0xcc))
        p.append((0x55, 0x55, 0x55)); p.append((0xff, 0x55, 0x55))
        p.append((0x55, 0xff, 0x55)); p.append((0xff, 0xff, 0x55))
        p.append((0x55, 0x55, 0xff)); p.append((0xff, 0x55, 0xff))
        p.append((0x55, 0xff, 0xff)); p.append((0xff, 0xff, 0xff))
        for r in 0..<6 { for g in 0..<6 { for b in 0..<6 {
            let rv = r == 0 ? UInt8(0) : UInt8(55 + r * 40)
            let gv = g == 0 ? UInt8(0) : UInt8(55 + g * 40)
            let bv = b == 0 ? UInt8(0) : UInt8(55 + b * 40)
            p.append((rv, gv, bv))
        }}}
        for i in 0..<24 { let v = UInt8(8 + i * 10); p.append((v, v, v)) }
        return p
    }()

    init?(layer: CAMetalLayer, font: NSFont, cellWidth: CGFloat, cellHeight: CGFloat, scale: CGFloat) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }

        self.device = device
        self.commandQueue = queue
        self.font = font
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.scale = scale
        self.frameSemaphore = DispatchSemaphore(value: maxFramesInFlight)

        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true

        guard let library = try? device.makeLibrary(source: MetalRenderer.shaderSource, options: nil) else { return nil }

        // BG pipeline: full-screen triangle, fragment reads bg buffer
        let bgDesc = MTLRenderPipelineDescriptor()
        bgDesc.vertexFunction = library.makeFunction(name: "bg_vertex")
        bgDesc.fragmentFunction = library.makeFunction(name: "bg_fragment")
        bgDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let bgPSO = try? device.makeRenderPipelineState(descriptor: bgDesc) else { return nil }
        self.bgPipeline = bgPSO

        // Text pipeline: instanced quads, alpha blend
        let textDesc = MTLRenderPipelineDescriptor()
        textDesc.vertexFunction = library.makeFunction(name: "text_vertex")
        textDesc.fragmentFunction = library.makeFunction(name: "text_fragment")
        textDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        textDesc.colorAttachments[0].isBlendingEnabled = true
        textDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        textDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        textDesc.colorAttachments[0].sourceAlphaBlendFactor = .sourceAlpha
        textDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let textPSO = try? device.makeRenderPipelineState(descriptor: textDesc) else { return nil }
        self.textPipeline = textPSO

        self.atlas = GlyphAtlas(device: device, font: font, cellWidth: cellWidth, cellHeight: cellHeight, scale: scale)

        let maxCells = 30000
        var bBufs = [MTLBuffer](), gBufs = [MTLBuffer](), uBufs = [MTLBuffer]()
        for _ in 0..<maxFramesInFlight {
            guard let bb = device.makeBuffer(length: maxCells * 4, options: .storageModeShared),
                  let gb = device.makeBuffer(length: maxCells * MemoryLayout<GlyphInstance>.stride, options: .storageModeShared),
                  let ub = device.makeBuffer(length: 256, options: .storageModeShared) else { return nil }
            bBufs.append(bb); gBufs.append(gb); uBufs.append(ub)
        }
        self.bgBuffers = bBufs
        self.glyphBuffers = gBufs
        self.uniformBuffers = uBufs
    }

    func render(terminal: OpaquePointer, layer: CAMetalLayer, viewportSize: CGSize) {
        frameSemaphore.wait()

        guard let drawable = layer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            frameSemaphore.signal()
            return
        }

        let bufIdx = frameIndex % maxFramesInFlight
        frameIndex += 1

        inert_terminal_lock(terminal)

        let gridCols = Int(inert_terminal_get_cols(terminal))
        let gridRows = Int(inert_terminal_get_rows(terminal))
        let cursorCol = Int(inert_terminal_get_cursor_col(terminal))
        let cursorRow = Int(inert_terminal_get_cursor_row(terminal))
        let cursorVisible = inert_terminal_get_cursor_visible(terminal)
        let scrollTop = Int(inert_terminal_get_scroll_top(terminal))

        guard let cellsPtr = inert_terminal_get_cells(terminal) else {
            inert_terminal_unlock(terminal)
            frameSemaphore.signal()
            return
        }

        let rawPtr = cellsPtr.assumingMemoryBound(to: InertCell.self)
        let totalCells = gridCols * gridRows

        // Fill BG buffer: 4 bytes (RGBA) per cell, flat row-major
        let bgBuf = bgBuffers[bufIdx]
        let bgColors = bgBuf.contents().bindMemory(to: UInt32.self, capacity: totalCells)

        // Fill glyph buffer: only for cells with visible text
        let glyphBuf = glyphBuffers[bufIdx]
        let glyphs = glyphBuf.contents().bindMemory(to: GlyphInstance.self, capacity: totalCells)
        var glyphCount = 0

        let defBg = packColor(0x1e, 0x1e, 0x2e, 0xff)

        for row in 0..<gridRows {
            let ringRow = (scrollTop + row) % gridRows
            for col in 0..<gridCols {
                let cellIdx = ringRow * gridCols + col
                let cell = rawPtr[cellIdx]
                let idx = row * gridCols + col
                let attrs = cell.attrs

                // Decode attrs: bit0=bold, bit1=italic, bit2=underline,
                // bit3=strikethrough, bit4=inverse, bit5=dim
                let isBold   = (attrs & 0x01) != 0
                let isItalic = (attrs & 0x02) != 0
                let isUl     = (attrs & 0x04) != 0
                let isStrike = (attrs & 0x08) != 0
                let isInv    = (attrs & 0x10) != 0
                let isDim    = (attrs & 0x20) != 0

                // Resolve colors
                var bgR: UInt8 = 0x1e, bgG: UInt8 = 0x1e, bgB: UInt8 = 0x2e
                if cell.bgKind == 1 {
                    let i = Int(cell.bgR)
                    if i < Self.colorPalette.count { (bgR, bgG, bgB) = Self.colorPalette[i] }
                } else if cell.bgKind == 2 {
                    bgR = cell.bgR; bgG = cell.bgG; bgB = cell.bgB
                }

                var fgR: UInt8 = 0xcc, fgG: UInt8 = 0xcc, fgB: UInt8 = 0xcc
                if cell.fgKind == 1 {
                    let i = Int(cell.fgR)
                    if i < Self.colorPalette.count { (fgR, fgG, fgB) = Self.colorPalette[i] }
                } else if cell.fgKind == 2 {
                    fgR = cell.fgR; fgG = cell.fgG; fgB = cell.fgB
                }

                // Inverse: swap fg/bg
                if isInv {
                    swap(&fgR, &bgR); swap(&fgG, &bgG); swap(&fgB, &bgB)
                }

                // Dim: halve fg
                if isDim {
                    fgR /= 2; fgG /= 2; fgB /= 2
                }

                // Cursor: override bg
                if cursorVisible && row == cursorRow && col == cursorCol {
                    bgR = 0xA0; bgG = 0xA0; bgB = 0xA0
                }

                bgColors[idx] = packColor(bgR, bgG, bgB, 0xff)

                // Text glyph
                let cp = cell.codepoint
                if cp > 0x20 && cell.wideSpacer == 0 {
                    if let scalar = Unicode.Scalar(cp) {
                        // Choose font variant for bold/italic
                        let baseFont = atlas.fontForCharacter(scalar)
                        let drawFont: NSFont
                        if isBold || isItalic {
                            let styled = atlas.styledFont(bold: isBold, italic: isItalic)
                            // For non-ASCII, use fallback font directly (styled fonts only apply to primary)
                            drawFont = (scalar.value < 0x80 || baseFont === atlas.primaryFont) ? styled : baseFont
                        } else {
                            drawFont = baseFont
                        }

                        let isWide = cell.wide != 0
                        // Build flags byte: bit0=wide, bit1=underline, bit2=strikethrough
                        var flagsByte: UInt8 = isWide ? 1 : 0
                        if isUl     { flagsByte |= 2 }
                        if isStrike { flagsByte |= 4 }

                        let atlasX: UInt16, atlasY: UInt16, pixW: Int
                        if let cached = atlas.lookup(cp, font: drawFont as CTFont, wide: isWide) {
                            (atlasX, atlasY, pixW) = cached
                        } else {
                            (atlasX, atlasY, pixW) = atlas.rasterize(codepoint: cp, font: drawFont as CTFont, cellWidth: cellWidth, cellHeight: cellHeight, wide: isWide)
                        }

                        glyphs[glyphCount] = GlyphInstance(
                            gridX: UInt16(col), gridY: UInt16(row),
                            atlasX: atlasX, atlasY: atlasY,
                            glyphW: UInt16(pixW), glyphH: UInt16(atlas.glyphH),
                            fgR: fgR, fgG: fgG, fgB: fgB, flags: flagsByte
                        )
                        glyphCount += 1
                    }
                }
            }
        }

        inert_terminal_clear_dirty(terminal)
        inert_terminal_unlock(terminal)

        // All coordinates in device pixels (viewportSize is already in device pixels)
        let vpW = Float(viewportSize.width)
        let vpH = Float(viewportSize.height)
        let proj = orthoProjection(width: vpW, height: vpH)
        let cellWPx = Float(cellWidth) * Float(scale)
        let cellHPx = Float(cellHeight) * Float(scale)

        let uniformBuf = uniformBuffers[bufIdx]
        let uniforms = uniformBuf.contents().bindMemory(to: Uniforms.self, capacity: 1)
        uniforms.pointee = Uniforms(
            proj: proj,
            cellW: cellWPx,
            cellH: cellHPx,
            gridCols: UInt16(gridCols),
            gridRows: UInt16(gridRows)
        )

        // Render pass
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0x1e/255.0, green: 0x1e/255.0, blue: 0x2e/255.0, alpha: 1.0)

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            frameSemaphore.signal()
            return
        }

        // Pass 1: BG — full-screen triangle, fragment shader reads bg buffer
        enc.setRenderPipelineState(bgPipeline)
        enc.setFragmentBuffer(uniformBuf, offset: 0, index: 0)
        enc.setFragmentBuffer(bgBuf, offset: 0, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        // Pass 2: Text — instanced quads
        if glyphCount > 0 {
            enc.setRenderPipelineState(textPipeline)
            enc.setVertexBuffer(glyphBuf, offset: 0, index: 0)
            enc.setVertexBuffer(uniformBuf, offset: 0, index: 1)
            enc.setFragmentTexture(atlas.texture, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: glyphCount)
        }

        enc.endEncoding()

        commandBuffer.addCompletedHandler { [weak self] _ in
            self?.frameSemaphore.signal()
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func packColor(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) -> UInt32 {
        return UInt32(r) | (UInt32(g) << 8) | (UInt32(b) << 16) | (UInt32(a) << 24)
    }

    private func orthoProjection(width: Float, height: Float) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        // Top-left origin: X goes right (0..width → -1..1), Y goes down (0..height → 1..-1)
        return (
            SIMD4<Float>(2.0 / width, 0, 0, 0),
            SIMD4<Float>(0, -2.0 / height, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(-1, 1, 0, 1)
        )
    }

    // MARK: - Shader Source

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float4x4 proj;
        float cellW;
        float cellH;
        ushort gridCols;
        ushort gridRows;
        uint _pad;
    };

    //--- BG: full-screen triangle, fragment looks up cell color ---

    struct BgVOut {
        float4 position [[position]];
    };

    vertex BgVOut bg_vertex(uint vid [[vertex_id]]) {
        // Oversized triangle clipped to viewport (Ghostty pattern)
        float4 pos;
        pos.x = (vid == 2) ? 3.0 : -1.0;
        pos.y = (vid == 0) ? -3.0 : 1.0;
        pos.zw = float2(0.0, 1.0);
        BgVOut out;
        out.position = pos;
        return out;
    }

    fragment float4 bg_fragment(
        BgVOut in [[stage_in]],
        constant Uniforms& u [[buffer(0)]],
        constant uchar4* bgColors [[buffer(1)]]
    ) {
        // Screen pixel → grid cell
        int2 cell = int2(floor(in.position.xy / float2(u.cellW, u.cellH)));

        if (cell.x < 0 || cell.x >= int(u.gridCols) ||
            cell.y < 0 || cell.y >= int(u.gridRows)) {
            return float4(0x1e/255.0, 0x1e/255.0, 0x2e/255.0, 1.0);
        }

        uchar4 c = bgColors[cell.y * int(u.gridCols) + cell.x];
        return float4(float(c.r) / 255.0, float(c.g) / 255.0, float(c.b) / 255.0, float(c.a) / 255.0);
    }

    //--- Text: instanced quads with atlas sampling ---

    // Read glyph instance from raw bytes — 16 bytes per instance, explicit offsets.
    // This avoids ALL struct alignment guessing.
    struct GlyphData {
        ushort gridX;    // 0
        ushort gridY;    // 2
        ushort atlasX;   // 4
        ushort atlasY;   // 6
        ushort glyphW;   // 8
        ushort glyphH;   // 10
        uchar fgR;       // 12
        uchar fgG;       // 13
        uchar fgB;       // 14
        uchar widthMul;  // 15
    };

    struct TextVOut {
        float4 position [[position]];
        float2 texCoord;
        float3 color;
        float2 cellLocal;  // position within the cell (0..1)
        uint flags;        // bit0=wide, bit1=underline, bit2=strikethrough
    };

    vertex TextVOut text_vertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant uchar* rawGlyphs [[buffer(0)]],
        constant Uniforms& u [[buffer(1)]]
    ) {
        // Explicit 16-byte stride, manual field extraction
        constant uchar* p = rawGlyphs + iid * 16;
        ushort gridX  = *(constant ushort*)(p + 0);
        ushort gridY  = *(constant ushort*)(p + 2);
        ushort atlasX = *(constant ushort*)(p + 4);
        ushort atlasY = *(constant ushort*)(p + 6);
        ushort gW     = *(constant ushort*)(p + 8);
        ushort gH     = *(constant ushort*)(p + 10);
        uchar fgR     = *(p + 12);
        uchar fgG     = *(p + 13);
        uchar fgB     = *(p + 14);
        uchar flags   = *(p + 15);

        // Quad corner: TL(0,0) TR(1,0) BL(0,1) BR(1,1) — top-left origin
        float2 corner;
        corner.x = float(vid == 1 || vid == 3);
        corner.y = float(vid == 2 || vid == 3);

        // All in device pixels. Quad = cell size * width multiplier.
        float wm = (flags & 1) ? 2.0 : 1.0;
        float2 cellPos = float2(float(gridX) * u.cellW, float(gridY) * u.cellH);
        float2 quadSize = float2(u.cellW * wm, u.cellH);
        float2 worldPos = cellPos + corner * quadSize;

        TextVOut out;
        out.position = u.proj * float4(worldPos, 0.0, 1.0);

        // Texture coords in pixels (coord::pixel mode)
        out.texCoord = float2(float(atlasX), float(atlasY)) + corner * float2(float(gW), float(gH));

        out.color = float3(float(fgR) / 255.0, float(fgG) / 255.0, float(fgB) / 255.0);
        out.cellLocal = corner;
        out.flags = uint(flags);
        return out;
    }

    fragment float4 text_fragment(
        TextVOut in [[stage_in]],
        texture2d<float> atlas [[texture(0)]]
    ) {
        constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
        float a = atlas.sample(s, in.texCoord).r;

        // Underline: 1px line at ~90% from top of cell
        if ((in.flags & 2) != 0 && in.cellLocal.y > 0.88 && in.cellLocal.y < 0.94) {
            a = max(a, 1.0);
        }
        // Strikethrough: 1px line at ~45% from top
        if ((in.flags & 4) != 0 && in.cellLocal.y > 0.44 && in.cellLocal.y < 0.50) {
            a = max(a, 1.0);
        }

        return float4(in.color, a);
    }
    """
}
