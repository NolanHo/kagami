// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

namespace KagamiCore;

/// <summary>
/// Maps Win32 Virtual-Key codes (`VK_*`) to Linux `evdev` (`linux/input-event-codes.h`) codes
/// expected by `host-rs` headless Wayland & Portal input injection.
/// </summary>
public static class KeycodeMap
{
    private static readonly Dictionary<int, ushort> VkToEvdevTable = new()
    {
        // Escape & Function row
        [0x1B] = 1,   // VK_ESCAPE -> KEY_ESC
        [0x70] = 59,  // F1
        [0x71] = 60,  // F2
        [0x72] = 61,  // F3
        [0x73] = 62,  // F4
        [0x74] = 63,  // F5
        [0x75] = 64,  // F6
        [0x76] = 65,  // F7
        [0x77] = 66,  // F8
        [0x78] = 67,  // F9
        [0x79] = 68,  // F10
        [0x7A] = 87,  // F11
        [0x7B] = 88,  // F12

        // Digits & top punctuation
        [0xC0] = 41,  // ` ~
        [0x31] = 2,   // 1
        [0x32] = 3,   // 2
        [0x33] = 4,   // 3
        [0x34] = 5,   // 4
        [0x35] = 6,   // 5
        [0x36] = 7,   // 6
        [0x37] = 8,   // 7
        [0x38] = 9,   // 8
        [0x39] = 10,  // 9
        [0x30] = 11,  // 0
        [0xBD] = 12,  // - _
        [0xBB] = 13,  // = +
        [0x08] = 14,  // Backspace

        // Letters (QWERTY -> Linux evdev)
        [0x51] = 16,  // Q
        [0x57] = 17,  // W
        [0x45] = 18,  // E
        [0x52] = 19,  // R
        [0x54] = 20,  // T
        [0x59] = 21,  // Y
        [0x55] = 22,  // U
        [0x49] = 23,  // I
        [0x4F] = 24,  // O
        [0x50] = 25,  // P
        [0xDB] = 26,  // [
        [0xDD] = 27,  // ]
        [0xDC] = 43,  // backslash

        [0x41] = 30,  // A
        [0x53] = 31,  // S
        [0x44] = 32,  // D
        [0x46] = 33,  // F
        [0x47] = 34,  // G
        [0x48] = 35,  // H
        [0x4A] = 36,  // J
        [0x4B] = 37,  // K
        [0x4C] = 38,  // L
        [0xBA] = 39,  // ;
        [0xDE] = 40,  // '

        [0x5A] = 44,  // Z
        [0x58] = 45,  // X
        [0x43] = 46,  // C
        [0x56] = 47,  // V
        [0x42] = 48,  // B
        [0x4E] = 49,  // N
        [0x4D] = 50,  // M
        [0xBC] = 51,  // ,
        [0xBE] = 52,  // .
        [0xBF] = 53,  // /

        // Whitespace & Editing
        [0x09] = 15,  // Tab
        [0x0D] = 28,  // Enter
        [0x20] = 57,  // Space
        [0x14] = 58,  // CapsLock
        [0x2D] = 110, // Insert
        [0x2E] = 111, // Delete
        [0x24] = 102, // Home
        [0x23] = 107, // End
        [0x21] = 104, // PageUp
        [0x22] = 109, // PageDown

        // Arrows
        [0x26] = 103, // Up
        [0x28] = 108, // Down
        [0x25] = 105, // Left
        [0x27] = 106, // Right

        // Modifiers
        [0xA0] = 42,  // Left Shift
        [0xA1] = 54,  // Right Shift
        [0x10] = 42,  // Generic Shift
        [0xA2] = 29,  // Left Ctrl
        [0xA3] = 97,  // Right Ctrl
        [0x11] = 29,  // Generic Ctrl
        [0xA4] = 56,  // Left Alt
        [0xA5] = 100, // Right Alt
        [0x12] = 56,  // Generic Alt
        [0x5B] = 125, // Left Win -> KEY_LEFTMETA
        [0x5C] = 126, // Right Win -> KEY_RIGHTMETA
    };

    public static ushort? Win32VkToEvdev(int virtualKey) =>
        VkToEvdevTable.TryGetValue(virtualKey, out ushort code) ? code : null;
}
