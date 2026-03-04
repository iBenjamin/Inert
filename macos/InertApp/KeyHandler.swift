import Cocoa

/// Translates NSEvent key events into terminal escape sequences.
/// Handles special keys, modifier combinations, and application cursor mode.
enum KeyHandler {
    /// Convert a key event into the bytes to send to the PTY.
    /// Returns nil if the event should be handled by default (characters).
    /// `terminal` is needed to query DECCKM (application cursor mode).
    static func sequenceForEvent(_ event: NSEvent, terminal: OpaquePointer?) -> Data? {
        let keyCode = event.keyCode
        let modifiers = event.modifierFlags

        // F1-F12
        if let fKey = fKeySequence(keyCode) {
            return fKey
        }

        // Shift+Tab
        if keyCode == 48 && modifiers.contains(.shift) {
            return escSequence("[Z")
        }

        // Arrow keys with modifier support
        if let arrow = arrowSequence(keyCode, modifiers: modifiers, terminal: terminal) {
            return arrow
        }

        // Cmd+editing keys — standard macOS editor shortcuts
        if modifiers.contains(.command) && !modifiers.contains(.control) {
            switch keyCode {
            case 51:  return Data([0x15])        // Cmd+Backspace → Ctrl+U (kill line backward)
            case 123: return Data([0x01])        // Cmd+Left → Ctrl+A (beginning of line)
            case 124: return Data([0x05])        // Cmd+Right → Ctrl+E (end of line)
            case 117: return Data([0x0b])        // Cmd+Delete → Ctrl+K (kill to end of line)
            default: return nil                  // Other Cmd combos → system menu
            }
        }

        // Option+editing keys — word-level operations
        if modifiers.contains(.option) && !modifiers.contains(.control) && !modifiers.contains(.command) {
            switch keyCode {
            case 51:  return Data([0x1b, 0x7f])  // Option+Backspace → ESC DEL (kill word backward)
            case 117: return Data([0x1b, 0x64])  // Option+Delete → ESC d (kill word forward)
            default: break
            }
        }

        // Other special keys (plain, no Cmd/Option)
        if !modifiers.contains(.command) && !modifiers.contains(.option) {
            switch keyCode {
            case 117: return escSequence("[3~")  // Delete (forward)
            case 51:  return Data([0x7f])        // Backspace
            case 76, 36: return Data([0x0d])     // Enter/Return
            case 48:  return Data([0x09])        // Tab (plain, Shift+Tab handled above)
            case 53:  return Data([0x1b])        // Escape
            default: break
            }
        }

        // Home/End/PageUp/PageDown (no modifier guard — these work universally)
        switch keyCode {
        case 115: return escSequence("[H")   // Home
        case 119: return escSequence("[F")   // End
        case 116: return escSequence("[5~")  // Page Up
        case 121: return escSequence("[6~")  // Page Down
        default: break
        }

        // Alt/Option + letter → ESC + letter (for Zellij Alt shortcuts)
        if modifiers.contains(.option) && !modifiers.contains(.control) && !modifiers.contains(.command) {
            if let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
                var data = Data([0x1b])
                data.append(Data(chars.utf8))
                return data
            }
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

    // MARK: - Arrow keys

    private static func arrowSequence(_ keyCode: UInt16, modifiers: NSEvent.ModifierFlags, terminal: OpaquePointer?) -> Data? {
        let letter: String
        switch keyCode {
        case 126: letter = "A" // Up
        case 125: letter = "B" // Down
        case 124: letter = "C" // Right
        case 123: letter = "D" // Left
        default: return nil
        }

        let mod = modifierParam(modifiers)
        if mod > 1 {
            // Modifier+Arrow: \e[1;{mod}{letter}
            return escSequence("[1;\(mod)\(letter)")
        }

        // Check application cursor mode (DECCKM)
        if let t = terminal, inert_terminal_get_cursor_key_mode(t) {
            // App mode: \eO{letter}
            return escSequence("O\(letter)")
        }

        // Normal mode: \e[{letter}
        return escSequence("[\(letter)")
    }

    /// Compute xterm modifier parameter: 1 + (shift?1:0) + (alt?2:0) + (ctrl?4:0)
    private static func modifierParam(_ flags: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if flags.contains(.shift)   { m |= 1 }
        if flags.contains(.option)  { m |= 2 }
        if flags.contains(.control) { m |= 4 }
        return m > 0 ? m + 1 : 1
    }

    // MARK: - Function keys

    private static func fKeySequence(_ keyCode: UInt16) -> Data? {
        // macOS keyCodes for F1-F12
        switch keyCode {
        case 122: return escSequence("OP")    // F1
        case 120: return escSequence("OQ")    // F2
        case 99:  return escSequence("OR")    // F3
        case 118: return escSequence("OS")    // F4
        case 96:  return escSequence("[15~")  // F5
        case 97:  return escSequence("[17~")  // F6
        case 98:  return escSequence("[18~")  // F7
        case 100: return escSequence("[19~")  // F8
        case 101: return escSequence("[20~")  // F9
        case 109: return escSequence("[21~")  // F10
        case 103: return escSequence("[23~")  // F11
        case 111: return escSequence("[24~")  // F12
        default: return nil
        }
    }

    private static func escSequence(_ suffix: String) -> Data {
        var data = Data([0x1b])
        data.append(contentsOf: suffix.utf8)
        return data
    }
}
