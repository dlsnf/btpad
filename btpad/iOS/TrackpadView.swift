//
//  TrackpadView.swift
//  btpad
//

#if os(iOS)
import SwiftUI

struct TrackpadView: View {
    @Bindable var mouse: BLEHIDMouse
    @Bindable var settings: TrackpadSettings
    @State private var engine: TrackpadGestureEngine?
    @State private var showSettings = false
    @State private var homeTapCount = 0
    @State private var homeTapWork: DispatchWorkItem?
    @State private var keyboardVisible = false
    /// Tracks whether remote recents/overview is expected open (toggle close = Back).
    @State private var recentsOpen = false
    @State private var recentsResetWork: DispatchWorkItem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TrackpadSurfaceView { samples, phase in
                // Cursor/scroll stay active while keyboard is up; single tap dismisses KB
                engine?.handle(samples: samples, phase: phase)
            }
            .ignoresSafeArea()
            .background(
                ZStack {
                    LinearGradient(
                        colors: [Color(white: 0.14), Color(white: 0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    TrackpadGrid()
                        .opacity(0.12)
                        .allowsHitTesting(false)
                }
                .ignoresSafeArea()
            )

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 12)
                    .padding(.top, 6)

                Spacer(minLength: 0)
                    .allowsHitTesting(false)

                bottomBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            // Bottom chrome must receive button taps above the trackpad surface
            .zIndex(1)

            // System keyboard host (first-responder only — does not block trackpad/buttons).
            VStack {
                Spacer()
                KeyCaptureField(
                    isActive: $keyboardVisible,
                    onLanguageChanged: { hangul in
                        mouse.syncRemoteLanguage(localIsHangul: hangul)
                    },
                    onInsert: { text in mouse.typeText(text) },
                    onDelete: { mouse.typeBackspace() },
                    onReturn: { mouse.typeReturn() }
                )
                .frame(height: keyboardVisible ? 40 : 0)
                .frame(maxWidth: .infinity)
                .opacity(0.02)
                .padding(.bottom, keyboardVisible ? 88 : 0)
            }
            .allowsHitTesting(false)
            .zIndex(0)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            if engine == nil {
                engine = TrackpadGestureEngine(settings: settings, mouse: mouse)
            }
            // Trackpad tap while keyboard is up → dismiss (remote click still sent).
            engine?.onSingleFingerTap = {
                keyboardVisible = false
            }
            engine?.syncSettings()
        }
        .onDisappear {
            keyboardVisible = false
            recentsOpen = false
            recentsResetWork?.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsOnlyView(settings: settings)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("완료") {
                                engine?.syncSettings()
                                showSettings = false
                            }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            squareIcon(system: "xmark") {
                keyboardVisible = false
                mouse.closeTrackpad()
            }

            Spacer(minLength: 8)

            VStack(spacing: 2) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(mouse.hostAttached ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(mouse.displayName)
                        .font(.subheadline.weight(.semibold))
                }
                Text(mouse.hostAttached ? mouse.connectedHostLabel : "대기 중")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.10))
            )

            Spacer(minLength: 8)

            squareIcon(system: "slider.horizontal.3") {
                showSettings = true
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                squareText("좌클릭") { mouse.click(.left) }
                squareText("우클릭") { mouse.click(.right) }
            }

            HStack(spacing: 10) {
                squareLabeled(system: "square.on.square", title: "최근앱") {
                    handleRecentsTap()
                }
                squareLabeled(system: "house.fill", title: "홈") {
                    handleHomeTap()
                }
                squareLabeled(system: "chevron.backward", title: "뒤로") {
                    markRecentsClosed()
                    mouse.sendSystemBack()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                squareLabeled(
                    system: keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard",
                    title: keyboardVisible ? "닫기" : "키보드"
                ) {
                    keyboardVisible.toggle()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }

            if keyboardVisible {
                HStack {
                    Spacer(minLength: 0)
                    // Remote-only toggle (does not switch iPhone keyboard language)
                    Button {
                        mouse.toggleRemoteLanguage()
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "character.textbox")
                                .font(.system(size: 14, weight: .semibold))
                            Text("한/영")
                                .font(.subheadline.weight(.bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.white.opacity(0.20))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.32), lineWidth: 1)
                        )
                    }
                    .buttonStyle(PadPressButtonStyle())
                    .accessibilityLabel("원격 한영 전환")
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
        )
    }

    private func squareIcon(system: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
                )
        }
        .buttonStyle(PadPressButtonStyle())
    }

    private func squareText(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.16))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
                )
        }
        .buttonStyle(PadPressButtonStyle())
    }

    private func squareLabeled(system: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: system)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
            )
        }
        .buttonStyle(PadPressButtonStyle())
        .accessibilityLabel(title)
    }

    private func handleRecentsTap() {
        if recentsOpen {
            // Second press while overview open → Back (closes multitasking)
            markRecentsClosed()
            mouse.sendSystemBack()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else {
            markRecentsOpen()
            mouse.sendAppSwitch()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    private func markRecentsOpen() {
        recentsOpen = true
        recentsResetWork?.cancel()
        // If user picks an app from overview we never hear about it — expire toggle state.
        let work = DispatchWorkItem { recentsOpen = false }
        recentsResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func markRecentsClosed() {
        recentsOpen = false
        recentsResetWork?.cancel()
        recentsResetWork = nil
    }

    private func handleHomeTap() {
        homeTapCount += 1
        homeTapWork?.cancel()
        if homeTapCount >= 2 {
            homeTapCount = 0
            homeTapWork = nil
            // Double-home opens recents/overview
            markRecentsOpen()
            mouse.sendAppSwitch()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return
        }
        let work = DispatchWorkItem {
            if homeTapCount == 1 {
                markRecentsClosed()
                mouse.sendSystemHome()
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            homeTapCount = 0
            homeTapWork = nil
        }
        homeTapWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: work)
    }
}

private struct PadPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .brightness(configuration.isPressed ? -0.08 : 0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct TrackpadGrid: View {
    var body: some View {
        Canvas { context, size in
            let step: CGFloat = 32
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = 0
            while y <= size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            context.stroke(path, with: .color(.white.opacity(0.35)), lineWidth: 0.5)
        }
    }
}
#endif
