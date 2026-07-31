//
//  TrackpadSurfaceView.swift
//  btpad
//
//  Multi-touch surface that reports raw finger events to the gesture engine.
//

#if os(iOS)
import SwiftUI
import UIKit

struct TouchSample: Equatable {
    var id: ObjectIdentifier
    var location: CGPoint
}

struct TrackpadSurfaceView: UIViewRepresentable {
    var onTouches: ([TouchSample], UITouch.Phase) -> Void

    func makeUIView(context: Context) -> TrackpadUIView {
        let view = TrackpadUIView()
        view.onTouches = onTouches
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: TrackpadUIView, context: Context) {
        uiView.onTouches = onTouches
    }
}

final class TrackpadUIView: UIView {
    var onTouches: (([TouchSample], UITouch.Phase) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isMultipleTouchEnabled = true
        isExclusiveTouch = true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit(event, phase: .began)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit(event, phase: .moved)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit(event, phase: .ended)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit(event, phase: .cancelled)
    }

    private func emit(_ event: UIEvent?, phase: UITouch.Phase) {
        // Prefer touches belonging to this view only (avoids mixed window touches).
        let pool = event?.touches(for: self) ?? event?.allTouches ?? []
        let active = pool.filter { $0.phase != .ended && $0.phase != .cancelled }
        let samples = active.map {
            TouchSample(id: ObjectIdentifier($0), location: $0.location(in: self))
        }
        onTouches?(samples, phase)
    }
}
#endif
