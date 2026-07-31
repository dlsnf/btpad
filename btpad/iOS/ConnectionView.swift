//
//  ConnectionView.swift
//  btpad
//

#if os(iOS)
import SwiftUI

struct ConnectionView: View {
    @Bindable var mouse: BLEHIDMouse
    @Bindable var settings: TrackpadSettings
    @Environment(\.scenePhase) private var scenePhase
    /// Opacity-only blink (never animate position/scale/offset).
    @State private var blinkOpacity: Double = 1.0

    var body: some View {
        Group {
            if mouse.trackpadUnlocked {
                TrackpadView(mouse: mouse, settings: settings)
            } else {
                waiting
            }
        }
        .onAppear {
            mouse.start()
            UIApplication.shared.isIdleTimerDisabled = true
            mouse.applySettings(
                pointer: settings.pointerSensitivity,
                scroll: settings.scrollSensitivity,
                invertScroll: settings.invertScroll
            )
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                mouse.start()
            }
        }
        .onChange(of: settings.scrollSensitivity) { _, v in
            mouse.applySettings(
                pointer: settings.pointerSensitivity,
                scroll: v,
                invertScroll: settings.invertScroll
            )
        }
        .onChange(of: settings.invertScroll) { _, v in
            mouse.applySettings(
                pointer: settings.pointerSensitivity,
                scroll: settings.scrollSensitivity,
                invertScroll: v
            )
        }
        .onChange(of: settings.pointerSensitivity) { _, v in
            mouse.applySettings(
                pointer: v,
                scroll: settings.scrollSensitivity,
                invertScroll: settings.invertScroll
            )
        }
        // didBecomeActive is handled once inside BLEHIDMouse (avoid double start/watch).
    }

    private var waiting: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()

                // Opacity blink only — no symbolEffect, no offset/scale (those look like vertical bounce).
                Image(systemName: icon)
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(Color.accentColor)
                    .opacity(shouldBlinkIcon ? blinkOpacity : 1.0)
                    .onAppear { updateBlinkAnimation() }
                    .onChange(of: shouldBlinkIcon) { _, _ in updateBlinkAnimation() }

                Text(mouse.connectionEnabled ? mouse.state.title : "연결 꺼짐")
                    .font(.title2.weight(.semibold))

                Text(mouse.statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                // Bluetooth connection master switch
                VStack(spacing: 8) {
                    Toggle(isOn: connectionBinding) {
                        HStack(spacing: 10) {
                            Image(systemName: mouse.connectionEnabled
                                  ? "antenna.radiowaves.left.and.right"
                                  : "antenna.radiowaves.left.and.right.slash")
                            Text("Bluetooth 연결")
                                .font(.body.weight(.semibold))
                        }
                    }
                    .tint(.accentColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(.secondarySystemGroupedBackground))
                    )

                    Text(mouse.connectionEnabled
                         ? "켜짐 — 다른 기기가 “btpad”를 찾아 연결할 수 있습니다"
                         : "꺼짐 — 광고/연결을 받지 않습니다")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)

                if mouse.connectionEnabled {
                    if mouse.isAdvertising {
                        Text(mouse.displayName)
                            .font(.title3.weight(.bold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }

                    if mouse.hostAttached {
                        if mouse.userDismissedTrackpad {
                            Text(mouse.connectedHostLabel == "—"
                                 ? "호스트 연결 유지 중"
                                 : "\(mouse.connectedHostLabel) 연결 유지 중")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)

                            Button {
                                mouse.openTrackpad()
                            } label: {
                                Text("트랙패드 열기")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.horizontal, 40)
                            .padding(.top, 8)
                        } else if mouse.state == .connecting {
                            ProgressView()
                                .padding(.top, 6)
                            Text("연결/페어링 확인 중…\n잠시 후 트랙패드가 자동으로 열립니다")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    } else if mouse.state == .waiting || mouse.state == .booting {
                        Text(
                            """
                            iPhone 화면을 켠 채로 두세요.
                            기기 이름: btpad-m

                            ① 갤럭시에서 예전 btpad/btpad-m 삭제
                            ② “btpad-m” 탭
                            ③ iPhone에 페어링 창이 뜨면 허용
                               ← 이게 안 뜨면 연결이 안 된 것
                            ④ 15초 대기 (광고 다시 켜기 X)
                            """
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.top, 4)
                    }

                    Button {
                        mouse.releaseForOtherHosts()
                    } label: {
                        Text("광고 다시 켜기 (다시 찾기)")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.top, 8)
                }

                Spacer()
            }
            .navigationTitle("btpad")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SettingsOnlyView(settings: settings)
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                }
            }
        }
    }

    private var connectionBinding: Binding<Bool> {
        Binding(
            get: { mouse.connectionEnabled },
            set: { mouse.setConnectionEnabled($0) }
        )
    }

    /// Opacity blink while advertising / waiting / connecting.
    private var shouldBlinkIcon: Bool {
        mouse.connectionEnabled
            && (mouse.isAdvertising
                || mouse.state == .waiting
                || mouse.state == .booting
                || mouse.state == .connecting)
    }

    private var icon: String {
        if !mouse.connectionEnabled {
            return "antenna.radiowaves.left.and.right.slash"
        }
        switch mouse.state {
        case .needDevice: return "iphone.slash"
        case .needPermission, .bluetoothOff: return "antenna.radiowaves.left.and.right.slash"
        case .failed: return "exclamationmark.triangle"
        case .connecting: return "link"
        case .ready: return "checkmark.circle"
        case .waiting, .booting: return "computermouse"
        }
    }

    private func updateBlinkAnimation() {
        // Reset without inherited layout animation, then blink opacity only.
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { blinkOpacity = 1.0 }
        guard shouldBlinkIcon else { return }
        withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
            blinkOpacity = 0.35
        }
    }
}

struct SettingsOnlyView: View {
    @Bindable var settings: TrackpadSettings

    var body: some View {
        Form {
            Section("포인터") {
                VStack(alignment: .leading) {
                    Text("감도 \(settings.pointerSensitivity, specifier: "%.1f")")
                    Slider(value: $settings.pointerSensitivity, in: 0.4...3.0, step: 0.1)
                }
            }
            Section("스크롤") {
                VStack(alignment: .leading) {
                    Text("감도 \(settings.scrollSensitivity, specifier: "%.2f")")
                    Slider(value: $settings.scrollSensitivity, in: 0.15...2.0, step: 0.05)
                }
                Toggle("스크롤 상하 반전", isOn: $settings.invertScroll)
            }
            Section("우클릭") {
                Picker("방식", selection: $settings.rightClickMode) {
                    ForEach(TrackpadSettings.RightClickMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.inline)
            }
            Section("제스처") {
                Text(
                    """
                    한 손가락 이동 → 커서
                    한 손가락 탭 → 클릭
                    탭 후 다시 누르고 끌기 → 드래그(텍스트 선택)
                    두 손가락 이동 → 스크롤
                    세/네 손가락 위로 → 홈
                    □ 최근앱 · 홈 · ← 뒤로
                    """
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("설정")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
