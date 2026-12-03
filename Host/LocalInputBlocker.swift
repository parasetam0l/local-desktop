import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Drops this Mac's own keyboard and trackpad (or mouse) input while a remote session
/// asks for it, so whatever lies on the keyboard can't type or click. Events that
/// LocalDesktop injects carry `injectedEventTag` and pass.
///
/// An event tap can't stop the pointer from moving (the window server moves it before
/// taps see the event), so a moved pointer is put back where LocalDesktop last left it.
/// The tap runs on its own thread because every input event on the Mac waits for its
/// callback. macOS removes the tap with the process, so input comes back even if
/// LocalDesktop quits or crashes. Password fields and Terminal password prompts
/// (macOS Secure Input) hide keystrokes from event taps; when Input Monitoring is
/// granted, `HIDKeyboardBlocker` also drops physical keyboard events inside `hidd`
/// (`UserKeyMapping`) so Secure Input cannot bypass keyboard blocking. When Input
/// Monitoring isn't granted, `isSecureInputActive` tracks whether Secure Input is
/// currently letting keyboard input through, and the heartbeat keeps the tap enabled
/// once macOS allows it again. Key releases pass so nothing stays pressed.
///
/// Sessions run on the main queue, so anything that stalls it, such as a modal alert,
/// stops sessions from ending or injecting input, and only the Mac's own input can clear
/// it. So blocking lets input through (and clears HID key mappings) while the main
/// queue is stuck.
///
/// The person at the Mac gets out by shaking the mouse or trackpad left and right:
/// pointer events still reach the tap (Secure Input hides only keystrokes), and
/// nothing lying on the keyboard can do it. `onShake` then asks for Touch ID.
final class LocalInputBlocker: @unchecked Sendable {
    /// `InputInjector` sets this as the user data of every event it posts.
    static let injectedEventTag: Int64 = 0x4C44_6573_6B74 // "LDeskt"

    private let lock = NSLock()
    private let isSecureInputEnabled: @Sendable () -> Bool
    private let hidBlocker: HIDKeyboardBlocker
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var stallTimer: CFRunLoopTimer?
    /// Where LocalDesktop last put the pointer; set before the tap starts, then only on its thread.
    private var heldPosition: CGPoint?
    /// How long the main queue may go quiet before the Mac's own input passes.
    static let mainQueueStallLimit: TimeInterval = 3
    private var lastMainQueueBeat: TimeInterval?
    private var _isSecureInputActive = false
    private var _isHIDBlockingActive = false
    private var restartedWhileDisabled = false
    private var heartbeat: DispatchSourceTimer?
    private var _onStateChange: (@Sendable () -> Void)?
    private var _onShake: (@Sendable () -> Void)?
    /// Only the tap's thread touches it once the tap runs.
    private var shakeDetector = PointerShakeDetector()
    /// Called on the tap's thread when the Mac's own pointer is shaken while blocked.
    var onShake: (@Sendable () -> Void)? {
        get { lock.withLock { _onShake } }
        set { lock.withLock { _onShake = newValue } }
    }
    var onStateChange: (@Sendable () -> Void)? {
        get { lock.withLock { _onStateChange } }
        set { lock.withLock { _onStateChange = newValue } }
    }

    init(isSecureInputEnabled: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() },
         hidBlocker: HIDKeyboardBlocker = HIDKeyboardBlocker()) {
        self.isSecureInputEnabled = isSecureInputEnabled
        self.hidBlocker = hidBlocker
    }

    var isActive: Bool { lock.withLock { tap != nil } }
    /// True when macOS Secure Input is active *and* HID keyboard blocking isn't active
    /// to cover it, so physical keyboard input can reach password fields.
    var isSecureInputActive: Bool { lock.withLock { _isSecureInputActive } }
    /// True when `HIDKeyboardBlocker` is actively dropping physical keystrokes inside `hidd`.
    var isKeyboardBlockedInSecureInput: Bool { lock.withLock { _isHIDBlockingActive } }

    /// Starts blocking. False when macOS refuses the event tap, which needs the
    /// Accessibility permission.
    func start() -> Bool {
        if isActive { return true }
        let initialPosition = CGEvent(source: nil)?.location
        lock.withLock {
            heldPosition = initialPosition
            restartedWhileDisabled = false
            shakeDetector = PointerShakeDetector()
        }

        let started = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var created = false
        let thread = Thread { [self] in
            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            // At the HID level, ahead of the session, so system shortcuts like modifier and
            // function key combinations can't act on input first.
            guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
                                              options: .defaultTap, eventsOfInterest: Self.eventMask,
                                              callback: tapCallback, userInfo: userInfo),
                  let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                started.signal()
                return
            }
            let runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            let stalled = lock.withLock { isMainQueueStalledLocked }
            let hidActive = stalled ? false : hidBlocker.syncBlocking()
            let rawSecure = isSecureInputEnabled()
            let timer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault,
                CFAbsoluteTimeGetCurrent() + 1,
                1,
                0,
                0
            ) { [weak self] _ in
                self?.checkMainQueueStallOnBlockerThread()
            }
            if let timer {
                CFRunLoopAddTimer(runLoop, timer, .commonModes)
            }

            lock.withLock {
                self.tap = tap
                self.runLoop = runLoop
                self.stallTimer = timer
                self._isHIDBlockingActive = hidActive
                self._isSecureInputActive = rawSecure && !hidActive
            }
            created = true
            started.signal()
            CFRunLoopRun()
        }
        thread.name = "LocalDesktop input blocker"
        thread.qualityOfService = .userInteractive
        thread.start()
        started.wait()
        if created { startHeartbeat() }
        return created
    }

    /// Runs on the blocker's own runloop thread so a stalled main queue can't delay it.
    private func checkMainQueueStallOnBlockerThread() {
        let (active, stalled) = lock.withLock { (tap != nil, isMainQueueStalledLocked) }
        guard active, stalled, hidBlocker.isBlocking else { return }
        hidBlocker.unblockAll()
        let rawSecure = isSecureInputEnabled()
        let changed = lock.withLock {
            let oldHID = _isHIDBlockingActive
            let oldSecure = _isSecureInputActive
            _isHIDBlockingActive = false
            _isSecureInputActive = rawSecure
            return oldHID || (oldSecure != rawSecure)
        }
        if changed {
            onStateChange?()
        }
    }

    /// Runs on the same queue as sessions, so it stops exactly when they do.
    private func startHeartbeat() {
        heartbeat?.cancel()
        noteMainQueueAlive()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.noteMainQueueAlive()
            self.refreshHealth()
        }
        timer.resume()
        heartbeat = timer
    }

    func noteMainQueueAlive(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock { lastMainQueueBeat = time }
    }

    private var isMainQueueStalledLocked: Bool {
        guard let beat = lastMainQueueBeat else { return false }
        return ProcessInfo.processInfo.systemUptime - beat > Self.mainQueueStallLimit
    }

    func stop() {
        heartbeat?.cancel()
        heartbeat = nil
        let (tap, runLoop, stallTimer) = lock.withLock {
            defer {
                self.tap = nil
                self.runLoop = nil
                self.stallTimer = nil
                self.heldPosition = nil
                self.lastMainQueueBeat = nil
                self._isSecureInputActive = false
                self._isHIDBlockingActive = false
                self.restartedWhileDisabled = false
            }
            return (self.tap, self.runLoop, self.stallTimer)
        }
        hidBlocker.unblockAll()
        if let stallTimer {
            CFRunLoopTimerInvalidate(stallTimer)
        }
        guard let tap, let runLoop else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        CFRunLoopStop(runLoop)
    }

    /// Re-checks Secure Input, syncs HID keyboard blocking, and verifies macOS didn't
    /// leave the tap disabled (e.g. after a timeout during Secure Input or across sleep/wake).
    func refreshHealth() {
        let tap = lock.withLock { self.tap }
        guard let tap else { return }
        evaluateHealth(
            syncHID: true,
            tapEnabled: { CGEvent.tapIsEnabled(tap: tap) },
            enableTap: {
                CGEvent.tapEnable(tap: tap, enable: true)
                return CGEvent.tapIsEnabled(tap: tap)
            },
            restartTap: { [self] in
                stop()
                return start()
            }
        )
    }

    func evaluateHealth(syncHID: Bool = false,
                        tapEnabled: () -> Bool,
                        enableTap: () -> Bool,
                        restartTap: () -> Bool) {
        if syncHID {
            if lock.withLock({ isMainQueueStalledLocked }) {
                hidBlocker.unblockAll()
            } else {
                hidBlocker.syncBlocking()
            }
        }
        let rawSecure = isSecureInputEnabled()
        let hidActive = hidBlocker.isBlocking
        let effectiveSecure = rawSecure && !hidActive
        let (wasSecure, wasHIDActive, alreadyRestarted) = lock.withLock {
            let previousSecure = _isSecureInputActive
            let previousHID = _isHIDBlockingActive
            _isSecureInputActive = effectiveSecure
            _isHIDBlockingActive = hidActive
            return (previousSecure, previousHID, restartedWhileDisabled)
        }
        var stateChanged = (effectiveSecure != wasSecure) || (hidActive != wasHIDActive)

        if tapEnabled() {
            lock.withLock { restartedWhileDisabled = false }
        } else if enableTap() {
            lock.withLock { restartedWhileDisabled = false }
        } else if !rawSecure && !alreadyRestarted {
            // macOS may keep an old Mach port disabled after wake/unlock or a timeout;
            // replace it once per disable episode once Secure Input is clear.
            let restarted = restartTap()
            let (nowSecure, nowHID) = lock.withLock {
                restartedWhileDisabled = true
                return (_isSecureInputActive, _isHIDBlockingActive)
            }
            if !restarted || nowSecure != wasSecure || nowHID != wasHIDActive {
                stateChanged = true
            }
        }

        if stateChanged {
            onStateChange?()
        }
    }

    /// The tap's decision: LocalDesktop's own events, the tap's housekeeping and releases
    /// pass, anything else is dropped.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS turns a slow tap off; keep blocking.
            if let tap = lock.withLock({ self.tap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        default:
            break
        }

        let isPointerMove = Self.pointerMoves.contains(type)
        if event.getIntegerValueField(.eventSourceUserData) == Self.injectedEventTag {
            if isPointerMove || Self.pointerButtons.contains(type) {
                lock.withLock { heldPosition = event.location }
            }
            return Unmanaged.passUnretained(event)
        }
        let (stalled, held) = lock.withLock { (isMainQueueStalledLocked, heldPosition) }
        // A key held when blocking started would otherwise stay pressed. A release does
        // nothing on its own.
        if Self.isRelease(type, event) || stalled { return Unmanaged.passUnretained(event) }
        if isPointerMove {
            if let held {
                CGWarpMouseCursorPosition(held)
                CGAssociateMouseAndMouseCursorPosition(1)
            }
            let dx = event.getDoubleValueField(.mouseEventDeltaX)
            if shakeDetector.add(dx: dx, at: ProcessInfo.processInfo.systemUptime) {
                onShake?()
            }
        }
        return nil
    }

    static func isRelease(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return true
        case .flagsChanged:
            guard let flag = modifierFlags[event.getIntegerValueField(.keyboardEventKeycode)] else { return false }
            return event.flags.rawValue & flag == 0
        default:
            // Media and brightness keys: system-defined events with the key state in data1.
            guard type.rawValue == 14, let systemEvent = NSEvent(cgEvent: event),
                  systemEvent.subtype.rawValue == 8 else { return false }
            return (systemEvent.data1 & 0xFF00) >> 8 == 0x0B
        }
    }

    // NX_DEVICE*KEYMASK for each modifier, and the Fn flag. Caps Lock toggles in hardware
    // below the tap, so its events have no release to pass.
    private static let modifierFlags: [Int64: UInt64] = [
        54: 0x10, 55: 0x08, 56: 0x02, 60: 0x04, 59: 0x01, 62: 0x2000, 58: 0x20, 61: 0x40, 63: 0x800000,
    ]

    private static let pointerMoves: Set<CGEventType> = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    private static let pointerButtons: Set<CGEventType> = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                                           .otherMouseDown, .otherMouseUp]

    static let eventMask: CGEventMask = {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .scrollWheel, .tabletPointer, .tabletProximity]
        let raw = (types + Array(pointerMoves) + Array(pointerButtons)).map(\.rawValue) + [
            14,                                 // system-defined: media, brightness and volume keys
            18, 19, 20, 29, 30, 31, 32, 33, 34, // trackpad gestures (rotate, magnify, swipe, force click…)
        ]
        return raw.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1)) }
    }()
}

/// Spots the pointer being shaken left and right: `swingsNeeded` swings of at least
/// `minSwing` points each, all ending within `window` seconds. Moving the mouse to
/// work, or a tablet's stylus drifting, doesn't swing back and forth that fast.
struct PointerShakeDetector {
    static let swingsNeeded = 4
    static let minSwing = 60.0
    static let window: TimeInterval = 1.2

    private var direction = 0
    private var travel = 0.0
    private var swingEnds: [TimeInterval] = []

    /// Feeds one horizontal pointer delta; true once a shake is complete.
    mutating func add(dx: Double, at time: TimeInterval) -> Bool {
        guard dx != 0 else { return false }
        let newDirection = dx > 0 ? 1 : -1
        if newDirection == direction {
            travel += abs(dx)
            return false
        }
        if direction != 0, travel >= Self.minSwing { swingEnds.append(time) }
        swingEnds.removeAll { time - $0 > Self.window }
        direction = newDirection
        travel = abs(dx)
        guard swingEnds.count >= Self.swingsNeeded else { return false }
        self = PointerShakeDetector()
        return true
    }
}

private func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                         userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<LocalInputBlocker>.fromOpaque(userInfo).takeUnretainedValue().handle(type, event)
}
