//
//  KeyCaptureField.swift
//  btpad
//
//  System keyboard host.
//  - Delete: sentinel char so backspace always fires
//  - 한/영: detect iOS input mode change → pulse remote LㄴANG1 (independent of in-app button)
//

#if os(iOS)
import SwiftUI
import UIKit

struct KeyCaptureField: UIViewRepresentable {
    @Binding var isActive: Bool
    var onLanguageChanged: (_ localIsHangul: Bool) -> Void
    var onInsert: (String) -> Void
    var onDelete: () -> Void
    var onReturn: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onLanguageChanged: onLanguageChanged,
            onInsert: onInsert,
            onDelete: onDelete,
            onReturn: onReturn
        )
    }

    func makeUIView(context: Context) -> CaptureTextField {
        let field = CaptureTextField()
        field.delegate = context.coordinator
        context.coordinator.field = field
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.smartInsertDeleteType = .no
        field.textContentType = .none
        field.keyboardType = .default
        field.returnKeyType = .default
        field.tintColor = .clear
        field.textColor = .clear
        field.backgroundColor = .clear
        field.borderStyle = .none
        field.text = CaptureTextField.sentinel
        field.onDelete = { context.coordinator.emitDelete() }
        context.coordinator.attachLanguageObserver()
        return field
    }

    func updateUIView(_ uiView: CaptureTextField, context: Context) {
        context.coordinator.onLanguageChanged = onLanguageChanged
        context.coordinator.onInsert = onInsert
        context.coordinator.onDelete = onDelete
        context.coordinator.onReturn = onReturn
        context.coordinator.field = uiView
        uiView.onDelete = { context.coordinator.emitDelete() }

        DispatchQueue.main.async {
            if isActive {
                if !uiView.isFirstResponder {
                    _ = uiView.becomeFirstResponder()
                    context.coordinator.captureBaselineLanguage()
                }
            } else if uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
            if uiView.text == nil || uiView.text?.isEmpty == true {
                uiView.text = CaptureTextField.sentinel
            }
        }
    }

    static func dismantleUIView(_ uiView: CaptureTextField, coordinator: Coordinator) {
        coordinator.detachLanguageObserver()
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var onLanguageChanged: (Bool) -> Void
        var onInsert: (String) -> Void
        var onDelete: () -> Void
        var onReturn: () -> Void
        weak var field: UITextField?
        private var lastLang: String?
        private var baselineCaptured = false
        private var observer: NSObjectProtocol?

        init(onLanguageChanged: @escaping (Bool) -> Void,
             onInsert: @escaping (String) -> Void,
             onDelete: @escaping ( () -> Void),
             onReturn: @escaping () -> Void) {
            self.onLanguageChanged = onLanguageChanged
            self.onInsert = onInsert
            self.onDelete = onDelete
            self.onReturn = onReturn
        }

        func emitDelete() {
            print("[btpad KB] delete")
            onDelete()
            field?.text = CaptureTextField.sentinel
        }

        func attachLanguageObserver() {
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: UITextInputMode.currentInputModeDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleInputModeChange()
            }
        }

        func detachLanguageObserver() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }

        func captureBaselineLanguage() {
            // Prefer active input mode; field mode can lag right after becomeFirstResponder.
            let lang = Self.currentPrimaryLanguage(for: field)
            lastLang = lang
            baselineCaptured = true
            let hangul = lang?.hasPrefix("ko") == true
            print("[btpad KB] baseline lang=\(lang ?? "nil") hangul=\(hangul)")
            // Baseline only — records local lang; must NOT pulse remote yet
            onLanguageChanged(hangul)
        }

        private func handleInputModeChange() {
            // Delay so textInputMode / currentInputMode settle after globe / 한영 key
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                let lang = Self.currentPrimaryLanguage(for: self.field)
                let hangul = lang?.hasPrefix("ko") == true
                print("[btpad KB] inputModeChanged lang=\(lang ?? "nil") hangul=\(hangul) last=\(self.lastLang ?? "nil")")
                if !self.baselineCaptured {
                    self.captureBaselineLanguage()
                    return
                }
                // Fire on any language identity change (ko ↔ en, or en-US ↔ en-GB, etc.)
                if lang != self.lastLang {
                    self.lastLang = lang
                    self.onLanguageChanged(hangul)
                }
            }
        }

        private static func currentPrimaryLanguage(for field: UITextField?) -> String? {
            if let mode = field?.textInputMode, let lang = mode.primaryLanguage {
                return lang
            }
            return UITextInputMode.activeInputModes
                .compactMap(\.primaryLanguage)
                .first
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !baselineCaptured {
                captureBaselineLanguage()
            }
            if textField.text == nil || textField.text?.isEmpty == true {
                textField.text = CaptureTextField.sentinel
            }
        }

        func textField(_ textField: UITextField,
                       shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            // Delete
            if string.isEmpty {
                emitDelete()
                return false
            }
            // Replacing sentinel with empty via selection
            if string == CaptureTextField.sentinel {
                return false
            }
            if string == "\n" {
                print("[btpad KB] return")
                onReturn()
                textField.text = CaptureTextField.sentinel
                return false
            }
            // If user deleted sentinel + typed, range may cover sentinel
            print("[btpad KB] insert \(string.debugDescription)")
            onInsert(string)
            textField.text = CaptureTextField.sentinel
            return false
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            onReturn()
            return false
        }
    }
}

final class CaptureTextField: UITextField {
    static let sentinel = "\u{200B}" // zero-width space

    var onDelete: (() -> Void)?

    override var canBecomeFirstResponder: Bool { true }
    override func caretRect(for position: UITextPosition) -> CGRect { .zero }
    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    override func deleteBackward() {
        onDelete?()
        text = Self.sentinel
    }
}
#endif
