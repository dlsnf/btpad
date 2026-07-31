//
//  BLEHIDMouse.swift
//  btpad
//
//  BLE HID-over-GATT (HOGP) peripheral — appears to hosts as a system mouse.
//
//  Advertises: local name "btpad" + service UUID 0x1812 (Human Interface Device)
//  GATT primary services:
//    • 0x1812 HID     — Report Map, input reports (mouse / consumer / keyboard), Boot Mouse
//    • 0x180F Battery — optional, common on real mice
//    • 0x180A DIS     — manufacturer / model / PnP ID
//  Report layout: RID1 mouse, RID2 home/back, RID3 app-switch, RID4 keyboard.
//  Auto-opens trackpad UI when a host enables mouse notifications.
//

#if os(iOS)
import CoreBluetooth
import Foundation
import Observation
import os
import UIKit

private let log = Logger(subsystem: "com.dlsnf.btpad", category: "BLE")

enum PadState: Equatable {
    case booting
    case needDevice
    case needPermission
    case bluetoothOff
    case waiting
    case connecting
    case ready
    case failed(String)

    var title: String {
        switch self {
        case .booting: return "준비 중"
        case .needDevice: return "iPhone에서 실행"
        case .needPermission: return "Bluetooth 권한 필요"
        case .bluetoothOff: return "Bluetooth 꺼짐"
        case .waiting: return "연결 대기"
        case .connecting: return "연결 중"
        case .ready: return "연결됨"
        case .failed(let s): return s
        }
    }
}

@Observable
final class BLEHIDMouse: NSObject {
    static let shared = BLEHIDMouse()
    /// Distinct name so Galaxy drops stale “btpad” bond cache from earlier profiles.
    static let advName = "btpad-m"
    private static let advServiceUUID = CBUUID(string: "1812")

    private(set) var state: PadState = .booting
    private(set) var statusText = ""
    private(set) var displayName = advName
    private(set) var isAdvertising = false
    private(set) var trackpadUnlocked = false
    private(set) var hostAttached = false
    /// True while at least one host has mouse input open.
    private(set) var hostCount = 0
    /// Short label(s) for currently connected host central(s), e.g. "B1F674E6".
    private(set) var connectedHostLabel = "—"
    /// User closed trackpad while still connected — do not auto-reopen until they tap or host drops.
    private(set) var userDismissedTrackpad = false
    /// User-controlled: advertise / accept host connections.
    private(set) var connectionEnabled: Bool

    var pointerSensitivity = 1.4
    var scrollSensitivity = 1.2
    /// Vertical scroll invert (default on).
    var invertScroll = true
    /// Fractional wheel accumulator for smoother scrolling.
    private var scrollRemainder: Double = 0

    private var manager: CBPeripheralManager?
    private let queue = DispatchQueue(label: "com.dlsnf.btpad.ble")
    private var started = false
    private var building = false
    private var pendingAdds = 0

    private var mouseReportChar: CBMutableCharacteristic?
    private var bootMouseChar: CBMutableCharacteristic?
    private var consumerReportChar: CBMutableCharacteristic?  // RID 2 Home/Back
    private var consumerArrayChar: CBMutableCharacteristic?   // RID 3 App Switch
    private var keyboardReportChar: CBMutableCharacteristic?  // RID 4 Keyboard
    private var keyboardLEDChar: CBMutableCharacteristic?     // RID 4 Output (LEDs)
    private var buttonMask: UInt8 = 0
    private var pending: [Data] = []
    private var notifyReady = true
    private var keySerial = 0
    private var notifyQueue: [(CBMutableCharacteristic, Data)] = []
    private(set) var remoteHangulIME = true
    private var languageBaselineSet = false
    private var lastLocalIsHangul: Bool?

    private var mouseCentrals: Set<UUID> = []
    private var bootCentrals: Set<UUID> = []
    private var consumerCentrals: Set<UUID> = []
    private var batteryCentrals: Set<UUID> = []

    private var autoOpenWork: DispatchWorkItem?
    private var advKeepAliveWork: DispatchWorkItem?
    private var reconnectPokeGeneration = 0
    private var reconnectLoopWork: DispatchWorkItem?
    /// Avoid stacking reconnect watches (start + onAppear + didBecomeActive races).
    private var reconnectWatchArmed = false
    private var lastActiveNudgeAt: Date = .distantPast
    private var lastStartAt: Date = .distantPast
    private var foregroundObserver: NSObjectProtocol?
    /// First time we saw a mouse host for the current link (for stable open delay).
    private var mouseHostSince: Date?
    /// Cold-start / relaunch window for reconnect messaging / keep-alive cadence.
    private var launchReconnectUntil: Date = .distantPast
    private var softBounceInFlight = false
    /// After any host GATT activity, freeze ADV restarts briefly so mid-pair isn't killed.
    private var pairingQuietUntil: Date = .distantPast
    /// True once HID GATT has been published (or restored) this process.
    private var gattReady = false
    /// True after startAdvertising until stop — `isAdvertising` lags until the callback.
    private var advertisingRequested = false
    /// When we last called startAdvertising (to detect stale pending flags).
    private var advertisingRequestedAt: Date = .distantPast
    /// Prevents rapid GATT teardown while a host is mid-pair.
    private var lastRebuildAt: Date = .distantPast
    private var rebuildGeneration = 0
    /// Last known manager.isAdvertising — log edges (host connect often stops ADV).
    private var lastAdvLive: Bool?
    private static let restoreID = "com.dlsnf.btpad.ble.peripheral"
    private static let lastHostKey = "btpad.lastHostShortID"
    private static let hasPairedHostKey = "btpad.hasPairedHost"
    private static let lastPairAtKey = "btpad.lastPairAt"
    private static let connectionEnabledKey = "btpad.connectionEnabled"

    /// True after at least one successful host subscription (this install).
    /// Persisted so relaunch uses auto-reconnect messaging + longer ADV window.
    private var hasPairedHost: Bool {
        get {
            let d = UserDefaults.standard
            if d.bool(forKey: Self.hasPairedHostKey) { return true }
            return d.string(forKey: Self.lastHostKey) != nil
        }
        set {
            if newValue {
                rememberPairedHost(shortID: UserDefaults.standard.string(forKey: Self.lastHostKey))
            } else {
                let d = UserDefaults.standard
                d.set(false, forKey: Self.hasPairedHostKey)
                d.removeObject(forKey: Self.lastHostKey)
                d.removeObject(forKey: Self.lastPairAtKey)
            }
        }
    }

    /// Durable save — force disk write so force-quit right after pair still remembers.
    private func rememberPairedHost(shortID: String?) {
        let d = UserDefaults.standard
        d.set(true, forKey: Self.hasPairedHostKey)
        if let shortID, !shortID.isEmpty {
            d.set(shortID, forKey: Self.lastHostKey)
        }
        d.set(Date().timeIntervalSince1970, forKey: Self.lastPairAtKey)
        // synchronize is discouraged but helps survive immediate kill after first pair.
        d.synchronize()
        bleLog(
            "rememberPairedHost id=\(shortID ?? d.string(forKey: Self.lastHostKey) ?? "-") " +
            "flag=\(d.bool(forKey: Self.hasPairedHostKey))"
        )
    }

    // No encryptionRequired: pair dialogs appeared but Galaxy dropped after bond
    // with encrypt=yes and zero ATT callbacks. Open attrs let HID CCCD complete.
    private let hidInputProperties: CBCharacteristicProperties = [.read, .notify]
    private let hidInputPermissions: CBAttributePermissions = [.readable]
    private let hidMapPermissions: CBAttributePermissions = [.readable]

    private let hidUUID = CBUUID(string: "00001812-0000-1000-8000-00805F9B34FB")
    private let batUUID = CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB")
    private let disUUID = CBUUID(string: "0000180A-0000-1000-8000-00805F9B34FB")

    private let cHIDInfo = CBUUID(string: "2A4A")
    private let cReportMap = CBUUID(string: "2A4B")
    private let cControl = CBUUID(string: "2A4C")
    private let cReport = CBUUID(string: "2A4D")
    private let cProtocol = CBUUID(string: "2A4E")
    private let cBootMouse = CBUUID(string: "2A33")
    private let cBattery = CBUUID(string: "2A19")
    private let cManufacturer = CBUUID(string: "2A29")
    private let cModel = CBUUID(string: "2A24")
    private let cPnP = CBUUID(string: "2A50")
    private let dReportRef = CBUUID(string: "2908")

    private static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// True only when host enabled mouse input (RID1 or Boot Mouse) — not keyboard/consumer alone.
    private var canSendInput: Bool {
        !mouseCentrals.isEmpty || !bootCentrals.isEmpty
    }

    /// Host is a real mouse channel, not a partial HID probe.
    private var hasLiveMouseChannel: Bool {
        canSendInput && connectionEnabled && gattReady
    }

    private override init() {
        let saved = UserDefaults.standard.object(forKey: Self.connectionEnabledKey) as? Bool
        connectionEnabled = saved ?? true
        super.init()
        #if targetEnvironment(simulator)
        state = .needDevice
        statusText = "실제 iPhone에서 실행하세요."
        #else
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.onAppBecameActive()
        }
        #endif
    }

    func start() {
        bleLog("start()")
        if Self.isSimulator {
            ui(.needDevice, "실제 iPhone에서 실행하세요.")
            return
        }
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        let now = Date()
        if now.timeIntervalSince(lastStartAt) < 1.0, manager != nil {
            bleLog("start() debounced")
            queue.async { [weak self] in
                guard let self else { return }
                self.userDismissedTrackpad = false
                if self.canSendInput {
                    self.scheduleAutoOpen(delay: 0.15)
                } else {
                    // App reopened → re-advertise so bonded Galaxy can auto-attach.
                    self.beginAutoReconnectWindow(reason: "start debounced")
                    self.ensureAdvertisingIfNeeded()
                }
            }
            return
        }
        lastStartAt = now
        userDismissedTrackpad = false
        if hasPairedHost {
            launchReconnectUntil = Date().addingTimeInterval(180)
        }
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func onAppBecameActive() {
        queue.async { [weak self] in
            guard let self else { return }
            let now = Date()
            if now.timeIntervalSince(self.lastActiveNudgeAt) < 2.0 { return }
            self.lastActiveNudgeAt = now
            self.bleLog(
                "onAppBecameActive sub=\(self.canSendInput) adv=\(self.manager?.isAdvertising == true) " +
                "gatt=\(self.gattReady) paired=\(self.hasPairedHost)"
            )
            guard self.connectionEnabled else { return }
            guard let m = self.manager, m.state == .poweredOn else {
                // Manager not ready yet — start path will advertise when poweredOn.
                return
            }
            if self.canSendInput {
                if !self.userDismissedTrackpad { self.scheduleAutoOpen(delay: 0.2) }
                return
            }
            // Like powering a real mouse back on: advertise and wait for host auto-connect.
            self.userDismissedTrackpad = false
            self.beginAutoReconnectWindow(reason: "became active")
            if self.gattReady {
                self.ensureAdvertisingIfNeeded()
                if !self.trackpadUnlocked {
                    self.ui(.waiting, self.hasPairedHost ? self.reconnectingMessage : self.waitingMessage)
                }
            } else if !self.building {
                self.build()
            }
        }
    }

    /// Extend reconnect window — host (Galaxy) must reattach; we only keep ADV stable.
    /// No timed forceRebuild/ADV thrash (that broke first-time pairing).
    private func beginAutoReconnectWindow(reason: String) {
        guard hasPairedHost, connectionEnabled, !canSendInput else { return }
        launchReconnectUntil = Date().addingTimeInterval(180)
        // Allow ADV restart only if it actually dropped (not mid-pair thrash).
        if Date() > pairingQuietUntil {
            pairingQuietUntil = .distantPast
        }
        bleLog("autoReconnect window 180s (\(reason)) — stable ADV only")
    }

    /// First-screen toggle: start/stop advertising and drop hosts when off.
    ///
    /// OFF = power off (drop link). ON = power on (re-advertise).
    /// The host (Galaxy) must reattach — we cannot dial out. After intentional
    /// disconnect many Androids need a fresh ADV edge or one tap on the device.
    func setConnectionEnabled(_ enabled: Bool) {
        bleLog("setConnectionEnabled \(enabled) paired=\(hasPairedHost)")
        connectionEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.connectionEnabledKey)
        if enabled {
            userDismissedTrackpad = false
            trackpadUnlocked = false
            pairingQuietUntil = .distantPast
            launchReconnectUntil = Date().addingTimeInterval(180)
            ui(.booting, hasPairedHost ? reconnectingMessage : waitingMessage)
            queue.async { [weak self] in
                guard let self else { return }
                if self.manager == nil {
                    self.started = false
                    self.startLocked()
                } else if self.manager?.state == .poweredOn {
                    // Services were removed on OFF — republish GATT + ADV once. No ADV thrash.
                    self.forceRebuild(reason: "connection enabled")
                }
            }
        } else {
            trackpadUnlocked = false
            userDismissedTrackpad = false
            cancelAutoOpen()
            cancelReconnectLoop()
            queue.async { [weak self] in
                guard let self else { return }
                self.clearSubscriptionState()
                self.pairingQuietUntil = .distantPast
                if let m = self.manager {
                    m.stopAdvertising()
                    // Drop link so host fully disconnects (toggle OFF = disconnect).
                    m.removeAllServices()
                }
                self.building = false
                self.gattReady = false
                self.isAdvertising = false
                self.advertisingRequested = false
                self.advertisingRequestedAt = .distantPast
                self.mouseReportChar = nil
                self.bootMouseChar = nil
                self.consumerReportChar = nil
                self.consumerArrayChar = nil
                self.keyboardReportChar = nil
                self.keyboardLEDChar = nil
            }
            ui(.waiting, connectionOffMessage)
        }
    }

    /// Push settings from UI (must apply immediately, not only on next touch).
    func applySettings(pointer: Double, scroll: Double, invertScroll: Bool) {
        pointerSensitivity = pointer
        scrollSensitivity = scroll
        self.invertScroll = invertScroll
        bleLog("applySettings scroll=\(scroll) invert=\(invertScroll)")
    }

    func openTrackpad() {
        guard hasLiveMouseChannel else {
            bleLog("openTrackpad REFUSED — no live mouse (mouseC=\(mouseCentrals.count) bootC=\(bootCentrals.count))")
            trackpadUnlocked = false
            ui(.waiting, hasPairedHost ? reconnectingMessage : waitingMessage)
            return
        }
        userDismissedTrackpad = false
        trackpadUnlocked = true
        cancelAutoOpen()
        bleLog("openTrackpad OK hosts=\(hostCount) mouseC=\(mouseCentrals.count)")
        ui(.ready, readyMessage)
    }

    func closeTrackpad() {
        // Keep BLE link — stay on home screen until user taps “트랙패드 열기”.
        trackpadUnlocked = false
        userDismissedTrackpad = true
        cancelAutoOpen()
        bleLog("closeTrackpad keepLink=\(canSendInput) dismissed=true")
        if canSendInput {
            ui(.connecting, dismissedWhileConnectedMessage)
        } else if isAdvertising {
            ui(.waiting, hasPairedHost ? reconnectingMessage : waitingMessage)
        } else {
            ui(.waiting, waitingMessage)
        }
    }

    /// Manual re-advertise only (user tapped). Never auto-bounce during pair.
    func releaseForOtherHosts() {
        bleLog("releaseForOtherHosts hosts=\(hostCount) gatt=\(gattReady)")
        trackpadUnlocked = false
        userDismissedTrackpad = false
        cancelAutoOpen()
        launchReconnectUntil = Date().addingTimeInterval(180)
        pairingQuietUntil = .distantPast
        ui(.waiting, rePairMessage)
        queue.async { [weak self] in
            guard let self else { return }
            self.clearSubscriptionState()
            if self.gattReady, self.manager?.state == .poweredOn {
                self.softBounceAdvertising(reason: "user re-pair")
            } else {
                self.forceRebuild(reason: "user re-pair cold")
            }
        }
    }

    // MARK: - Input

    func moveBy(dx: Float, dy: Float) {
        let s = Float(pointerSensitivity)
        var ix = Int((dx * s).rounded())
        var iy = Int((dy * s).rounded())
        if ix == 0, abs(dx * s) >= 0.35 { ix = dx > 0 ? 1 : -1 }
        if iy == 0, abs(dy * s) >= 0.35 { iy = dy > 0 ? 1 : -1 }
        guard ix != 0 || iy != 0 else { return }
        queue.async { [weak self] in
            guard let self, self.canSendInput else { return }
            self.sendMouse(dx: ix, dy: iy, wheel: 0)
        }
    }

    func setButton(_ button: MouseButton, down: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let bit: UInt8
            switch button {
            case .left: bit = 1
            case .right: bit = 2
            case .middle: bit = 4
            }
            let prev = self.buttonMask
            if down {
                guard self.canSendInput else { return }
                self.buttonMask |= bit
            } else {
                self.buttonMask &= ~bit
            }
            guard self.canSendInput else { return }
            if self.buttonMask != prev || down {
                self.sendMouse(dx: 0, dy: 0, wheel: 0)
            }
        }
    }

    func click(_ button: MouseButton) {
        bleLog("click \(button)")
        setButton(button, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.setButton(button, down: false)
        }
    }

    /// Two-finger scroll — always emit ±1 wheel ticks for smoother host animation.
    func scroll(dx: Float, dy: Float) {
        let sens = scrollSensitivity
        let invert = invertScroll
        queue.async { [weak self] in
            guard let self, self.canSendInput else { return }
            // UIKit: finger down = +dy. Default "상하 반전 ON" = natural content follow.
            // (Previously the sign was inverted relative to the toggle label.)
            var delta = -Double(dy) * sens
            if invert { delta = -delta }

            // Higher = slower. Paired with lower default sensitivity.
            let pointsPerNotch = 11.0
            self.scrollRemainder += delta / pointsPerNotch

            while abs(self.scrollRemainder) >= 1.0 {
                let step = self.scrollRemainder >= 0 ? 1 : -1
                self.scrollRemainder -= Double(step)
                self.sendMouse(dx: 0, dy: 0, wheel: step)
            }
        }
        _ = dx
    }

    func resetScrollAccumulator() {
        queue.async { [weak self] in
            self?.scrollRemainder = 0
        }
    }

    func sendSystemHome() {
        pulseConsumer(bit: HIDDescriptors.bitHome, name: "home")
    }

    func sendSystemBack() {
        pulseConsumer(bit: HIDDescriptors.bitBack, name: "back")
    }

    func sendAppSwitch() {
        bleLog("sendAppSwitch usage=0x029F")
        queue.async { [weak self] in
            guard let self else { return }
            guard self.canSendInput || !self.consumerCentrals.isEmpty else {
                self.bleLog("sendAppSwitch skipped — no host")
                return
            }
            guard self.consumerArrayChar != nil else {
                self.bleLog("sendAppSwitch skipped — no RID3 char")
                return
            }
            let release = Data([0x00, 0x00])
            let usage = HIDDescriptors.usageShowWindows
            let press = Data([UInt8(usage & 0xFF), UInt8((usage >> 8) & 0xFF)])
            self.enqueueNotify(self.consumerArrayChar, release)
            self.enqueueNotify(self.consumerArrayChar, press)
            self.queue.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                self?.enqueueNotify(self?.consumerArrayChar, release)
            }
        }
    }

    func syncRemoteLanguage(localIsHangul: Bool) {
        if lastLocalIsHangul == nil {
            lastLocalIsHangul = localIsHangul
            languageBaselineSet = true
            remoteHangulIME = localIsHangul
            bleLog("local KB baseline hangul=\(localIsHangul)")
            return
        }
        guard localIsHangul != lastLocalIsHangul else { return }
        lastLocalIsHangul = localIsHangul
        bleLog("local KB 한/영 → hangul=\(localIsHangul)")
        pulseRemoteLang1(source: "systemKB")
    }

    func toggleRemoteLanguage() {
        bleLog("in-app 한/영")
        pulseRemoteLang1(source: "button")
    }

    private func pulseRemoteLang1(source: String) {
        let next = !remoteHangulIME
        queue.async { [weak self] in
            guard let self else { return }
            guard self.canSendInput else {
                self.bleLog("LANG1 skipped (\(source)) — no host")
                return
            }
            guard self.keyboardReportChar != nil else {
                self.bleLog("LANG1 skipped (\(source)) — no keyboard char")
                return
            }
            self.bleLog("LANG1 pulse (\(source)) → hangul=\(next)")
            self.enqueueNotify(
                self.keyboardReportChar,
                Data([0, 0, HIDDescriptors.keyLang1, 0, 0, 0, 0, 0])
            )
            self.queue.asyncAfter(deadline: .now() + 0.07) { [weak self] in
                guard let self else { return }
                self.enqueueNotify(self.keyboardReportChar, Data([0, 0, 0, 0, 0, 0, 0, 0]))
                DispatchQueue.main.async { self.remoteHangulIME = next }
            }
        }
    }

    func typeText(_ text: String) {
        bleLog("typeText len=\(text.count)")
        queue.async { [weak self] in
            guard let self else { return }
            guard self.canSendInput else {
                self.bleLog("typeText skipped — no host")
                return
            }
            guard self.keyboardReportChar != nil else {
                self.bleLog("typeText skipped — no keyboard char")
                return
            }
            self.keySerial += 1
            let serial = self.keySerial
            var delay: TimeInterval = 0
            for ch in text {
                if let hangulKeys = HangulTwoSet.keys(for: ch) {
                    for keyChar in hangulKeys {
                        guard let s = KeyboardHIDMap.stroke(for: keyChar) else { continue }
                        self.scheduleKey(serial: serial, delay: &delay, stroke: s)
                    }
                    continue
                }
                if ch == "\n" || ch == "\r" {
                    self.scheduleKey(
                        serial: serial,
                        delay: &delay,
                        stroke: KeyboardHIDMap.KeyStroke(modifiers: 0, keyCode: KeyboardHIDMap.keyEnter)
                    )
                    continue
                }
                guard let s = KeyboardHIDMap.stroke(for: ch) else { continue }
                self.scheduleKey(serial: serial, delay: &delay, stroke: s)
            }
        }
    }

    func typeBackspace() {
        pulseKeyboard(modifiers: 0, keyCode: KeyboardHIDMap.keyBackspace)
    }

    func typeReturn() {
        pulseKeyboard(modifiers: 0, keyCode: KeyboardHIDMap.keyEnter)
    }

    private func scheduleKey(serial: Int, delay: inout TimeInterval, stroke: KeyboardHIDMap.KeyStroke) {
        let mods = stroke.modifiers
        let code = stroke.keyCode
        let d = delay
        queue.asyncAfter(deadline: .now() + d) { [weak self] in
            guard let self, self.keySerial == serial else { return }
            self.enqueueNotify(self.keyboardReportChar, Data([mods, 0, code, 0, 0, 0, 0, 0]))
        }
        delay += 0.03
        let d2 = delay
        queue.asyncAfter(deadline: .now() + d2) { [weak self] in
            guard let self, self.keySerial == serial else { return }
            self.enqueueNotify(self.keyboardReportChar, Data([0, 0, 0, 0, 0, 0, 0, 0]))
        }
        delay += 0.035
    }

    private func pulseKeyboard(modifiers: UInt8, keyCode: UInt8, hold: TimeInterval = 0.05) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.canSendInput else {
                self.bleLog("pulseKeyboard skipped — no host")
                return
            }
            guard self.keyboardReportChar != nil else {
                self.bleLog("pulseKeyboard skipped — no keyboard char")
                return
            }
            self.enqueueNotify(self.keyboardReportChar, Data([modifiers, 0, keyCode, 0, 0, 0, 0, 0]))
            self.queue.asyncAfter(deadline: .now() + hold) { [weak self] in
                self?.enqueueNotify(self?.keyboardReportChar, Data([0, 0, 0, 0, 0, 0, 0, 0]))
            }
        }
    }

    private func pulseConsumer(bit: UInt8, name: String, hold: TimeInterval = 0.08) {
        bleLog("consumer \(name) bit=0x\(String(bit, radix: 16))")
        queue.async { [weak self] in
            guard let self else { return }
            guard self.canSendInput || !self.consumerCentrals.isEmpty else {
                self.bleLog("consumer \(name) skipped — no host")
                return
            }
            guard self.consumerReportChar != nil else {
                self.bleLog("consumer \(name) skipped — no RID2 char")
                return
            }
            // Release any stuck keyboard keys before consumer pulse.
            if self.keyboardReportChar != nil {
                self.enqueueNotify(self.keyboardReportChar, Data([0, 0, 0, 0, 0, 0, 0, 0]))
            }
            self.enqueueNotify(self.consumerReportChar, Data([bit]))
            self.queue.asyncAfter(deadline: .now() + hold) { [weak self] in
                self?.enqueueNotify(self?.consumerReportChar, Data([0]))
            }
        }
    }

    // MARK: - BLE setup

    private func startLocked() {
        if let m = manager {
            bleLog("manager exists state=\(m.state.rawValue) advertising=\(m.isAdvertising) gatt=\(gattReady) build=\(building) conn=\(connectionEnabled) paired=\(hasPairedHost)")
            if m.state == .poweredOn {
                if canSendInput {
                    scheduleAutoOpen()
                } else if gattReady {
                    ensureAdvertisingIfNeeded()
                    if !trackpadUnlocked {
                        ui(.waiting, waitingMessage)
                    }
                } else if !building {
                    build()
                }
            }
            return
        }
        if started { return }
        started = true
        let last = UserDefaults.standard.string(forKey: Self.lastHostKey) ?? "nil"
        let flag = UserDefaults.standard.bool(forKey: Self.hasPairedHostKey)
        bleLog(
            "create CBPeripheralManager auth=\(authString) " +
            "paired=\(hasPairedHost) flag=\(flag) lastHost=\(last) conn=\(connectionEnabled)"
        )

        if CBPeripheralManager.authorization == .denied
            || CBPeripheralManager.authorization == .restricted {
            ui(.needPermission, "설정 → btpad → Bluetooth 허용")
        }

        if hasPairedHost {
            launchReconnectUntil = Date().addingTimeInterval(180)
            ui(.waiting, reconnectingMessage)
        } else {
            ui(.waiting, waitingMessage)
        }

        // Restore ID: iOS can revive peripheral + advertising after app relaunch /
        // background so bonded hosts (Galaxy) can auto-reconnect like a real mouse.
        manager = CBPeripheralManager(
            delegate: self,
            queue: queue,
            options: [
                CBPeripheralManagerOptionShowPowerAlertKey: true,
                CBPeripheralManagerOptionRestoreIdentifierKey: Self.restoreID
            ]
        )
    }

    private func build() {
        guard connectionEnabled else {
            bleLog("build skipped — connection disabled")
            return
        }
        guard let manager, manager.state == .poweredOn else { return }
        guard !building else {
            bleLog("build skipped — already building")
            return
        }
        // Debounce rapid rebuilds (spam “다시 연결” was killing mid-pair).
        let now = Date()
        if gattReady, now.timeIntervalSince(lastRebuildAt) < 2.5 {
            bleLog("build debounced — keep advertising")
            ensureAdvertisingIfNeeded()
            return
        }
        lastRebuildAt = now
        rebuildGeneration += 1
        let gen = rebuildGeneration

        building = true
        gattReady = false
        bleLog("build() begin gen=\(gen)")
        clearSubscriptionState()
        isAdvertising = false
        mouseReportChar = nil
        bootMouseChar = nil
        consumerReportChar = nil
        consumerArrayChar = nil
        keyboardReportChar = nil
        keyboardLEDChar = nil
        pending.removeAll()
        notifyReady = true
        buttonMask = 0
        notifyQueue.removeAll()
        cancelAutoOpen()

        bleLog("GATT rebuild gen=\(gen) full HOGP mouse+consumer+keyboard")
        manager.stopAdvertising()
        advertisingRequested = false
        advertisingRequestedAt = .distantPast
        isAdvertising = false
        lastAdvLive = nil
        manager.removeAllServices()

        let manufacturer = CBMutableCharacteristic(
            type: cManufacturer, properties: [.read],
            value: Data("btpad".utf8), permissions: [.readable]
        )
        let model = CBMutableCharacteristic(
            type: cModel, properties: [.read],
            value: Data("Mouse".utf8), permissions: [.readable]
        )
        let pnp = CBMutableCharacteristic(
            type: cPnP, properties: [.read],
            value: Data(HIDDescriptors.pnpID), permissions: [.readable]
        )
        let dis = CBMutableService(type: disUUID, primary: true)
        dis.characteristics = [manufacturer, model, pnp]

        let batLevel = CBMutableCharacteristic(
            type: cBattery, properties: [.read, .notify],
            value: nil, permissions: [.readable]
        )
        let bat = CBMutableService(type: batUUID, primary: true)
        bat.characteristics = [batLevel]

        // Dynamic HID info / report map → READ logs when host digests profile.
        let hidInfo = CBMutableCharacteristic(
            type: cHIDInfo, properties: [.read],
            value: nil, permissions: hidMapPermissions
        )
        let reportMap = CBMutableCharacteristic(
            type: cReportMap, properties: [.read],
            value: nil, permissions: hidMapPermissions
        )
        let control = CBMutableCharacteristic(
            type: cControl, properties: [.writeWithoutResponse],
            value: nil, permissions: [.writeable]
        )
        let protocolMode = CBMutableCharacteristic(
            type: cProtocol, properties: [.read, .writeWithoutResponse],
            value: nil, permissions: [.readable, .writeable]
        )

        // RID1 mouse input
        let mouseReport = CBMutableCharacteristic(
            type: cReport, properties: hidInputProperties,
            value: nil, permissions: hidInputPermissions
        )
        mouseReport.descriptors = [
            CBMutableDescriptor(type: dReportRef, value: Data([0x01, 0x01]))
        ]
        mouseReportChar = mouseReport

        // RID2 home/back bits
        let consumerReport = CBMutableCharacteristic(
            type: cReport, properties: hidInputProperties,
            value: nil, permissions: hidInputPermissions
        )
        consumerReport.descriptors = [
            CBMutableDescriptor(type: dReportRef, value: Data([0x02, 0x01]))
        ]
        consumerReportChar = consumerReport

        // RID3 consumer array (app switch 0x029F)
        let consumerArray = CBMutableCharacteristic(
            type: cReport, properties: hidInputProperties,
            value: nil, permissions: hidInputPermissions
        )
        consumerArray.descriptors = [
            CBMutableDescriptor(type: dReportRef, value: Data([0x03, 0x01]))
        ]
        consumerArrayChar = consumerArray

        // RID4 keyboard input
        let keyboardReport = CBMutableCharacteristic(
            type: cReport, properties: hidInputProperties,
            value: nil, permissions: hidInputPermissions
        )
        keyboardReport.descriptors = [
            CBMutableDescriptor(type: dReportRef, value: Data([0x04, 0x01]))
        ]
        keyboardReportChar = keyboardReport

        // RID4 keyboard LED output (matches report map Output items)
        let keyboardLED = CBMutableCharacteristic(
            type: cReport, properties: [.read, .write, .writeWithoutResponse],
            value: nil, permissions: [.readable, .writeable]
        )
        keyboardLED.descriptors = [
            CBMutableDescriptor(type: dReportRef, value: Data([0x04, 0x02]))
        ]
        keyboardLEDChar = keyboardLED

        let bootMouse = CBMutableCharacteristic(
            type: cBootMouse, properties: hidInputProperties,
            value: nil, permissions: hidInputPermissions
        )
        bootMouseChar = bootMouse

        let hid = CBMutableService(type: hidUUID, primary: true)
        hid.characteristics = [
            hidInfo, reportMap, control, protocolMode,
            mouseReport, consumerReport, consumerArray,
            keyboardReport, keyboardLED, bootMouse
        ]

        pendingAdds = 3
        if !trackpadUnlocked {
            ui(
                .booting,
                """
                Bluetooth 준비 중…
                갤럭시에서 “\(Self.advName)” 연결
                """
            )
        }
        bleLog(
            "add full HOGP gen=\(gen) map=\(HIDDescriptors.mouseAndConsumerReportMap.count)B " +
            "name=\(Self.advName) encrypt=no mouse+consumer+kb"
        )
        manager.add(hid)
        manager.add(dis)
        manager.add(bat)
    }

    private func forceRebuild(reason: String) {
        bleLog("forceRebuild: \(reason)")
        building = false
        gattReady = false
        clearSubscriptionState()
        trackpadUnlocked = false
        userDismissedTrackpad = false
        launchReconnectUntil = Date().addingTimeInterval(hasPairedHost ? 180 : 120)
        build()
    }

    /// After GATT is up — keep ADV up; never stop/start on a timer (kills pairing).
    private func scheduleStableAdvertiseWatch(reason: String) {
        let window: TimeInterval = hasPairedHost ? 180 : 120
        launchReconnectUntil = Date().addingTimeInterval(window)
        bleLog("scheduleStableAdvertiseWatch (\(reason)) window=\(Int(window))s paired=\(hasPairedHost)")
        scheduleAdvKeepAlive()
    }

    private func clearSubscriptionState() {
        mouseCentrals.removeAll()
        bootCentrals.removeAll()
        consumerCentrals.removeAll()
        batteryCentrals.removeAll()
        hostAttached = false
        hostCount = 0
        mouseHostSince = nil
        setConnectedHostLabel("—")
    }

    private func shortHostID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).uppercased()
    }

    private func setConnectedHostLabel(_ text: String) {
        let apply = { self.connectedHostLabel = text }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// Compact ADV: local name + HID only. Extra UUIDs can push name into scan-response
    /// and break Galaxy system Bluetooth listing mid-pair.
    private var advertisementPayload: [String: Any] {
        [
            CBAdvertisementDataLocalNameKey: Self.advName,
            CBAdvertisementDataServiceUUIDsKey: [Self.advServiceUUID]
        ]
    }

    private func advertise() {
        guard connectionEnabled else { return }
        guard let manager, manager.state == .poweredOn else {
            bleLog("advertise skip — manager not poweredOn")
            return
        }
        guard gattReady || mouseReportChar != nil else {
            bleLog("advertise deferred — GATT not ready")
            return
        }
        if CBPeripheralManager.authorization == .denied
            || CBPeripheralManager.authorization == .restricted {
            ui(.needPermission, "설정 → btpad → Bluetooth 허용 후 다시 실행")
            return
        }
        building = false

        // Actually advertising — nothing to do.
        if manager.isAdvertising {
            advertisingRequested = true
            isAdvertising = true
            return
        }

        // startAdvertising in flight — wait for didStartAdvertising (max ~2s).
        if advertisingRequested,
           Date().timeIntervalSince(advertisingRequestedAt) < 2.0 {
            return
        }

        advertisingRequested = true
        advertisingRequestedAt = Date()
        bleLog(
            "startAdvertising name=\(Self.advName) + HID 1812 auth=\(authString) " +
            "paired=\(hasPairedHost)"
        )
        manager.startAdvertising(advertisementPayload)
        scheduleAdvKeepAlive()
    }

    /// When a central connects, iOS often stops advertising while `advertisingRequested`
    /// stays true — that used to block all re-advertise forever. Always trust
    /// `manager.isAdvertising` as ground truth when no host is subscribed.
    private func ensureAdvertisingIfNeeded() {
        guard connectionEnabled else { return }
        guard let m = manager, m.state == .poweredOn else { return }
        guard gattReady || mouseReportChar != nil else { return }

        if m.isAdvertising {
            advertisingRequested = true
            isAdvertising = true
            return
        }

        // Mid-pair quiet window: Galaxy may connect (ADV stops) then bond.
        // Do NOT restart ADV / bounce — that aborts the link.
        if Date() < pairingQuietUntil {
            bleLog("ensureADV skip — pairing quiet")
            return
        }

        // ADV is off. If start is still in flight, don't thrash.
        if advertisingRequested,
           Date().timeIntervalSince(advertisingRequestedAt) < 2.0 {
            return
        }

        // Stale flag after connect/disconnect or failed start — allow restart.
        if advertisingRequested {
            bleLog("ADV down (stale flag) — clear and restart")
            advertisingRequested = false
        }
        isAdvertising = false
        advertise()
    }

    /// Manual only (user tapped “다시 찾기”). Never run on a timer during pair.
    private func softBounceAdvertising(reason: String) {
        guard connectionEnabled else { return }
        guard let manager, manager.state == .poweredOn else { return }
        guard gattReady else {
            forceRebuild(reason: "softBounce no gatt")
            return
        }
        if softBounceInFlight {
            bleLog("softBounce skip — in flight (\(reason))")
            return
        }
        softBounceInFlight = true
        bleLog("softBounceAdvertising \(reason)")
        manager.stopAdvertising()
        advertisingRequested = false
        advertisingRequestedAt = .distantPast
        isAdvertising = false
        queue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            self.softBounceInFlight = false
            guard self.connectionEnabled, self.gattReady, !self.canSendInput else { return }
            self.advertise()
            self.scheduleStableAdvertiseWatch(reason: "after soft bounce")
        }
    }

    private func enterPairingQuiet(seconds: TimeInterval = 45, reason: String) {
        pairingQuietUntil = Date().addingTimeInterval(seconds)
        bleLog("pairing quiet \(Int(seconds))s (\(reason)) — no ADV bounce/restart")
    }

    private func armReconnectWatchIfNeeded(reason: String) {
        _ = reason
        ensureAdvertisingIfNeeded()
    }

    private func scheduleReconnectWatch(reason: String) {
        armReconnectWatchIfNeeded(reason: reason)
    }

    private func cancelReconnectLoop() {
        reconnectPokeGeneration += 1
        reconnectLoopWork?.cancel()
        reconnectLoopWork = nil
        reconnectWatchArmed = false
    }

    private func scheduleAdvKeepAlive() {
        advKeepAliveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.connectionEnabled else { return }
                guard !self.canSendInput else { return }

                let live = self.manager?.isAdvertising == true
                self.lastAdvLive = live
                // Only restart if ADV actually died and we are not mid-pair quiet.
                if !live, Date() >= self.pairingQuietUntil {
                    self.bleLog("keepAlive: ADV off — start once")
                    self.ensureAdvertisingIfNeeded()
                }

                if self.manager?.state == .poweredOn, !self.canSendInput {
                    self.scheduleAdvKeepAlive()
                }
            }
        }
        advKeepAliveWork = work
        let interval: TimeInterval = (Date() < launchReconnectUntil || hasPairedHost) ? 6.0 : 15.0
        queue.asyncAfter(deadline: .now() + interval, execute: work)
    }

    /// Short settle so first-time pairing UI can finish; reconnects still feel quick.
    private let stableOpenDelay: TimeInterval = 0.55

    private func scheduleAutoOpen(delay: TimeInterval? = nil) {
        // User explicitly left the trackpad — only manual open.
        if userDismissedTrackpad {
            bleLog("auto open skipped — user dismissed")
            return
        }
        // Never schedule open without a real mouse CCCD subscription.
        guard hasLiveMouseChannel else {
            bleLog("auto open skipped — no live mouse channel")
            return
        }
        cancelAutoOpen()
        let wait = delay ?? stableOpenDelay
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                // Re-check on BLE queue before flipping UI.
                guard !self.userDismissedTrackpad else {
                    self.bleLog("auto open skipped — user dismissed")
                    return
                }
                guard self.hasLiveMouseChannel else {
                    self.bleLog("stable open cancelled — mouse channel gone")
                    self.trackpadUnlocked = false
                    return
                }
                if let since = self.mouseHostSince {
                    let lived = Date().timeIntervalSince(since)
                    let need = self.stableOpenDelay
                    if lived < need - 0.05, delay == nil {
                        self.scheduleAutoOpen(delay: need - lived)
                        return
                    }
                }
                DispatchQueue.main.async {
                    guard self.hasLiveMouseChannel, !self.userDismissedTrackpad else {
                        self.bleLog("auto open aborted on main — not live")
                        self.trackpadUnlocked = false
                        return
                    }
                    if self.trackpadUnlocked {
                        self.bleLog("auto open skip — already open")
                        self.ui(.ready, self.readyMessage)
                        return
                    }
                    self.bleLog("auto open trackpad (verified mouse live)")
                    self.openTrackpad()
                }
            }
        }
        autoOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    private func cancelAutoOpen() {
        autoOpenWork?.cancel()
        autoOpenWork = nil
    }

    private func sendMouse(dx: Int, dy: Int, wheel: Int) {
        var x = dx, y = dy, w = wheel
        var first = true
        while first || x != 0 || y != 0 || w != 0 {
            first = false
            let cx = clip(x), cy = clip(y), cw = clip(w)
            x -= cx; y -= cy; w -= cw
            enqueue(Data([
                buttonMask,
                UInt8(bitPattern: Int8(cx)),
                UInt8(bitPattern: Int8(cy)),
                UInt8(bitPattern: Int8(cw))
            ]))
            if let boot = bootMouseChar, let manager {
                _ = manager.updateValue(
                    Data([
                        buttonMask,
                        UInt8(bitPattern: Int8(cx)),
                        UInt8(bitPattern: Int8(cy))
                    ]),
                    for: boot,
                    onSubscribedCentrals: nil
                )
            }
        }
    }

    private func clip(_ v: Int) -> Int { min(127, max(-127, v)) }

    /// Mouse reports (legacy path used by sendMouse).
    private func enqueue(_ data: Data) {
        enqueueNotify(mouseReportChar, data)
    }

    /// Queue a notify for any characteristic; retries when CoreBluetooth is ready.
    private func enqueueNotify(_ characteristic: CBMutableCharacteristic?, _ data: Data) {
        guard let characteristic else {
            bleLog("enqueueNotify missing characteristic")
            return
        }
        let rid = reportRefID(of: characteristic).map(String.init) ?? "?"
        // Host must have CCCD enabled; otherwise updateValue fails forever.
        if characteristic !== mouseReportChar,
           characteristic !== bootMouseChar,
           mouseCentrals.isEmpty == false || bootCentrals.isEmpty == false {
            // Still try — Android often enables all input CCCDs after map parse.
        }
        notifyQueue.append((characteristic, data))
        bleLog("enqueue rid=\(rid) len=\(data.count) q=\(notifyQueue.count)")
        flushNotifyQueue()
    }

    private func flushNotifyQueue() {
        guard let manager else { return }
        while notifyReady, let next = notifyQueue.first {
            let ok = manager.updateValue(next.1, for: next.0, onSubscribedCentrals: nil)
            let rid = reportRefID(of: next.0).map { String($0) } ?? "?"
            if ok {
                notifyQueue.removeFirst()
                bleLog("notify OK rid=\(rid) len=\(next.1.count) hex=\(next.1.map { String(format: "%02x", $0) }.joined())")
            } else {
                notifyReady = false
                bleLog("notify BUSY rid=\(rid) queued=\(notifyQueue.count)")
                break
            }
        }
    }

    private var connectionOffMessage: String {
        """
        Bluetooth 연결이 꺼져 있습니다.

        다시 켜면 광고를 재개하고
        이전 기기 재연결을 기다립니다.
        (갤럭시가 안 붙으면 “\(Self.advName)”를
        Bluetooth 목록에서 한 번 탭하세요)
        """
    }

    private var reconnectingMessage: String {
        let last = UserDefaults.standard.string(forKey: Self.lastHostKey)
        let lastLine = last.map { "이전 기기(Host \($0)) 자동 연결 중…" } ?? "이전 기기 자동 연결 중…"
        return """
        \(lastLine)

        광고를 켰습니다 (마우스 전원 ON).
        갤럭시가 다시 붙으면 트랙패드가 열립니다.

        의도적으로 끊은 뒤에는 갤럭시가
        자동으로 안 붙는 경우가 많습니다.
        10~20초 기다려도 안 되면 갤럭시
        Bluetooth에서 “\(Self.advName)”를 탭하세요.
        """
    }

    private var waitingMessage: String {
        guard connectionEnabled else { return connectionOffMessage }
        if hasPairedHost {
            return reconnectingMessage
        }
        return """
        “\(Self.advName)” 광고 중

        갤럭시 Bluetooth에서 “\(Self.advName)”를
        연결하세요. 한 번 연결하면 이후에는
        앱만 켜도 자동 재연결을 시도합니다.
        """
    }

    private var rePairMessage: String {
        """
        광고를 다시 켰습니다

        갤럭시에서 “\(Self.advName)” 삭제 후
        사용 가능한 기기에서 다시 탭하세요.
        """
    }

    private var connectedMessage: String {
        """
        호스트와 BLE 연결됨
        (설정 화면의 “페어링 완료”보다
        먼저 잡힐 수 있음)

        연결이 안정되면 트랙패드가
        자동으로 열립니다…
        """
    }

    private var dismissedWhileConnectedMessage: String {
        let host = (connectedHostLabel == "—" || connectedHostLabel.isEmpty)
            ? "호스트"
            : connectedHostLabel
        return """
        \(host) 연결 유지 중

        트랙패드를 쓰려면
        아래 “트랙패드 열기”를 누르세요.
        """
    }

    private var readyMessage: String {
        if connectedHostLabel == "—" || connectedHostLabel.isEmpty {
            return "연결됨 · 호스트 \(max(hostCount, 1))"
        }
        return "연결됨 · \(connectedHostLabel)"
    }

    private func refreshHostCount() {
        var ids = mouseCentrals
        ids.formUnion(bootCentrals)
        hostCount = ids.count
        hostAttached = canSendInput
        if ids.isEmpty {
            setConnectedHostLabel("—")
        } else {
            let parts = ids
                .sorted { $0.uuidString < $1.uuidString }
                .map { shortHostID($0) }
            if parts.count == 1 {
                setConnectedHostLabel("Host \(parts[0])")
                rememberPairedHost(shortID: parts[0])
            } else {
                setConnectedHostLabel(parts.map { "Host \($0)" }.joined(separator: " · "))
                rememberPairedHost(shortID: parts.first)
            }
        }
    }

    private func markMouseHost(central: UUID) {
        // Only call when RID1 mouse or Boot Mouse actually subscribed.
        guard mouseCentrals.contains(central) || bootCentrals.contains(central) else {
            bleLog("markMouseHost ignored — central not on mouse/boot channel")
            return
        }
        bleLog("markMouseHost central=\(central.uuidString) state=\(state) trackpadUnlocked=\(trackpadUnlocked) userDismissed=\(userDismissedTrackpad)")
        if mouseHostSince == nil {
            mouseHostSince = Date()
        }
        rememberPairedHost(shortID: shortHostID(central))
        cancelReconnectLoop()
        refreshHostCount()
        bleLog("mouse host \(central.uuidString) total=\(hostCount) mouseC=\(mouseCentrals.count) bootC=\(bootCentrals.count)")
        if trackpadUnlocked {
            if hasLiveMouseChannel {
                ui(.ready, readyMessage)
            } else {
                trackpadUnlocked = false
                ui(.waiting, waitingMessage)
            }
            return
        }
        if userDismissedTrackpad {
            ui(.connecting, dismissedWhileConnectedMessage)
            return
        }
        ui(.connecting, connectedMessage)
        scheduleAutoOpen()
    }

    private func reevaluateAfterUnsubscribe() {
        refreshHostCount()
        if canSendInput {
            bleLog("still have hosts=\(hostCount) — keep session")
            if trackpadUnlocked {
                ui(.ready, readyMessage)
            } else if userDismissedTrackpad {
                ui(.connecting, dismissedWhileConnectedMessage)
            } else {
                ui(.connecting, connectedMessage)
                scheduleAutoOpen()
            }
            return
        }
        // Host dropped — re-advertise immediately so Galaxy can auto-reattach.
        beginAutoReconnectWindow(reason: "host dropped")
        bleLog("all mouse channels closed → waiting auto-reconnect")
        trackpadUnlocked = false
        userDismissedTrackpad = false // allow auto-open on next connection
        buttonMask = 0
        cancelAutoOpen()
        ui(.waiting, hasPairedHost ? reconnectingMessage : waitingMessage)
        ensureAdvertisingIfNeeded()
        scheduleReconnectWatch(reason: "host dropped")
    }

    private func reportRefID(of characteristic: CBCharacteristic) -> UInt8? {
        guard let descs = characteristic.descriptors else { return nil }
        for d in descs {
            guard d.uuid == dReportRef, let data = d.value as? Data, data.count >= 1 else { continue }
            return data[0]
        }
        return nil
    }

    private func isMouseReportCharacteristic(_ c: CBCharacteristic) -> Bool {
        if c === mouseReportChar { return true }
        return reportRefID(of: c) == 0x01
    }

    private func ui(_ s: PadState, _ text: String) {
        let adv = manager?.isAdvertising ?? false
        let attached = canSendInput
        var ids = mouseCentrals
        ids.formUnion(bootCentrals)
        let count = ids.count
        let apply = {
            // Skip no-op updates — prevents waiting-screen flicker from ADV callbacks.
            if self.state == s,
               self.statusText == text,
               self.isAdvertising == adv,
               self.hostAttached == attached,
               self.hostCount == count {
                return
            }
            self.state = s
            self.statusText = text
            self.displayName = Self.advName
            self.isAdvertising = adv
            self.hostAttached = attached
            self.hostCount = count
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private func bleLog(_ msg: String) {
        log.info("\(msg, privacy: .public)")
        print("[btpad BLE] \(msg)")
    }

    private var authString: String {
        switch CBPeripheralManager.authorization {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .allowedAlways: return "allowedAlways"
        @unknown default: return "?"
        }
    }
}

// MARK: - Peripheral Delegate

extension BLEHIDMouse: CBPeripheralManagerDelegate {
    /// System relaunched us for BLE. Prefer keeping restored GATT; only ensure ADV.
    /// (Aggressive forceRebuild here broke subsequent pairing.)
    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        willRestoreState dict: [String: Any]
    ) {
        bleLog("willRestoreState keys=\(Array(dict.keys)) paired=\(hasPairedHost)")
        manager = peripheral
        peripheral.delegate = self
        started = true

        if let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService],
           !services.isEmpty {
            recoverRestoredServices(services)
            bleLog("restored services=\(services.count) gattReady=\(gattReady)")
        }

        if dict[CBPeripheralManagerRestoredStateAdvertisementDataKey] != nil {
            isAdvertising = peripheral.isAdvertising
            advertisingRequested = peripheral.isAdvertising
            bleLog("restored adv isAdvertising=\(peripheral.isAdvertising)")
        }

        if peripheral.state == .poweredOn, connectionEnabled {
            building = false
            userDismissedTrackpad = false
            clearSubscriptionState()

            if gattReady {
                // Stable path only — do not soft-bounce on restore (breaks pairing).
                ensureAdvertisingIfNeeded()
                if hasPairedHost, !canSendInput {
                    beginAutoReconnectWindow(reason: "state restore")
                    if !trackpadUnlocked { ui(.waiting, reconnectingMessage) }
                } else if !canSendInput, !trackpadUnlocked {
                    ui(.waiting, waitingMessage)
                }
                scheduleStableAdvertiseWatch(reason: "state restore")
            } else {
                bleLog("restore incomplete — rebuild GATT")
                build()
            }
        }
    }

    /// Re-bind characteristic refs after system restores the peripheral manager.
    private func recoverRestoredServices(_ services: [CBMutableService]) {
        mouseReportChar = nil
        bootMouseChar = nil
        consumerReportChar = nil
        consumerArrayChar = nil
        keyboardReportChar = nil
        keyboardLEDChar = nil

        for service in services {
            guard service.uuid == hidUUID else { continue }
            var reportChars: [CBMutableCharacteristic] = []
            for char in service.characteristics ?? [] {
                guard let mc = char as? CBMutableCharacteristic else { continue }
                if mc.uuid == cBootMouse {
                    bootMouseChar = mc
                    continue
                }
                if mc.uuid == cReport {
                    reportChars.append(mc)
                }
            }
            for mc in reportChars {
                let isOutput = mc.properties.contains(.write)
                    || mc.properties.contains(.writeWithoutResponse)
                switch reportRefID(of: mc) {
                case 0x01: mouseReportChar = mc
                case 0x02: consumerReportChar = mc
                case 0x03: consumerArrayChar = mc
                case 0x04:
                    if isOutput { keyboardLEDChar = mc }
                    else { keyboardReportChar = mc }
                default: break
                }
            }
            // Order fallback if descriptors lost after restore.
            if mouseReportChar == nil, reportChars.count >= 1 { mouseReportChar = reportChars[0] }
            if consumerReportChar == nil, reportChars.count >= 2 { consumerReportChar = reportChars[1] }
            if consumerArrayChar == nil, reportChars.count >= 3 { consumerArrayChar = reportChars[2] }
            if keyboardReportChar == nil, reportChars.count >= 4 { keyboardReportChar = reportChars[3] }
        }
        gattReady = mouseReportChar != nil
        bleLog(
            "recoverRestored mouse=\(mouseReportChar != nil) cons=\(consumerReportChar != nil) " +
            "kb=\(keyboardReportChar != nil)"
        )
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        bleLog("didUpdateState raw=\(peripheral.state.rawValue) gatt=\(gattReady) adv=\(peripheral.isAdvertising)")
        switch peripheral.state {
        case .poweredOn:
            if connectionEnabled {
                if gattReady {
                    if hasPairedHost, !canSendInput {
                        beginAutoReconnectWindow(reason: "poweredOn")
                    }
                    ensureAdvertisingIfNeeded()
                    if !canSendInput, !trackpadUnlocked {
                        ui(.waiting, hasPairedHost ? reconnectingMessage : waitingMessage)
                    }
                } else {
                    build()
                }
            } else {
                ui(.waiting, connectionOffMessage)
            }
        case .poweredOff:
            building = false
            gattReady = false
            isAdvertising = false
            clearSubscriptionState()
            trackpadUnlocked = false
            cancelAutoOpen()
            cancelReconnectLoop()
            ui(.bluetoothOff, "iPhone 설정에서 Bluetooth를 켜세요.")
        case .unauthorized:
            building = false
            gattReady = false
            isAdvertising = false
            ui(.needPermission, "설정 → btpad → Bluetooth 허용")
        case .unsupported:
            ui(.failed("Bluetooth LE 미지원"), "")
        case .resetting:
            building = false
            gattReady = false
            isAdvertising = false
            ui(.booting, "Bluetooth 재설정 중…")
        default:
            ui(.booting, "Bluetooth 준비 중…")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        guard peripheral === manager else { return }
        if let error {
            bleLog("didAdd FAIL \(service.uuid) \(error.localizedDescription)")
            if service.uuid == hidUUID {
                building = false
                gattReady = false
                ui(.failed(error.localizedDescription), error.localizedDescription)
                return
            }
        } else {
            bleLog("didAdd OK \(service.uuid.uuidString)")
        }
        pendingAdds = max(0, pendingAdds - 1)
        if pendingAdds == 0 {
            building = false
            gattReady = mouseReportChar != nil
            bleLog("all services added → advertise gattReady=\(gattReady) mouse=\(mouseReportChar != nil)")
            if gattReady {
                advertise()
                if !canSendInput {
                    scheduleStableAdvertiseWatch(reason: "gatt ready")
                    if !trackpadUnlocked {
                        ui(.waiting, waitingMessage)
                    }
                }
            } else {
                bleLog("GATT incomplete — retry build")
                queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.building = false
                    self?.build()
                }
            }
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: (any Error)?) {
        guard peripheral === manager else { return }
        if let error {
            let msg = error.localizedDescription
            bleLog("advertise FAIL \(msg)")
            // "already started" means a parallel start won — treat as success.
            if msg.localizedCaseInsensitiveContains("already") {
                advertisingRequested = true
                isAdvertising = true
                if !trackpadUnlocked { ui(.waiting, waitingMessage) }
                return
            }
            advertisingRequested = false
            isAdvertising = false
            return
        }
        advertisingRequested = true
        isAdvertising = peripheral.isAdvertising
        bleLog("advertise OK isAdvertising=\(peripheral.isAdvertising) auth=\(authString) paired=\(hasPairedHost)")
        if canSendInput {
            scheduleAutoOpen()
        } else if !trackpadUnlocked {
            // Host auto-reattach window — keep UI in waiting + stable ADV.
            ui(.waiting, waitingMessage)
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        guard peripheral === manager else { return }
        let u = characteristic.uuid
        let cid = central.identifier
        let rid = reportRefID(of: characteristic)
        bleLog(
            "SUBSCRIBE uuid=\(u.uuidString) rid=\(rid.map(String.init) ?? "-") " +
            "central=\(cid.uuidString) mtu=\(central.maximumUpdateValueLength) " +
            "adv=\(manager?.isAdvertising ?? false)"
        )
        enterPairingQuiet(seconds: 30, reason: "SUBSCRIBE")

        if u == cBattery {
            batteryCentrals.insert(cid)
            bleLog("SUBSCRIBE battery only")
            return
        }

        if u == cReport {
            switch rid {
            case 0x02, 0x03:
                // Consumer only — never open trackpad from this alone.
                consumerCentrals.insert(cid)
                bleLog("SUBSCRIBE consumer rid=\(rid.map(String.init) ?? "?") (no trackpad)")
            case 0x04:
                // Keyboard only — never open trackpad from this alone.
                bleLog("SUBSCRIBE keyboard (no trackpad)")
            case 0x01:
                mouseCentrals.insert(cid)
                markMouseHost(central: cid)
                sendMouse(dx: 0, dy: 0, wheel: 0)
            case .none:
                if characteristic === mouseReportChar || isMouseReportCharacteristic(characteristic) {
                    mouseCentrals.insert(cid)
                    markMouseHost(central: cid)
                    sendMouse(dx: 0, dy: 0, wheel: 0)
                } else if isConsumerReportCharacteristic(characteristic) {
                    consumerCentrals.insert(cid)
                    bleLog("SUBSCRIBE consumer no-rid (no trackpad)")
                } else if characteristic === keyboardReportChar {
                    bleLog("SUBSCRIBE keyboard no-rid (no trackpad)")
                } else {
                    bleLog("SUBSCRIBE unknown Report — ignore for trackpad")
                }
            default:
                bleLog("SUBSCRIBE Report rid=\(rid.map(String.init) ?? "?") ignored for trackpad")
            }
            return
        }

        if u == cBootMouse {
            bootCentrals.insert(cid)
            markMouseHost(central: cid)
            return
        }
        bleLog("SUBSCRIBE unhandled uuid=\(u.uuidString) (no trackpad)")
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        guard peripheral === manager else { return }
        let u = characteristic.uuid
        let cid = central.identifier
        bleLog("UNSUBSCRIBE \(u.uuidString)")

        if u == cBattery {
            batteryCentrals.remove(cid)
            return
        }
        if u == cBootMouse {
            bootCentrals.remove(cid)
            reevaluateAfterUnsubscribe()
            return
        }
        if u == cReport {
            let rid = reportRefID(of: characteristic)
            if rid == 0x02 || rid == 0x03 || isConsumerReportCharacteristic(characteristic) {
                consumerCentrals.remove(cid)
                bleLog("UNSUBSCRIBE consumer — trackpad unchanged")
                return
            }
            if rid == 0x04 || characteristic === keyboardReportChar {
                bleLog("UNSUBSCRIBE keyboard — trackpad unchanged")
                return
            }
            // Mouse RID1 (or unknown report treated as mouse)
            mouseCentrals.remove(cid)
            reevaluateAfterUnsubscribe()
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        notifyReady = true
        flushNotifyQueue()
    }

    private func isConsumerReportCharacteristic(_ c: CBCharacteristic) -> Bool {
        if c === consumerReportChar || c === consumerArrayChar { return true }
        let id = reportRefID(of: c)
        return id == 0x02 || id == 0x03
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard peripheral === manager else { return }
        let u = request.characteristic.uuid
        let props = request.characteristic.properties.rawValue
        bleLog(
            "READ uuid=\(u.uuidString) off=\(request.offset) props=\(props) " +
            "central=\(request.central.identifier.uuidString.prefix(8)) " +
            "mtu=\(request.central.maximumUpdateValueLength)"
        )
        enterPairingQuiet(seconds: 20, reason: "READ")

        func ok(_ data: Data, tag: String) {
            guard request.offset <= data.count else {
                bleLog("READ \(tag) invalid offset \(request.offset)/\(data.count)")
                peripheral.respond(to: request, withResult: .invalidOffset)
                return
            }
            request.value = data.subdata(in: Int(request.offset)..<data.count)
            bleLog("READ \(tag) → \(request.value?.count ?? 0)B ok")
            peripheral.respond(to: request, withResult: .success)
        }

        if u == cReportMap {
            ok(Data(HIDDescriptors.mouseAndConsumerReportMap), tag: "ReportMap")
            return
        }
        if u == cHIDInfo {
            ok(Data(HIDDescriptors.hidInformation), tag: "HIDInfo")
            return
        }
        if u == cBattery {
            ok(Data([100]), tag: "Battery")
            return
        }
        if u == cProtocol {
            ok(Data([0x01]), tag: "ProtocolMode")
            return
        }
        if u == cBootMouse {
            ok(Data([buttonMask, 0, 0]), tag: "BootMouse")
            return
        }
        if request.characteristic === keyboardLEDChar
            || (reportRefID(of: request.characteristic) == 0x04
                && (request.characteristic.properties.contains(.write)
                    || request.characteristic.properties.contains(.writeWithoutResponse))) {
            ok(Data([0x00]), tag: "KeyboardLED")
            return
        }
        if request.characteristic === keyboardReportChar || reportRefID(of: request.characteristic) == 0x04 {
            ok(Data([0, 0, 0, 0, 0, 0, 0, 0]), tag: "Keyboard")
            return
        }
        if request.characteristic === consumerArrayChar || reportRefID(of: request.characteristic) == 0x03 {
            ok(Data([0x00, 0x00]), tag: "ConsumerArray")
            return
        }
        if request.characteristic === consumerReportChar || reportRefID(of: request.characteristic) == 0x02 {
            ok(Data([0x00]), tag: "ConsumerBits")
            return
        }
        if u == cReport || isMouseReportCharacteristic(request.characteristic) {
            ok(Data([buttonMask, 0, 0, 0]), tag: "MouseReport")
            return
        }
        if let value = request.characteristic.value {
            ok(value, tag: "cached")
            return
        }
        bleLog("READ unhandled → requestNotSupported uuid=\(u.uuidString)")
        peripheral.respond(to: request, withResult: .requestNotSupported)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard peripheral === manager else { return }
        enterPairingQuiet(seconds: 20, reason: "WRITE")
        for r in requests {
            let rid = reportRefID(of: r.characteristic).map(String.init) ?? "?"
            let hex = (r.value ?? Data()).map { String(format: "%02x", $0) }.joined()
            bleLog(
                "WRITE uuid=\(r.characteristic.uuid.uuidString) rid=\(rid) " +
                "len=\(r.value?.count ?? 0) hex=\(hex) " +
                "central=\(r.central.identifier.uuidString.prefix(8))"
            )
        }
        if let last = requests.last {
            peripheral.respond(to: last, withResult: .success)
            bleLog("WRITE respond success count=\(requests.count)")
        }
    }
}
#endif
