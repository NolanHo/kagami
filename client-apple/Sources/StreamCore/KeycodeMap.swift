import Foundation

/// Maps macOS virtual keycodes (Carbon HIToolbox kVK_*) to Linux evdev keycodes
/// (`linux/input-event-codes.h`) for protocol-independent input forwarding.
public enum KeycodeMap {
    private static let table: [UInt16: UInt16] = [
        // Letters
        0x00: 30, // A -> KEY_A
        0x0B: 48, // B -> KEY_B
        0x08: 46, // C -> KEY_C
        0x02: 32, // D -> KEY_D
        0x0E: 18, // E -> KEY_E
        0x03: 33, // F -> KEY_F
        0x05: 34, // G -> KEY_G
        0x04: 35, // H -> KEY_H
        0x22: 23, // I -> KEY_I
        0x26: 36, // J -> KEY_J
        0x28: 37, // K -> KEY_K
        0x25: 38, // L -> KEY_L
        0x2E: 50, // M -> KEY_M
        0x2D: 49, // N -> KEY_N
        0x1F: 24, // O -> KEY_O
        0x23: 25, // P -> KEY_P
        0x0C: 16, // Q -> KEY_Q
        0x0F: 19, // R -> KEY_R
        0x01: 31, // S -> KEY_S
        0x11: 20, // T -> KEY_T
        0x20: 22, // U -> KEY_U
        0x09: 47, // V -> KEY_V
        0x0D: 17, // W -> KEY_W
        0x07: 45, // X -> KEY_X
        0x10: 21, // Y -> KEY_Y
        0x06: 44, // Z -> KEY_Z

        // Numbers
        0x1D: 11, // 0
        0x12: 2,  // 1
        0x13: 3,  // 2
        0x14: 4,  // 3
        0x15: 5,  // 4
        0x17: 6,  // 5
        0x16: 7,  // 6
        0x1A: 8,  // 7
        0x1C: 9,  // 8
        0x19: 10, // 9

        // Control & navigation (essential for Visual Novels & Strategy games)
        0x24: 28,  // Return -> KEY_ENTER
        0x30: 15,  // Tab -> KEY_TAB
        0x31: 57,  // Space -> KEY_SPACE
        0x33: 14,  // Backspace -> KEY_BACKSPACE
        0x35: 1,   // Escape -> KEY_ESC
        0x75: 111, // Forward Delete -> KEY_DELETE
        0x7B: 105, // Left -> KEY_LEFT
        0x7C: 106, // Right -> KEY_RIGHT
        0x7D: 108, // Down -> KEY_DOWN
        0x7E: 103, // Up -> KEY_UP
        0x74: 104, // PageUp
        0x79: 109, // PageDown
        0x73: 102, // Home
        0x77: 107, // End

        // Punctuation
        0x1B: 12, // Minus
        0x18: 13, // Equal
        0x21: 26, // LeftBracket
        0x1E: 27, // RightBracket
        0x2A: 43, // Backslash
        0x29: 39, // Semicolon
        0x27: 40, // Quote
        0x32: 41, // Grave
        0x2B: 51, // Comma
        0x2F: 52, // Period
        0x2C: 53, // Slash

        // Modifiers (Ctrl = skip text in most Visual Novels!)
        0x38: 42,  // Left Shift
        0x3C: 54,  // Right Shift
        0x3B: 29,  // Left Control
        0x3E: 97,  // Right Control
        0x3A: 56,  // Left Option -> Left Alt
        0x3D: 100, // Right Option -> Right Alt

        // Function keys
        0x7A: 59, // F1
        0x78: 60, // F2
        0x63: 61, // F3
        0x76: 62, // F4
        0x60: 63, // F5
        0x61: 64, // F6
        0x62: 65, // F7
        0x64: 66, // F8
        0x65: 67, // F9
        0x6D: 68, // F10
        0x67: 87, // F11
        0x6F: 88, // F12
    ]

    public static func macToEvdev(_ macKeyCode: UInt16) -> UInt16? {
        table[macKeyCode]
    }
}
