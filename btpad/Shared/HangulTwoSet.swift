//
//  HangulTwoSet.swift
//  btpad
//
//  Maps Hangul jamo / syllables to 2-set (두벌식) QWERTY key characters
//  so remote Hangul IME receives the same physical keys.
//

import Foundation

enum HangulTwoSet {
    /// Returns Latin key sequence for 2-set Korean, or nil if not Hangul.
    static func keys(for character: Character) -> [Character]? {
        let s = String(character)
        guard let scalar = s.unicodeScalars.first else { return nil }
        let v = scalar.value

        // Compatibility jamo or choseong/jungseong/jongseong
        if let k = jamoKey[v] {
            return Array(k)
        }

        // Precomposed syllable AC00–D7A3
        guard v >= 0xAC00, v <= 0xD7A3 else { return nil }
        let sIndex = Int(v - 0xAC00)
        let cho = sIndex / (21 * 28)
        let jung = (sIndex % (21 * 28)) / 28
        let jong = sIndex % 28

        var out: [Character] = []
        out.append(contentsOf: choKeys[cho])
        out.append(contentsOf: jungKeys[jung])
        if jong > 0 {
            out.append(contentsOf: jongKeys[jong])
        }
        return out
    }

    // 초성 19
    private static let choKeys: [[Character]] = [
        Array("r"), Array("R"), Array("s"), Array("e"), Array("E"),
        Array("f"), Array("a"), Array("q"), Array("Q"), Array("t"),
        Array("T"), Array("d"), Array("w"), Array("W"), Array("c"),
        Array("z"), Array("x"), Array("v"), Array("g")
    ]

    // 중성 21
    private static let jungKeys: [[Character]] = [
        Array("k"), Array("o"), Array("i"), Array("O"), Array("j"),
        Array("p"), Array("u"), Array("P"), Array("h"), Array("hk"),
        Array("ho"), Array("hl"), Array("y"), Array("n"), Array("nj"),
        Array("np"), Array("nl"), Array("b"), Array("m"), Array("ml"),
        Array("l")
    ]

    // 종성 28 (index 0 = none)
    private static let jongKeys: [[Character]] = [
        [], Array("r"), Array("R"), Array("rt"), Array("s"), Array("sw"),
        Array("sg"), Array("e"), Array("f"), Array("fr"), Array("fa"),
        Array("fq"), Array("ft"), Array("fx"), Array("fv"), Array("fg"),
        Array("a"), Array("q"), Array("qt"), Array("t"), Array("T"),
        Array("d"), Array("w"), Array("c"), Array("z"), Array("x"),
        Array("v"), Array("g")
    ]

    // Single jamo (when iOS sends intermediate composition)
    private static let jamoKey: [UInt32: String] = [
        // Choseong
        0x3131: "r", 0x3132: "R", 0x3134: "s", 0x3137: "e", 0x3138: "E",
        0x3139: "f", 0x3141: "a", 0x3142: "q", 0x3143: "Q", 0x3145: "t",
        0x3146: "T", 0x3147: "d", 0x3148: "w", 0x3149: "W", 0x314A: "c",
        0x314B: "z", 0x314C: "x", 0x314D: "v", 0x314E: "g",
        // Jungseong
        0x314F: "k", 0x3150: "o", 0x3151: "i", 0x3152: "O", 0x3153: "j",
        0x3154: "p", 0x3155: "u", 0x3156: "P", 0x3157: "h", 0x315B: "y",
        0x315C: "n", 0x3160: "b", 0x3161: "m", 0x3163: "l",
        // Common compounds as multi-key
        0x3158: "hk", 0x3159: "ho", 0x315A: "hl",
        0x315D: "nj", 0x315E: "np", 0x315F: "nl", 0x3162: "ml"
    ]
}
