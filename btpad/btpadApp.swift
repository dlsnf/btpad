//
//  btpadApp.swift
//  btpad
//

import SwiftUI

@main
struct btpadApp: App {
    init() {
        #if os(iOS)
        BLEHIDMouse.shared.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if os(iOS)
            ContentView()
                .preferredColorScheme(.dark)
            #else
            ContentView()
            #endif
        }
    }
}
