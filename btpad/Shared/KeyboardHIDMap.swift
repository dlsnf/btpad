//
//  KeyboardHIDMap.swift
//  btpad
//
//  Maps characters / special keys to USB HID keyboard usage IDs.
//

import Foundation

enum KeyboardHIDMap {
    struct KeyStroke {
        var modifiers: UInt8 // bit0 LCtrl … bit3 LGUI, bit4 RCtrl …
        var keyCode: UInt8
    }

    static let modLeftShift: UInt8 = 0x02
    static let modLeftCtrl: UInt8 = 0x01
    static let modLeftAlt: UInt8 = 0x04
    static let modLeftGUI: UInt8 = 0x08

    static let keyEnter: UInt8 = 0x28
    static let keyEscape: UInt8 = 0x29
    static let keyBackspace: UInt8 = 0x2A
    static let keyTab: UInt8 = 0x2B
    static let keySpace: UInt8 = 0x2C

    /// Map a single Unicode character to a keystroke (US QWERTY). Returns nil if unsupported.
    static func stroke(for character: Character) -> KeyStroke? {
        if character == " " { return KeyStroke(modifiers: 0, keyCode: keySpace) }
        if character == "\n" || character == "\r" {
            return KeyStroke(modifiers: 0, keyCode: keyEnter)
        }
        if character == "\t" { return KeyStroke(modifiers: 0, keyCode: keyTab) }

        let s = String(character)
        guard s.utf8.count == 1, let u = s.utf8.first else { return nil }
        // ASCII only for direct HID mapping
        guard u < 127 else { return nil }

        let table: [UInt8: (UInt8, Bool)] = [
            // (keycode, needsShift)
            0x61: (0x04, false), // a
            0x62: (0x05, false),
            0x63: (0x06, false),
            0x64: (0x07, false),
            0x65: (0x08, false),
            0x66: (0x09, false),
            0x67: (0x0A, false),
            0x68: (0x0B, false),
            0x69: (0x0C, false),
            0x6A: (0x0D, false),
            0x6B: (0x0E, false),
            0x6C: (0x0F, false),
            0x6D: (0x10, false),
            0x6E: (0x11, false),
            0x6F: (0x12, false),
            0x70: (0x13, false),
            0x71: (0x14, false),
            0x72: (0x15, false),
            0x73: (0x16, false),
            0x74: (0x17, false),
            0x75: (0x18, false),
            0x76: (0x19, false),
            0x77: (0x1A, false),
            0x78: (0x1B, false),
            0x79: (0x1C, false),
            0x7A: (0x1D, false), // z
            0x41: (0x04, true),  // A
            0x42: (0x05, true),
            0x43: (0x06, true),
            0x44: (0x07, true),
            0x45: (0x08, true),
            0x46: (0x09, true),
            0x47: (0x0A, true),
            0x48: (0x0B, true),
            0x49: (0x0C, true),
            0x4A: (0x0D, true),
            0x4B: (0x0E, true),
            0x4C: (0x0F, true),
            0x4D: (0x10, true),
            0x4E: (0x11, true),
            0x4F: (0x12, true),
            0x50: (0x13, true),
            0x51: (0x14, true),
            0x52: (0x15, true),
            0x53: (0x16, true),
            0x54: (0x17, true),
            0x55: (0x18, true),
            0x56: (0x19, true),
            0x57: (0x1A, true),
            0x58: (0x1B, true),
            0x59: (0x1C, true),
            0x5A: (0x1D, true),
            0x31: (0x1E, false), // 1
            0x32: (0x1F, false),
            0x33: (0x20, false),
            0x34: (0x21, false),
            0x35: (0x22, false),
            0x36: (0x23, false),
            0x37: (0x24, false),
            0x38: (0x25, false),
            0x39: (0x26, false),
            0x30: (0x27, false), // 0
            0x21: (0x1E, true),  // !
            0x40: (0x1F, true),  // @
            0x23: (0x20, true),  // #
            0x24: (0x21, true),  // $
            0x25: (0x22, true),  // %
            0x5E: (0x23, true),  // ^
            0x26: (0x24, true),  // &
            0x2A: (0x25, true),  // *
            0x28: (0x26, true),  // (
            0x29: (0x27, true),  // )
            0x2D: (0x2D, false), // -
            0x5F: (0x2D, true),  // _
            0x3D: (0x2E, false), // =
            0x2B: (0x2E, true),  // +
            0x5B: (0x2F, false), // [
            0x7B: (0x2F, true),  // {
            0x5D: (0x30, false), // ]
            0x7D: (0x30, true),  // }
            0x5C: (0x31, false), // \
            0x7C: (0x31, true),  // |
            0x3B: (0x33, false), // ;
            0x3A: (0x33, true),  // :
            0x27: (0x34, false), // '
            0x22: (0x34, true),  // "
            0x60: (0x35, false), // `
            0x7E: (0x35, true),  // ~
            0x2C: (0x36, false), // ,
            0x3C: (0x36, true),  // <
            0x2E: (0x37, false), // .
            0x3E: (0x37, true),  // >
            0x2F: (0x38, false), // /
            0x3F: (0x38, true),  // ?
        ]

        guard let (code, shift) = table[u] else { return nil }
        return KeyStroke(modifiers: shift ? modLeftShift : 0, keyCode: code)
    }
}
