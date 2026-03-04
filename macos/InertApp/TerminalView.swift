import Cocoa
import Metal
import QuartzCore

/// TerminalView: NSView backed by CAMetalLayer for GPU-accelerated rendering.
/// Input handling (key, mouse, scroll) stays here. Rendering delegated to MetalRenderer.
class TerminalView: NSView {
    private var terminal: OpaquePointer?
    private var renderer: MetalRenderer?
    private var metalLayer: CAMetalLayer!
    private var displayLink: CVDisplayLink?

    private var cellWidth: CGFloat = 8.0
    private var cellHeight: CGFloat = 16.0
    private var font: NSFont
    private var cols: UInt16 = 80
    private var rows: UInt16 = 24

    // FPS debug overlay
    private var fpsLabel: NSTextField!
    private var lastFrameTime: CFAbsoluteTime = 0
    private var frameCount: Int = 0
    private var fpsAccumulator: CFAbsoluteTime = 0

    // MARK: - Layer-backed view setup

    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        self.metalLayer = layer
        return layer
    }

    override init(frame: NSRect) {
        self.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        super.init(frame: frame)
        wantsLayer = true

        // Measure cell dimensions
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let mSize = ("M" as NSString).size(withAttributes: attrs)
        cellWidth = ceil(mSize.width)
        cellHeight = ceil(font.ascender - font.descender + font.leading)

        cols = UInt16(max(1, Int(frame.width / cellWidth)))
        rows = UInt16(max(1, Int(frame.height / cellHeight)))

        terminal = inert_terminal_new(cols, rows)

        // Init Metal renderer
        let scale = metalLayer.contentsScale
        renderer = MetalRenderer(layer: metalLayer, font: font, cellWidth: cellWidth, cellHeight: cellHeight, scale: scale)

        // FPS overlay
        fpsLabel = NSTextField(labelWithString: "-- fps")
        fpsLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        fpsLabel.textColor = NSColor(red: 0, green: 1, blue: 0, alpha: 0.8)
        fpsLabel.backgroundColor = NSColor(red: 0, green: 0, blue: 0, alpha: 0.5)
        fpsLabel.drawsBackground = true
        fpsLabel.isBezeled = false
        fpsLabel.isEditable = false
        fpsLabel.sizeToFit()
        addSubview(fpsLabel)
        lastFrameTime = CFAbsoluteTimeGetCurrent()

        startDisplayLink()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    deinit {
        stopDisplayLink()
        if let t = terminal {
            inert_terminal_destroy(t)
        }
    }

    // MARK: - CVDisplayLink

    private func startDisplayLink() {
        CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        guard let dl = displayLink else { return }

        let callback: CVDisplayLinkOutputCallback = { _, _, _, _, _, userInfo -> CVReturn in
            let view = Unmanaged<TerminalView>.fromOpaque(userInfo!).takeUnretainedValue()
            DispatchQueue.main.async {
                view.renderFrame()
            }
            return kCVReturnSuccess
        }

        CVDisplayLinkSetOutputCallback(dl, callback, Unmanaged.passUnretained(self).toOpaque())
        CVDisplayLinkStart(dl)
    }

    private func stopDisplayLink() {
        guard let dl = displayLink else { return }
        CVDisplayLinkStop(dl)
        displayLink = nil
    }

    private func renderFrame() {
        guard let terminal = terminal,
              let renderer = renderer,
              inert_terminal_is_dirty(terminal) else { return }

        let viewportSize = CGSize(
            width: bounds.width * metalLayer.contentsScale,
            height: bounds.height * metalLayer.contentsScale
        )
        renderer.render(terminal: terminal, layer: metalLayer, viewportSize: viewportSize)

        // Update FPS counter
        let now = CFAbsoluteTimeGetCurrent()
        frameCount += 1
        fpsAccumulator += now - lastFrameTime
        lastFrameTime = now
        if fpsAccumulator >= 0.5 {
            let fps = Double(frameCount) / fpsAccumulator
            fpsLabel.stringValue = String(format: "%.0f fps", fps)
            fpsLabel.sizeToFit()
            frameCount = 0
            fpsAccumulator = 0
        }
    }

    // MARK: - Key handling

    override var acceptsFirstResponder: Bool { true }

    @objc func paste(_ sender: Any?) {
        guard let terminal = terminal else { return }
        guard let str = NSPasteboard.general.string(forType: .string) else { return }
        let data = Data(str.utf8)
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            inert_terminal_key_input(terminal, base, ptr.count)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        guard let terminal = terminal else { return }

        let data: Data
        if let seq = KeyHandler.sequenceForEvent(event) {
            data = seq
        } else if let chars = event.characters, !chars.isEmpty {
            data = Data(chars.utf8)
        } else {
            return
        }

        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            inert_terminal_key_input(terminal, base, ptr.count)
        }
    }

    override func flagsChanged(with event: NSEvent) {}

    // MARK: - Mouse events

    override func mouseDown(with event: NSEvent) {
        sendMouseEvent(event, button: 0, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        sendMouseEvent(event, button: 0, pressed: false)
    }

    override func mouseDragged(with event: NSEvent) {
        sendMouseEvent(event, button: 32, pressed: true)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let terminal = terminal else { return }
        let loc = convert(event.locationInWindow, from: nil)
        let col = UInt16(max(0, loc.x / cellWidth))
        let row = UInt16(max(0, (bounds.height - loc.y) / cellHeight))
        let button: UInt8 = event.scrollingDeltaY > 0 ? 64 : 65
        inert_terminal_mouse_input(terminal, button, col, row, true)
    }

    private func sendMouseEvent(_ event: NSEvent, button: UInt8, pressed: Bool) {
        guard let terminal = terminal else { return }
        let loc = convert(event.locationInWindow, from: nil)
        let col = UInt16(max(0, loc.x / cellWidth))
        let row = UInt16(max(0, (bounds.height - loc.y) / cellHeight))
        inert_terminal_mouse_input(terminal, button, col, row, pressed)
    }

    // MARK: - Resize

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard let terminal = terminal else { return }

        let newCols = UInt16(max(1, Int(newSize.width / cellWidth)))
        let newRows = UInt16(max(1, Int(newSize.height / cellHeight)))

        if newCols != cols || newRows != rows {
            cols = newCols
            rows = newRows
            inert_terminal_resize(terminal, cols, rows)
        }

        // Keep FPS label at top-left
        fpsLabel.frame.origin = CGPoint(x: 4, y: newSize.height - fpsLabel.frame.height - 4)

        // Update drawable size for Retina
        metalLayer.drawableSize = CGSize(
            width: newSize.width * metalLayer.contentsScale,
            height: newSize.height * metalLayer.contentsScale
        )
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor else { return }
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(
            width: bounds.width * scale,
            height: bounds.height * scale
        )
    }
}

// MARK: - C struct mirroring

/// Mirror of the Zig Cell struct for reading via pointer.
/// Layout: offset 0=char(4), 4=wide(1), 5=wide_spacer(1),
/// 6=fg(4: r,g,b,kind), 10=bg(4: r,g,b,kind), 14=attrs(1), 15=pad(1) = 16 bytes.
struct InertCell {
    let codepoint: UInt32
    let wide: UInt8
    let wideSpacer: UInt8
    let fgR: UInt8
    let fgG: UInt8
    let fgB: UInt8
    let fgKind: UInt8
    let bgR: UInt8
    let bgG: UInt8
    let bgB: UInt8
    let bgKind: UInt8
    let attrs: UInt8
    let _pad: UInt8
}
