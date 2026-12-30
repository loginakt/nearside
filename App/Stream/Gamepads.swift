import CoreHaptics
import GameController

/// Sends controllers to the PC, and the PC's rumble, lights and motion requests back to them.
///
/// Button presses are handled on their own queue, so a busy interface can't delay them.
final class Gamepads: @unchecked Sendable {
    /// Menu, View and both shoulder buttons together open the app's own menu.
    var onMenuShortcut: (@Sendable () -> Void)?
    /// What a controller asks for while that menu is open. The game sees none of it.
    var onMenuMove: (@Sendable (MenuNavigator.Move) -> Void)?

    private let queue = DispatchQueue(label: "nearside.gamepads", qos: .userInteractive)
    private var pads: [UInt8: Pad] = [:]
    private var observers: [NSObjectProtocol] = []
    private var isMenuOpen = false

    static var connectedMask: Int {
        let count = min(GCController.controllers().filter { $0.extendedGamepad != nil }.count, 16)
        return count == 0 ? 0 : (1 << count) - 1
    }

    func start() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: nil) { [weak self] note in
                guard let controller = note.object as? GCController else { return }
                self?.queue.async { self?.add(controller) }
            },
            center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: nil) { [weak self] note in
                guard let controller = note.object as? GCController else { return }
                self?.queue.async { self?.remove(controller) }
            },
        ]
        let present = GCController.controllers()
        queue.async { present.forEach(self.add) }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        queue.sync {
            pads.values.forEach { $0.close() }
            pads = [:]
        }
    }

    /// Introduces every controller. Each new connection needs this, because the PC starts out knowing none of them.
    func introduceAll() {
        queue.async { [self] in
            for pad in pads.values {
                pad.announce(mask: mask)
                // Whatever was held before a reconnect still is.
                if !isMenuOpen { pad.send(mask: mask) }
            }
        }
    }

    func sendBatteries() {
        queue.async { self.pads.values.forEach { $0.sendBattery() } }
    }

    func setMenu(open: Bool) {
        queue.async { [self] in
            isMenuOpen = open
            for pad in pads.values {
                pad.send(released: true, mask: mask)
                // The press that closes the menu shouldn't also reach the game.
                pad.waitsForRelease = true
            }
        }
    }

    /// Lets go of every button, for when the stream loses focus.
    func releaseAll() {
        queue.async { self.pads.values.forEach { $0.send(released: true, mask: self.mask) } }
    }

    func handle(_ event: StreamEngine.Event) {
        queue.async { [self] in
            switch event {
            case .rumble(let id, let low, let high): pad(id)?.rumble(low: low, high: high)
            case .triggerRumble(let id, let left, let right): pad(id)?.rumbleTriggers(left: left, right: right)
            case .motionWanted(let id, let type, let hertz): pad(id)?.reportMotion(type: type, hertz: hertz, on: queue)
            case .light(let id, let red, let green, let blue):
                pad(id)?.controller.light?.color = GCColor(red: Float(red) / 255, green: Float(green) / 255, blue: Float(blue) / 255)
            case .ended: break
            }
        }
    }

    private var mask: UInt16 { pads.keys.reduce(0) { $0 | 1 << UInt16($1) } }
    private func pad(_ id: UInt16) -> Pad? { UInt8(exactly: id).flatMap { pads[$0] } }

    private func add(_ controller: GCController) {
        guard let gamepad = controller.extendedGamepad, !pads.values.contains(where: { $0.controller === controller }),
              let id = (UInt8(0)..<16).first(where: { pads[$0] == nil }) else { return }
        let pad = Pad(controller, id: id)
        pads[id] = pad
        controller.playerIndex = GCControllerPlayerIndex(rawValue: Int(id)) ?? .indexUnset
        controller.handlerQueue = queue
        // Otherwise iOS keeps buttons such as Home and Share for itself.
        controller.physicalInputProfile.allElements.forEach { $0.preferredSystemGestureState = .disabled }
        pad.announce(mask: mask)
        gamepad.valueChangedHandler = { [weak self, weak pad] _, _ in
            guard let self, let pad else { return }
            if self.isMenuOpen {
                if let move = pad.menuMove() { self.onMenuMove?(move) }
                return
            }
            pad.send(mask: self.mask)
            if pad.menuShortcutPressed {
                pad.send(released: true, mask: self.mask)
                self.onMenuShortcut?()
            }
        }
    }

    private func remove(_ controller: GCController) {
        guard let entry = pads.first(where: { $0.value.controller === controller }) else { return }
        entry.value.close()
        pads[entry.key] = nil
        LiSendMultiControllerEvent(entry.key, mask, 0, 0, 0, 0, 0, 0, 0)
    }
}

private final class Pad {
    let controller: GCController
    private let id: UInt8
    private var motors: [GCHapticsLocality: Motor] = [:]
    private var timers: [UInt8: DispatchSourceTimer] = [:]
    private var touches: [Bool] = [false, false]
    private var lastBattery: (state: UInt8, percent: UInt8)?
    private(set) var menuShortcutPressed = false
    var waitsForRelease = false
    private var lastMove: MenuNavigator.Move?

    init(_ controller: GCController, id: UInt8) {
        self.controller = controller
        self.id = id
    }

    func close() {
        controller.extendedGamepad?.valueChangedHandler = nil
        controller.physicalInputProfile.allElements.forEach { $0.preferredSystemGestureState = .enabled }
        timers.values.forEach { $0.cancel() }
        timers = [:]
        motors.values.forEach { $0.close() }
        motors = [:]
        if controller.motion?.sensorsRequireManualActivation == true { controller.motion?.sensorsActive = false }
    }

    func announce(mask: UInt16) {
        guard let pad = controller.extendedGamepad else { return }
        let extra = controller.physicalInputProfile.buttons
        var buttons = PLAY_FLAG | UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG | LB_FLAG | RB_FLAG
            | A_FLAG | B_FLAG | X_FLAG | Y_FLAG
        if pad.buttonOptions != nil { buttons |= BACK_FLAG }
        if pad.buttonHome != nil { buttons |= SPECIAL_FLAG }
        if pad.leftThumbstickButton != nil { buttons |= LS_CLK_FLAG }
        if pad.rightThumbstickButton != nil { buttons |= RS_CLK_FLAG }
        for (name, flag) in Self.extraButtons where extra[name] != nil { buttons |= flag }

        var abilities = LI_CCAP_ANALOG_TRIGGERS
        let places = controller.haptics?.supportedLocalities ?? []
        if places.contains(.handles) { abilities |= LI_CCAP_RUMBLE }
        if places.contains(.triggers) { abilities |= LI_CCAP_TRIGGER_RUMBLE }
        if let motion = controller.motion {
            abilities |= LI_CCAP_ACCEL
            if motion.hasRotationRate { abilities |= LI_CCAP_GYRO }
        }
        if controller.light != nil { abilities |= LI_CCAP_RGB_LED }
        if controller.battery != nil { abilities |= LI_CCAP_BATTERY_STATE }
        if controller.physicalInputProfile.dpads[GCInputDualShockTouchpadOne] != nil { abilities |= LI_CCAP_TOUCHPAD }

        let type: Int32
        switch pad {
        case is GCDualSenseGamepad, is GCDualShockGamepad: type = LI_CTYPE_PS
        case is GCXboxGamepad: type = LI_CTYPE_XBOX
        default: type = controller.productCategory.contains("Switch") ? LI_CTYPE_NINTENDO : LI_CTYPE_UNKNOWN
        }
        LiSendControllerArrivalEvent(id, mask, UInt8(type), UInt32(buttons), UInt16(abilities))
        lastBattery = nil
        sendBattery()
    }

    private static let extraButtons: [(String, Int32)] = [
        (GCInputXboxPaddleOne, PADDLE1_FLAG), (GCInputXboxPaddleTwo, PADDLE2_FLAG),
        (GCInputXboxPaddleThree, PADDLE3_FLAG), (GCInputXboxPaddleFour, PADDLE4_FLAG),
        (GCInputButtonShare, MISC_FLAG), (GCInputDualShockTouchpadButton, TOUCHPAD_FLAG),
    ]

    func send(released: Bool = false, mask: UInt16) {
        guard let pad = controller.extendedGamepad else { return }
        if released {
            LiSendMultiControllerEvent(id, mask, 0, 0, 0, 0, 0, 0, 0)
            return
        }
        let buttons: [(GCControllerButtonInput?, Int32)] = [
            (pad.buttonA, A_FLAG), (pad.buttonB, B_FLAG), (pad.buttonX, X_FLAG), (pad.buttonY, Y_FLAG),
            (pad.dpad.up, UP_FLAG), (pad.dpad.down, DOWN_FLAG), (pad.dpad.left, LEFT_FLAG), (pad.dpad.right, RIGHT_FLAG),
            (pad.leftShoulder, LB_FLAG), (pad.rightShoulder, RB_FLAG),
            (pad.leftThumbstickButton, LS_CLK_FLAG), (pad.rightThumbstickButton, RS_CLK_FLAG),
            (pad.buttonMenu, PLAY_FLAG), (pad.buttonOptions, BACK_FLAG), (pad.buttonHome, SPECIAL_FLAG),
        ]
        var flags: Int32 = 0
        for (button, flag) in buttons where button?.isPressed == true { flags |= flag }
        let extra = controller.physicalInputProfile.buttons
        for (name, flag) in Self.extraButtons where extra[name]?.isPressed == true { flags |= flag }

        if waitsForRelease {
            guard flags == 0 else { return }
            waitsForRelease = false
        }
        let shortcut = PLAY_FLAG | BACK_FLAG | LB_FLAG | RB_FLAG
        menuShortcutPressed = flags & shortcut == shortcut

        LiSendMultiControllerEvent(
            id, mask, flags, Self.trigger(pad.leftTrigger), Self.trigger(pad.rightTrigger),
            Self.axis(pad.leftThumbstick.xAxis), Self.axis(pad.leftThumbstick.yAxis),
            Self.axis(pad.rightThumbstick.xAxis), Self.axis(pad.rightThumbstick.yAxis))
        sendTouchpad()
    }

    /// Returns each press once, however long it is held.
    func menuMove() -> MenuNavigator.Move? {
        guard let pad = controller.extendedGamepad else { return nil }
        let stick = pad.leftThumbstick.yAxis.value
        let move: MenuNavigator.Move? = if pad.buttonA.isPressed { .choose } else if pad.buttonB.isPressed { .back }
            else if pad.dpad.down.isPressed || stick < -0.6 { .next } else if pad.dpad.up.isPressed || stick > 0.6 { .previous }
            else { nil }
        defer { lastMove = move }
        return move == lastMove ? nil : move
    }

    private static func trigger(_ button: GCControllerButtonInput) -> UInt8 { UInt8(min(max(button.value, 0), 1) * 255) }
    private static func axis(_ axis: GCControllerAxisInput) -> Int16 { Int16(min(max(axis.value, -1), 1) * 32767) }

    private func sendTouchpad() {
        let fingers = [GCInputDualShockTouchpadOne, GCInputDualShockTouchpadTwo]
        for (index, name) in fingers.enumerated() {
            guard let finger = controller.physicalInputProfile.dpads[name] else { return }
            let x = finger.xAxis.value, y = finger.yAxis.value
            // The controller reports exactly the centre when nothing is touching.
            let isDown = x != 0 || y != 0
            guard isDown || touches[index] else { continue }
            let event = !isDown ? LI_TOUCH_EVENT_UP : touches[index] ? LI_TOUCH_EVENT_MOVE : LI_TOUCH_EVENT_DOWN
            touches[index] = isDown
            LiSendControllerTouchEvent(id, UInt8(event), UInt32(index), (x + 1) / 2, (1 - y) / 2, isDown ? 1 : 0)
        }
    }

    func sendBattery() {
        guard let battery = controller.battery else { return }
        let state: Int32
        switch battery.batteryState {
        case .full: state = LI_BATTERY_STATE_FULL
        case .charging: state = LI_BATTERY_STATE_CHARGING
        case .discharging: state = LI_BATTERY_STATE_DISCHARGING
        default: state = LI_BATTERY_STATE_UNKNOWN
        }
        let report = (state: UInt8(state), percent: UInt8(min(max(battery.batteryLevel, 0), 1) * 100))
        guard lastBattery == nil || lastBattery! != report else { return }
        lastBattery = report
        LiSendControllerBatteryEvent(id, report.state, report.percent)
    }

    // MARK: From the PC

    func rumble(low: UInt16, high: UInt16) {
        if controller.haptics?.supportedLocalities.contains(.leftHandle) == true {
            motor(.leftHandle)?.set(low)
            motor(.rightHandle)?.set(high)
        } else {
            motor(.default)?.set(max(low, high))
        }
    }

    func rumbleTriggers(left: UInt16, right: UInt16) {
        motor(.leftTrigger)?.set(left)
        motor(.rightTrigger)?.set(right)
    }

    private func motor(_ place: GCHapticsLocality) -> Motor? {
        if let motor = motors[place] { return motor }
        guard let haptics = controller.haptics, haptics.supportedLocalities.contains(place),
              let engine = haptics.createEngine(withLocality: place) else { return nil }
        let motor = Motor(engine)
        motors[place] = motor
        return motor
    }

    func reportMotion(type: UInt8, hertz: UInt16, on queue: DispatchQueue) {
        timers.removeValue(forKey: type)?.cancel()
        guard let motion = controller.motion else { return }
        if hertz > 0 {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now(), repeating: 1 / Double(min(hertz, 1000)))
            timer.setEventHandler { [id] in
                // Axes follow the convention the PC side expects: metres per second squared, and degrees per second.
                if type == UInt8(LI_MOTION_TYPE_ACCEL) {
                    let a = motion.acceleration, g = 9.80665
                    LiSendControllerMotionEvent(id, type, Float(a.x * -g), Float(a.z * -g), Float(a.y * g))
                } else if motion.hasRotationRate {
                    let r = motion.rotationRate, degrees = 180 / Double.pi
                    LiSendControllerMotionEvent(id, type, Float(r.x * degrees), Float(r.z * degrees), Float(r.y * -degrees))
                }
            }
            timer.resume()
            timers[type] = timer
        }
        if motion.sensorsRequireManualActivation { motion.sensorsActive = !timers.isEmpty }
    }
}

/// One rumble motor: a continuous effect whose strength changes.
private final class Motor {
    private let engine: CHHapticEngine
    private var player: CHHapticPatternPlayer?
    private var isPlaying = false

    init(_ engine: CHHapticEngine) {
        self.engine = engine
        engine.playsHapticsOnly = true
        engine.isAutoShutdownEnabled = false
    }

    func set(_ strength: UInt16) {
        do {
            if strength == 0 {
                if isPlaying { try player?.stop(atTime: CHHapticTimeImmediate) }
                isPlaying = false
                return
            }
            if player == nil || !isPlaying {
                try engine.start()
                let event = CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: 1)],
                    relativeTime: 0, duration: TimeInterval(GCHapticDurationInfinite))
                player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
            }
            let level = CHHapticDynamicParameter(
                parameterID: .hapticIntensityControl, value: Float(strength) / 65535, relativeTime: 0)
            try player?.sendParameters([level], atTime: CHHapticTimeImmediate)
            if !isPlaying { try player?.start(atTime: CHHapticTimeImmediate) }
            isPlaying = true
        } catch {
            // Rumble is a nicety. Start fresh next time rather than disturb the game.
            player = nil
            isPlaying = false
        }
    }

    func close() {
        try? player?.cancel()
        engine.stop()
    }
}
