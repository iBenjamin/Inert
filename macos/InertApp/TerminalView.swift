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

        // Register OSC 52 clipboard callback
        inert_terminal_set_clipboard_fn(terminal) { dataPtr, len in
            guard let dataPtr = dataPtr, len > 0 else { return }
            let b64Data = Data(bytes: dataPtr, count: len)
            guard let decoded = Data(base64Encoded: b64Data),
                  let str = String(data: decoded, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(str, forType: .string)
            }
        }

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
              let renderer = renderer else { return }

        inert_terminal_lock(terminal)
        let dirty = inert_terminal_is_dirty(terminal)
        inert_terminal_unlock(terminal)

        guard dirty else { return }

        let viewportSize = CGSize(
            width: bounds.width * metalLayer.contentsScale,
            height: bounds.height * metalLayer.contentsScale
        )
        renderer.render(terminal: terminal, layer: metalLayer, viewportSize: viewportSize)

        // Update window title from terminal
        inert_terminal_lock(terminal)
        let titleLen = Int(inert_terminal_get_title_len(terminal))
        if titleLen > 0, let titlePtr = inert_terminal_get_title(terminal) {
            let title = String(bytes: UnsafeBufferPointer(start: titlePtr, count: titleLen), encoding: .utf8)
            inert_terminal_unlock(terminal)
            if let title = title, window?.title != title {
                window?.title = title
            }
        } else {
            inert_terminal_unlock(terminal)
        }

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

    // IME marked text state
    private var markedTextStr: String = ""
    private var markedRange_: NSRange = NSRange(location: NSNotFound, length: 0)

    @objc func paste(_ sender: Any?) {
        guard let terminal = terminal else { return }
        guard let str = NSPasteboard.general.string(forType: .string) else { return }

        let bracketed = inert_terminal_get_bracketed_paste(terminal)
        var payload = Data()
        if bracketed { payload.append(contentsOf: [0x1b] + "[200~".utf8) }
        payload.append(Data(str.utf8))
        if bracketed { payload.append(contentsOf: [0x1b] + "[201~".utf8) }

        payload.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            inert_terminal_key_input(terminal, base, ptr.count)
        }
    }

    override func keyDown(with event: NSEvent) {
        // When IME is composing (marked text), let it handle the event first.
        // Enter commits composed text, Escape cancels, arrows navigate candidates.
        if hasMarkedText() {
            if inputContext?.handleEvent(event) ?? false { return }
        }

        // Special keys (arrows, F-keys, Ctrl combos, Cmd+editing) bypass IME
        if let seq = KeyHandler.sequenceForEvent(event, terminal: terminal) {
            sendToPty(seq)
            return
        }

        // Unhandled Cmd combos → system menu (Cmd+V, Cmd+Q, etc.)
        if event.modifierFlags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        // Route through IME system — calls insertText for committed text,
        // setMarkedText for composing text. Falls back to raw characters.
        let handled = inputContext?.handleEvent(event) ?? false
        if !handled {
            if let chars = event.characters, !chars.isEmpty {
                sendToPty(Data(chars.utf8))
            }
        }
    }

    override func flagsChanged(with event: NSEvent) {}

    private func sendToPty(_ data: Data) {
        guard let terminal = terminal else { return }
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            inert_terminal_key_input(terminal, base, ptr.count)
        }
    }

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

// MARK: - NSTextInputClient (IME support)

extension TerminalView: NSTextInputClient {

    func insertText(_ string: Any, replacementRange: NSRange) {
        // IME committed text — send to PTY
        let str: String
        if let s = string as? String { str = s }
        else if let s = string as? NSAttributedString { str = s.string }
        else { return }

        markedTextStr = ""
        markedRange_ = NSRange(location: NSNotFound, length: 0)

        sendToPty(Data(str.utf8))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        // IME composing text (e.g. pinyin underlined text)
        if let s = string as? String { markedTextStr = s }
        else if let s = string as? NSAttributedString { markedTextStr = s.string }
        else { markedTextStr = "" }

        if markedTextStr.isEmpty {
            markedRange_ = NSRange(location: NSNotFound, length: 0)
        } else {
            markedRange_ = NSRange(location: 0, length: markedTextStr.utf16.count)
        }
    }

    func unmarkText() {
        markedTextStr = ""
        markedRange_ = NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange {
        return NSRange(location: NSNotFound, length: 0)
    }

    func markedRange() -> NSRange {
        return markedRange_
    }

    func hasMarkedText() -> Bool {
        return !markedTextStr.isEmpty
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        return nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        return []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        // Position IME candidate window near cursor
        guard let terminal = terminal else { return .zero }
        let cursorCol = CGFloat(inert_terminal_get_cursor_col(terminal))
        let cursorRow = CGFloat(inert_terminal_get_cursor_row(terminal))
        let x = cursorCol * cellWidth
        let y = bounds.height - (cursorRow + 1) * cellHeight
        let localRect = NSRect(x: x, y: y, width: cellWidth, height: cellHeight)
        return window?.convertToScreen(convert(localRect, to: nil)) ?? localRect
    }

    func characterIndex(for point: NSPoint) -> Int {
        return NSNotFound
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
