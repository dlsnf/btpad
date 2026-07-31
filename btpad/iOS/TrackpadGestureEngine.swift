//
//  TrackpadGestureEngine.swift
//  btpad
//
//  Modes (latched for whole contact sequence until all fingers up):
//  - pointer: 1 finger cursor / tap / tap-drag
//  - scroll:  2 fingers (never moves cursor, even if one finger lifts mid-gesture)
//  - home:    3+ finger swipe up
//

#if os(iOS)
import CoreGraphics
import Foundation
import UIKit

@MainActor
final class TrackpadGestureEngine {
    private enum Mode {
        case undecided
        case pointer
        case scroll
        case home
        case buttonDrag
    }

    private let settings: TrackpadSettings
    private let mouse: BLEHIDMouse

    /// Single-finger tap (left click). Used to dismiss the on-device keyboard.
    var onSingleFingerTap: (() -> Void)?

    private var lastPoints: [ObjectIdentifier: CGPoint] = [:]
    private var touchStartTime: Date?
    private var touchStartCentroid: CGPoint?
    private var mode: Mode = .undecided
    private var maxFingerCount = 0
    private var pathLength: CGFloat = 0
    private var didFireLongPress = false
    private var didHomeGesture = false
    private var multiFingerStartY: CGFloat?

    // While undecided with 1 finger, buffer motion (don't move cursor yet —
    // second finger may still arrive for scroll).
    private var pendingPointerDX: CGFloat = 0
    private var pendingPointerDY: CGFloat = 0

    // Scroll inertia
    private var lastScrollTime: CFTimeInterval?
    private var scrollVelocityY: CGFloat = 0
    private var didScroll = false
    private var inertiaWork: DispatchWorkItem?

    // Double-tap drag: tap once, then press+hold+move
    private var lastTapEndedAt: Date?
    private var buttonHeld = false

    private let longPressWorkItemStorage = LongPressBox()
    private let pointerCommitSlop: CGFloat = 10   // commit to pointer mode
    private let tapMaxPath: CGFloat = 14
    private let tapMaxDuration: TimeInterval = 0.38
    private let longPressDuration: TimeInterval = 0.45
    private let homeSwipeDistance: CGFloat = 70
    private let dragTapWindow: TimeInterval = 0.5
    private let dragEngageSlop: CGFloat = 4

    private let inertiaMinSpeed: CGFloat = 160
    private let inertiaStopSpeed: CGFloat = 18
    private let frameDt: CFTimeInterval = 1.0 / 90.0
    private let inertiaDecel: CGFloat = 2100

    init(settings: TrackpadSettings, mouse: BLEHIDMouse) {
        self.settings = settings
        self.mouse = mouse
    }

    func syncSettings() {
        mouse.applySettings(
            pointer: settings.pointerSensitivity,
            scroll: settings.scrollSensitivity,
            invertScroll: settings.invertScroll
        )
    }

    func handle(samples: [TouchSample], phase: UITouch.Phase) {
        // Settings applied from UI on change / appear — avoid per-move BLE spam.
        if !samples.isEmpty {
            maxFingerCount = max(maxFingerCount, samples.count)
        }

        // Second finger while already tracking → lock scroll for rest of gesture
        if samples.count >= 2, mode == .undecided || mode == .pointer || mode == .buttonDrag {
            enterScrollMode()
        }
        if samples.count >= 3, mode != .home {
            enterHomeMode()
        }

        switch phase {
        case .began:
            if lastPoints.isEmpty {
                cancelInertia()
                beginContact(samples)
            } else {
                // Additional finger landed
                cancelLongPress()
                if samples.count >= 2 { enterScrollMode() }
                if samples.count >= 3 { enterHomeMode() }
                // Reset last points to avoid huge jump from 1-finger last to 2-finger centroid
                updateLast(samples)
                if samples.count >= 3 {
                    multiFingerStartY = centroid(samples).y
                }
            }
        case .moved, .stationary:
            guard !samples.isEmpty else { return }
            move(samples)
        case .ended, .cancelled:
            if samples.isEmpty {
                endContact(cancelled: phase == .cancelled)
            } else {
                // Some fingers remain — if we were scrolling, stay in scroll (no cursor).
                if mode == .scroll || mode == .home {
                    // Only update last positions; do not convert leftover 1 finger to pointer.
                    updateLast(samples)
                } else {
                    move(samples)
                }
            }
        default:
            break
        }
    }

    // MARK: - Mode transitions

    private func enterScrollMode() {
        if mode == .scroll { return }
        // Drop any buffered pointer motion — never apply after choosing scroll.
        pendingPointerDX = 0
        pendingPointerDY = 0
        if buttonHeld {
            mouse.setButton(.left, down: false)
            buttonHeld = false
        }
        cancelLongPress()
        mode = .scroll
        didScroll = false
        lastTapEndedAt = nil
    }

    private func enterHomeMode() {
        pendingPointerDX = 0
        pendingPointerDY = 0
        if buttonHeld {
            mouse.setButton(.left, down: false)
            buttonHeld = false
        }
        cancelLongPress()
        mode = .home
        lastTapEndedAt = nil
    }

    private func enterPointerMode() {
        guard mode == .undecided else { return }
        mode = .pointer
        // Flush buffered motion now that we know it's a real pointer gesture
        if pendingPointerDX != 0 || pendingPointerDY != 0 {
            mouse.moveBy(dx: Float(pendingPointerDX), dy: Float(pendingPointerDY))
            pendingPointerDX = 0
            pendingPointerDY = 0
        }
    }

    private func enterButtonDragMode() {
        mode = .buttonDrag
        if !buttonHeld {
            buttonHeld = true
            mouse.setButton(.left, down: true)
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }
        // Don't flush pending as free cursor — drag starts with button down
        pendingPointerDX = 0
        pendingPointerDY = 0
    }

    // MARK: - Contact lifecycle

    private func beginContact(_ samples: [TouchSample]) {
        touchStartTime = Date()
        touchStartCentroid = centroid(samples)
        maxFingerCount = samples.count
        pathLength = 0
        didFireLongPress = false
        didHomeGesture = false
        didScroll = false
        scrollVelocityY = 0
        lastScrollTime = nil
        multiFingerStartY = samples.count >= 3 ? centroid(samples).y : nil
        pendingPointerDX = 0
        pendingPointerDY = 0
        buttonHeld = false

        if samples.count >= 3 {
            mode = .home
        } else if samples.count >= 2 {
            mode = .scroll
        } else if let t = lastTapEndedAt, Date().timeIntervalSince(t) <= dragTapWindow {
            // Second press after a tap → candidate for hold-drag
            mode = .undecided // will become buttonDrag once moved
            // Flag via lastTapEndedAt still set
        } else {
            mode = .undecided
        }

        updateLast(samples)

        if samples.count == 1,
           mode == .undecided,
           lastTapEndedAt == nil || Date().timeIntervalSince(lastTapEndedAt!) > dragTapWindow,
           settings.rightClickMode == .longPress {
            scheduleLongPress()
        }
    }

    private func move(_ samples: [TouchSample]) {
        let c = centroid(samples)

        // Track path from start for tap vs move
        if let start = touchStartCentroid {
            pathLength = max(pathLength, hypot(c.x - start.x, c.y - start.y))
        }

        switch mode {
        case .scroll:
            // ONLY scroll — never move cursor, even if samples.count drops to 1 mid-gesture
            if samples.count >= 2, let prev = avgLast(samples) {
                let dx = c.x - prev.x
                let dy = c.y - prev.y
                if abs(dx) > 0.03 || abs(dy) > 0.03 {
                    didScroll = true
                    noteScrollVelocity(dy: dy)
                    mouse.scroll(dx: Float(dx), dy: Float(dy))
                }
            } else if samples.count == 1 {
                // One finger left after scroll: ignore (cursor must not move)
            }
            updateLast(samples)

        case .home:
            if multiFingerStartY == nil { multiFingerStartY = c.y }
            if !didHomeGesture, let startY = multiFingerStartY, samples.count >= 3 {
                if startY - c.y >= homeSwipeDistance {
                    didHomeGesture = true
                    mouse.sendSystemHome()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
            updateLast(samples)

        case .buttonDrag:
            if samples.count == 1, let s = samples.first, let last = lastPoints[s.id] {
                let dx = s.location.x - last.x
                let dy = s.location.y - last.y
                if abs(dx) > 0.05 || abs(dy) > 0.05 {
                    mouse.moveBy(dx: Float(dx), dy: Float(dy))
                }
            }
            updateLast(samples)

        case .pointer:
            if samples.count == 1, let s = samples.first, let last = lastPoints[s.id] {
                let dx = s.location.x - last.x
                let dy = s.location.y - last.y
                if abs(dx) > 0.05 || abs(dy) > 0.05 {
                    mouse.moveBy(dx: Float(dx), dy: Float(dy))
                }
            }
            updateLast(samples)

        case .undecided:
            if samples.count >= 2 {
                enterScrollMode()
                updateLast(samples)
                return
            }
            if samples.count == 1, let s = samples.first, let last = lastPoints[s.id] {
                let dx = s.location.x - last.x
                let dy = s.location.y - last.y
                pendingPointerDX += dx
                pendingPointerDY += dy

                let pendingMag = hypot(pendingPointerDX, pendingPointerDY)
                let fromStart = touchStartCentroid.map {
                    hypot(s.location.x - $0.x, s.location.y - $0.y)
                } ?? pendingMag

                // Second press after tap + moved → hold-drag
                let isSecondPress = lastTapEndedAt.map { Date().timeIntervalSince($0) <= dragTapWindow } ?? false
                if isSecondPress, fromStart >= dragEngageSlop || pendingMag >= dragEngageSlop {
                    enterButtonDragMode()
                    mouse.moveBy(dx: Float(pendingPointerDX), dy: Float(pendingPointerDY))
                    pendingPointerDX = 0
                    pendingPointerDY = 0
                    updateLast(samples)
                    return
                }

                // Enough movement alone → pointer mode (cursor)
                if !isSecondPress, fromStart >= pointerCommitSlop || pendingMag >= pointerCommitSlop {
                    enterPointerMode()
                    updateLast(samples)
                    return
                }
            }
            updateLast(samples)
        }
    }

    private func endContact(cancelled: Bool) {
        // Release drag button if held
        if buttonHeld {
            mouse.setButton(.left, down: false)
            buttonHeld = false
            lastTapEndedAt = nil
            defer { resetContact(keepInertia: false) }
            mouse.resetScrollAccumulator()
            return
        }

        let fling = mode == .scroll && didScroll && abs(scrollVelocityY) >= inertiaMinSpeed
        defer { resetContact(keepInertia: fling) }

        if fling {
            startInertia(velocityY: scrollVelocityY)
            return
        }

        mouse.resetScrollAccumulator()

        if mode == .scroll || mode == .home || didHomeGesture || didFireLongPress {
            lastTapEndedAt = nil
            return
        }

        if cancelled {
            lastTapEndedAt = nil
            return
        }

        let duration = touchStartTime.map { Date().timeIntervalSince($0) } ?? 0
        let isTap = pathLength <= tapMaxPath
            && duration <= tapMaxDuration
            && maxFingerCount == 1
            && (mode == .undecided || mode == .pointer)

        // Second press released without enough move → another click
        let isSecondPress = lastTapEndedAt.map { Date().timeIntervalSince($0) <= dragTapWindow } ?? false
        if isSecondPress, mode == .undecided, isTap {
            lastTapEndedAt = Date()
            onSingleFingerTap?()
            mouse.click(.left)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }

        if maxFingerCount == 2, !didScroll, duration <= tapMaxDuration,
           settings.rightClickMode == .twoFingerTap {
            mouse.click(.right)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            lastTapEndedAt = nil
            return
        }

        if isTap {
            // Record for possible double-tap-drag
            lastTapEndedAt = Date()
            onSingleFingerTap?()
            mouse.click(.left)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }

        // Pointer move ended — clear tap chain
        if mode == .pointer {
            lastTapEndedAt = nil
        }
    }

    private func noteScrollVelocity(dy: CGFloat) {
        let now = CACurrentMediaTime()
        if let t0 = lastScrollTime {
            let dt = now - t0
            if dt > 0.001, dt < 0.08 {
                let inst = dy / CGFloat(dt)
                scrollVelocityY = scrollVelocityY * 0.35 + inst * 0.65
            }
        }
        lastScrollTime = now
    }

    private func startInertia(velocityY: CGFloat) {
        cancelInertia()
        var v = max(-4800, min(4800, velocityY))
        var last = CACurrentMediaTime()

        func tick() {
            let now = CACurrentMediaTime()
            var dt = now - last
            last = now
            if dt < 0.001 { dt = frameDt }
            if dt > 0.04 { dt = 0.04 }

            guard abs(v) >= inertiaStopSpeed else {
                mouse.resetScrollAccumulator()
                return
            }

            mouse.scroll(dx: 0, dy: Float(v * CGFloat(dt)))

            let sign: CGFloat = v >= 0 ? 1 : -1
            let next = abs(v) - inertiaDecel * CGFloat(dt)
            v = next > 0 ? sign * next : 0

            let work = DispatchWorkItem { tick() }
            inertiaWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + frameDt, execute: work)
        }
        tick()
    }

    private func cancelInertia() {
        inertiaWork?.cancel()
        inertiaWork = nil
    }

    private func scheduleLongPress() {
        cancelLongPress()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.mode == .undecided || self.mode == .pointer else { return }
            guard self.maxFingerCount == 1, !self.buttonHeld else { return }
            self.didFireLongPress = true
            self.lastTapEndedAt = nil
            self.mode = .pointer
            self.mouse.click(.right)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        longPressWorkItemStorage.item = work
        DispatchQueue.main.asyncAfter(deadline: .now() + longPressDuration, execute: work)
    }

    private func cancelLongPress() {
        longPressWorkItemStorage.item?.cancel()
        longPressWorkItemStorage.item = nil
    }

    private func resetContact(keepInertia: Bool) {
        cancelLongPress()
        if !keepInertia { cancelInertia() }
        lastPoints = [:]
        touchStartTime = nil
        touchStartCentroid = nil
        mode = .undecided
        maxFingerCount = 0
        pathLength = 0
        didFireLongPress = false
        didHomeGesture = false
        multiFingerStartY = nil
        didScroll = false
        lastScrollTime = nil
        pendingPointerDX = 0
        pendingPointerDY = 0
        buttonHeld = false
        if !keepInertia { scrollVelocityY = 0 }
    }

    private func updateLast(_ samples: [TouchSample]) {
        lastPoints = Dictionary(uniqueKeysWithValues: samples.map { ($0.id, $0.location) })
    }

    private func centroid(_ samples: [TouchSample]) -> CGPoint {
        avg(samples.map(\.location))
    }

    private func avg(_ pts: [CGPoint]) -> CGPoint {
        guard !pts.isEmpty else { return .zero }
        let s = pts.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: s.x / CGFloat(pts.count), y: s.y / CGFloat(pts.count))
    }

    private func avgLast(_ samples: [TouchSample]) -> CGPoint? {
        let pts = samples.compactMap { lastPoints[$0.id] }
        guard !pts.isEmpty else { return nil }
        return avg(pts)
    }
}

/// Avoid capturing DispatchWorkItem mutably in nested functions.
private final class LongPressBox {
    var item: DispatchWorkItem?
}
#endif
