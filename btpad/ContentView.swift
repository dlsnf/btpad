//
//  ContentView.swift
//  btpad
//

import SwiftUI

struct ContentView: View {
    @State private var settings = TrackpadSettings()

    var body: some View {
        #if os(iOS)
        ConnectionView(mouse: BLEHIDMouse.shared, settings: settings)
        #else
        VStack(spacing: 16) {
            Text("btpad")
                .font(.largeTitle.bold())
            Text("이 앱은 iPhone에서만 실행합니다.\nMac에서는 앱을 실행하지 마세요.\n시스템 설정 → Bluetooth 에서 “btpad”에 연결하세요.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(minWidth: 360, minHeight: 220)
        #endif
    }
}

#Preview {
    ContentView()
}
