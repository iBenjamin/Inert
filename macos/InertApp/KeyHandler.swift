import Cocoa

/// Translates NSEvent key events into terminal escape sequences.
/// This handles special keys (arrow keys, function keys, etc.)
/// that need to be sent as escape sequences rather than raw characters.
enum KeyHandler {
    /// Convert a key event into the bytes to send to the PTY.
    /// Returns nil if the event should be handled by default (characters).
    static func sequenceForEvent(_ event: NSEvent) -> Data? {
        let keyCode = event.keyCode
        let modifiers = event.modifierFlags

        // Check for special keys first
        switch keyCode {
        case 126: return escSequence("[A") // Up
        case 125: return escSequence("[B") // Down
        case 124: return escSequence("[C") // Right
        case 123: return escSequence("[D") // Left
        case 115: return escSequence("[H") // Home
        case 119: return escSequence("[F") // End
        case 116: return escSequence("[5~") // Page Up
        case 121: return escSequence("[6~") // Page Down
        case 117: return escSequence("[3~") // Delete (forward)
        case 51:  return Data([0x7f])        // Backspace
        case 76, 36: return Data([0x0d])     // Enter/Return
        case 48:  return Data([0x09])        // Tab
        case 53:  return Data([0x1b])        // Escape
        default: break
        }

        // Ctrl+key combinations
        if modifiers.contains(.control) {
            if let chars = event.charactersIgnoringModifiers?.lowercased(),
               let ch = chars.unicodeScalars.first {
                let val = ch.value
                if val >= 0x61 && val <= 0x7a { // a-z
                    return Data([UInt8(val - 0x60)])
                }
                switch ch {
                case "[": return Data([0x1b])
                case "\\": return Data([0x1c])
                case "]": return Data([0x1d])
                case "^", "6": return Data([0x1e])
                case "_", "/": return Data([0x1f])
                case " ", "@", "2": return Data([0x00])
                default: break
                }
            }
        }

        return nil
    }

    private static func escSequence(_ suffix: String) -> Data {
        var data = Data([0x1b])
        data.append(contentsOf: suffix.utf8)
        return data
    }
}
