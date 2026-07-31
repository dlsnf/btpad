//
//  MouseTypes.swift
//  btpad
//

import Foundation

enum MouseButton: String, Codable, Sendable {
    case left
    case right
    case middle
}

enum SwipeDirection: String, Codable, Sendable {
    case left
    case right
    case up
    case down
}
