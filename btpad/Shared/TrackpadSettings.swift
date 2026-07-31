//
//  TrackpadSettings.swift
//  btpad
//

import Foundation
import SwiftUI

@Observable
final class TrackpadSettings {
    private enum Keys {
        static let pointerSensitivity = "pointerSensitivity"
        static let scrollSensitivity = "scrollSensitivityV3"
        static let naturalScroll = "naturalScroll" // legacy
        static let invertScroll = "invertScrollV3"
        static let rightClickMode = "rightClickMode"
    }

    enum RightClickMode: String, CaseIterable, Identifiable {
        case twoFingerTap
        case longPress

        var id: String { rawValue }

        var title: String {
            switch self {
            case .twoFingerTap: return "두 손가락 탭"
            case .longPress: return "길게 누르기"
            }
        }
    }

    var pointerSensitivity: Double {
        didSet { UserDefaults.standard.set(pointerSensitivity, forKey: Keys.pointerSensitivity) }
    }

    var scrollSensitivity: Double {
        didSet { UserDefaults.standard.set(scrollSensitivity, forKey: Keys.scrollSensitivity) }
    }

    /// When true, vertical two-finger scroll direction is inverted. Default on.
    var invertScroll: Bool {
        didSet { UserDefaults.standard.set(invertScroll, forKey: Keys.invertScroll) }
    }

    var rightClickMode: RightClickMode {
        didSet { UserDefaults.standard.set(rightClickMode.rawValue, forKey: Keys.rightClickMode) }
    }

    init() {
        let defaults = UserDefaults.standard
        pointerSensitivity = defaults.object(forKey: Keys.pointerSensitivity) as? Double ?? 1.4
        // Lower default — previous values felt too strong on Android.
        scrollSensitivity = defaults.object(forKey: Keys.scrollSensitivity) as? Double ?? 0.28
        if defaults.object(forKey: Keys.invertScroll) != nil {
            invertScroll = defaults.bool(forKey: Keys.invertScroll)
        } else {
            // Default ON = natural (content follows finger). Sign fixed in scroll().
            invertScroll = true
        }
        if let raw = defaults.string(forKey: Keys.rightClickMode),
           let mode = RightClickMode(rawValue: raw) {
            rightClickMode = mode
        } else {
            rightClickMode = .twoFingerTap
        }
    }
}
