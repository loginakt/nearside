import GameController
import SwiftUI
import UIKit

/// The picture, plus the touch and keyboard input that goes with it.
struct StreamSurface: UIViewRepresentable {
    let session: StreamSession

    func makeUIView(context: Context) -> StreamInputView { StreamInputView(session: session) }

    func updateUIView(_ view: StreamInputView, context: Context) {
        view.wantsKeyboard = session.isKeyboardShown
    }
}

final class StreamInputView: UIView, UIKeyInput {
    private let session: StreamSession
    private var trackpad = Trackpad()
    private var heldKeys: Set<Int> = []

    init(session: StreamSession) {
        self.session = session
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        layer.addSublayer(session.video.layer)
        // Without this, iOS also uses controller buttons to move around the interface.
        let games = GCEventInteraction()
        games.handledEventTypes = .gamepad
        addInteraction(games)
        accessibilityIdentifier = "stream"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        session.video.layer.frame = bounds
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Needed for a hardware keyboard even while the on-screen one is hidden.
        if window != nil { becomeFirstResponder() }
    }

    // MARK: Touch as a trackpad

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { track(event) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { track(event) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { track(event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        perform(trackpad.cancel())
    }

    private func track(_ event: UIEvent?) {
        let touches = (event?.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
        let points = touches.map { $0.location(in: self) }
        perform(trackpad.update(points: points, time: event?.timestamp ?? CACurrentMediaTime()))
    }

    private func perform(_ actions: [Trackpad.Action]) {
        for action in actions {
            switch action {
            case .move(let x, let y): LiSendMouseMoveEvent(x, y)
            case .scroll(let amount): LiSendHighResScrollEvent(amount)
            case .button(let button, let isDown):
                LiSendMouseButtonEvent(CChar(isDown ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), button == .left ? BUTTON_LEFT : BUTTON_RIGHT)
            }
        }
    }

    // MARK: Keyboards

    var wantsKeyboard = false {
        didSet {
            guard wantsKeyboard != oldValue else { return }
            reloadInputViews()
            if !isFirstResponder { becomeFirstResponder() }
        }
    }

    override var canBecomeFirstResponder: Bool { true }
    /// An empty view in place of the on-screen keyboard hides it but keeps receiving hardware keys.
    override var inputView: UIView? { wantsKeyboard ? nil : UIView() }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard heldKeys.isEmpty else { return }  // Already sent as a key press.
        if text == "\n" { return tap(KeyMap.enter) }
        text.withCString { _ = LiSendUtf8TextEvent($0, UInt32(strlen($0))) }
    }

    func deleteBackward() {
        guard heldKeys.isEmpty else { return }
        tap(KeyMap.backspace)
    }

    private func tap(_ code: Int16) {
        let code = Int16(bitPattern: 0x8000 | UInt16(bitPattern: code))
        LiSendKeyboardEvent(code, CChar(KEY_ACTION_DOWN), 0)
        LiSendKeyboardEvent(code, CChar(KEY_ACTION_UP), 0)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !press(presses, isDown: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !press(presses, isDown: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !press(presses, isDown: false) { super.pressesCancelled(presses, with: event) }
    }

    private func press(_ presses: Set<UIPress>, isDown: Bool) -> Bool {
        var handled = false
        for key in presses.compactMap(\.key) {
            guard let mapped = KeyMap.windowsKey(usb: key.keyCode.rawValue) else { continue }
            handled = true
            if isDown { heldKeys.insert(key.keyCode.rawValue) } else { heldKeys.remove(key.keyCode.rawValue) }
            var modifiers = mapped.isExtended ? MODIFIER_EXTENDED : 0
            if key.modifierFlags.contains(.shift) { modifiers |= MODIFIER_SHIFT }
            if key.modifierFlags.contains(.control) { modifiers |= MODIFIER_CTRL }
            if key.modifierFlags.contains(.alternate) { modifiers |= MODIFIER_ALT }
            if key.modifierFlags.contains(.command) { modifiers |= MODIFIER_META }
            // The top bit marks the code as a Windows key code.
            let code = Int16(bitPattern: 0x8000 | UInt16(bitPattern: mapped.code))
            LiSendKeyboardEvent(code, CChar(isDown ? KEY_ACTION_DOWN : KEY_ACTION_UP), CChar(modifiers))
        }
        return handled
    }
}
