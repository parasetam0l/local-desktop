import AppKit
import XCTest
import CoreGraphics

final class LocalInputBlockerTests: XCTestCase {
    private let blocker = LocalInputBlocker()

    private func key(tagged: Bool) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        if tagged { event.setIntegerValueField(.eventSourceUserData, value: LocalInputBlocker.injectedEventTag) }
        return event
    }

    private func click(_ type: CGEventType, tagged: Bool) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type,
                                          mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left))
        if tagged { event.setIntegerValueField(.eventSourceUserData, value: LocalInputBlocker.injectedEventTag) }
        return event
    }

    /// The tap hands back unretained events, so the event is kept alive here and only
    /// the decision leaves.
    private func passes(_ type: CGEventType, _ event: CGEvent) -> Bool {
        withExtendedLifetime(event) { blocker.handle(type, event) != nil }
    }

    func testLocalDesktopsOwnEventsPass() throws {
        XCTAssertTrue(passes(.keyDown, try key(tagged: true)))
        XCTAssertTrue(passes(.leftMouseDown, try click(.leftMouseDown, tagged: true)))
    }

    func testTheMacsOwnInputPassesOnlyWhileTheMainQueueIsStuck() throws {
        let now = ProcessInfo.processInfo.systemUptime
        blocker.noteMainQueueAlive(at: now)
        XCTAssertFalse(passes(.keyDown, try key(tagged: false)))
        blocker.noteMainQueueAlive(at: now - LocalInputBlocker.mainQueueStallLimit - 1)
        XCTAssertTrue(passes(.keyDown, try key(tagged: false)))
        blocker.noteMainQueueAlive(at: now)
        XCTAssertFalse(passes(.keyDown, try key(tagged: false)))
    }

    func testTheMacsOwnInputIsDropped() throws {
        XCTAssertFalse(passes(.keyDown, try key(tagged: false)))
        XCTAssertFalse(passes(.flagsChanged, try key(tagged: false)))
        XCTAssertFalse(passes(.leftMouseDown, try click(.leftMouseDown, tagged: false)))
        let scroll = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 5, wheel2: 0, wheel3: 0))
        XCTAssertFalse(passes(.scrollWheel, scroll))
    }

    func testReleasesPassSoNothingStaysPressed() throws {
        let keyUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false))
        XCTAssertTrue(passes(.keyUp, keyUp))
        XCTAssertTrue(passes(.rightMouseUp, try click(.rightMouseUp, tagged: false)))
    }

    private func modifier(keyCode: Int64, flags: UInt64) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(source: nil))
        event.type = .flagsChanged
        event.setIntegerValueField(.keyboardEventKeycode, value: keyCode)
        event.flags = CGEventFlags(rawValue: flags)
        return event
    }

    func testOnlyAModifiersReleasePasses() throws {
        XCTAssertTrue(passes(.flagsChanged, try modifier(keyCode: 56, flags: 0x100)))
        XCTAssertFalse(passes(.flagsChanged, try modifier(keyCode: 56, flags: 0x20102)))
        XCTAssertFalse(passes(.flagsChanged, try modifier(keyCode: 57, flags: 0x100)))
    }

    private func mediaKey(state: Int) throws -> CGEvent {
        let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, subtype: 8, data1: (1 << 16) | (state << 8), data2: -1)
        return try XCTUnwrap(event?.cgEvent)
    }

    func testOnlyAMediaKeysReleasePasses() throws {
        let systemDefined = try XCTUnwrap(CGEventType(rawValue: 14))
        XCTAssertTrue(passes(systemDefined, try mediaKey(state: 0x0B)))
        XCTAssertFalse(passes(systemDefined, try mediaKey(state: 0x0A)))
    }

    func testOtherTaggedValuesDontPass() throws {
        let event = try key(tagged: false)
        event.setIntegerValueField(.eventSourceUserData, value: 42)
        XCTAssertFalse(passes(.keyDown, event))
    }

    func testDisabledTapNoticesPassThrough() throws {
        XCTAssertTrue(passes(.tapDisabledByTimeout, try key(tagged: false)))
        XCTAssertTrue(passes(.tapDisabledByUserInput, try key(tagged: false)))
    }

    func testMaskCoversKeyboardPointerAndGestures() {
        let mask = LocalInputBlocker.eventMask
        func covers(_ raw: UInt32) -> Bool { mask & (CGEventMask(1) << CGEventMask(raw)) != 0 }
        for type: CGEventType in [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp,
                                  .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel] {
            XCTAssertTrue(covers(type.rawValue), "\(type.rawValue)")
        }
        XCTAssertTrue(covers(14), "media and brightness keys")
        XCTAssertTrue(covers(29), "trackpad gestures")
        XCTAssertFalse(covers(CGEventType.null.rawValue))
    }

    func testSecureInputStateTransitionsFireCallbackOnlyOnChange() {
        final class Box: @unchecked Sendable {
            var secure = false
            var notifications = 0
        }
        let box = Box()
        let testBlocker = LocalInputBlocker(isSecureInputEnabled: { box.secure })
        testBlocker.onStateChange = { box.notifications += 1 }

        testBlocker.evaluateHealth(tapEnabled: { true }, enableTap: { true }, restartTap: { false })
        XCTAssertFalse(testBlocker.isSecureInputActive)
        XCTAssertEqual(box.notifications, 0)

        box.secure = true
        testBlocker.evaluateHealth(tapEnabled: { true }, enableTap: { true }, restartTap: { false })
        XCTAssertTrue(testBlocker.isSecureInputActive)
        XCTAssertEqual(box.notifications, 1)

        testBlocker.evaluateHealth(tapEnabled: { true }, enableTap: { true }, restartTap: { false })
        XCTAssertTrue(testBlocker.isSecureInputActive)
        XCTAssertEqual(box.notifications, 1)

        box.secure = false
        testBlocker.evaluateHealth(tapEnabled: { true }, enableTap: { true }, restartTap: { false })
        XCTAssertFalse(testBlocker.isSecureInputActive)
        XCTAssertEqual(box.notifications, 2)

        testBlocker.stop()
        XCTAssertFalse(testBlocker.isSecureInputActive)
    }

    func testDisabledTapReenablesWithoutRestartWhenPossible() {
        let testBlocker = LocalInputBlocker(isSecureInputEnabled: { false })
        var enableCalls = 0
        var restartCalls = 0

        testBlocker.evaluateHealth(
            tapEnabled: { false },
            enableTap: {
                enableCalls += 1
                return true
            },
            restartTap: {
                restartCalls += 1
                return true
            }
        )

        XCTAssertEqual(enableCalls, 1)
        XCTAssertEqual(restartCalls, 0)
    }

    func testDisabledTapWaitsOutSecureInputThenRestartsOncePerEpisode() {
        final class Box: @unchecked Sendable { var secure = true }
        let box = Box()
        let testBlocker = LocalInputBlocker(isSecureInputEnabled: { box.secure })
        var tapEnabled = false
        var enableResult = false
        var restartCalls = 0

        // Disabled while Secure Input is active: tries enable, does not spin-restart.
        testBlocker.evaluateHealth(tapEnabled: { tapEnabled }, enableTap: { enableResult }, restartTap: {
            restartCalls += 1
            return true
        })
        XCTAssertEqual(restartCalls, 0)

        // Secure Input clears and tap is still disabled: restarts once.
        box.secure = false
        testBlocker.evaluateHealth(tapEnabled: { tapEnabled }, enableTap: { enableResult }, restartTap: {
            restartCalls += 1
            return true
        })
        XCTAssertEqual(restartCalls, 1)

        // Still disabled on the next tick: guarded against restart loop.
        testBlocker.evaluateHealth(tapEnabled: { tapEnabled }, enableTap: { enableResult }, restartTap: {
            restartCalls += 1
            return true
        })
        XCTAssertEqual(restartCalls, 1)

        // Once healthy again, a later disable episode can restart once more.
        tapEnabled = true
        testBlocker.evaluateHealth(tapEnabled: { tapEnabled }, enableTap: { enableResult }, restartTap: {
            restartCalls += 1
            return true
        })
        tapEnabled = false
        testBlocker.evaluateHealth(tapEnabled: { tapEnabled }, enableTap: { enableResult }, restartTap: {
            restartCalls += 1
            return true
        })
        XCTAssertEqual(restartCalls, 2)
    }

    func testFailedRestartNotifiesStateChange() {
        final class Box: @unchecked Sendable { var notifications = 0 }
        let box = Box()
        let testBlocker = LocalInputBlocker(isSecureInputEnabled: { false })
        testBlocker.onStateChange = { box.notifications += 1 }

        testBlocker.evaluateHealth(tapEnabled: { false }, enableTap: { false }, restartTap: { false })
        XCTAssertEqual(box.notifications, 1)
    }

    // MARK: - HID keyboard blocking (Secure Input)

    private final class FakeHIDKeyboardDriver: HIDKeyboardSystemDriver, @unchecked Sendable {
        private let lock = NSLock()
        var granted = false
        var services: [UInt64: [HIDKeyMappingPair]] = [:]
        var setCalls: [(registryID: UInt64, count: Int)] = []

        func isInputMonitoringGranted() -> Bool {
            lock.withLock { granted }
        }

        func keyboardServices() -> [HIDKeyboardServiceInfo] {
            lock.withLock {
                services.keys.sorted().map {
                    HIDKeyboardServiceInfo(registryID: $0, existingMapping: services[$0] ?? [])
                }
            }
        }

        func setUserKeyMapping(_ mappings: [HIDKeyMappingPair], for registryID: UInt64) -> Bool {
            lock.withLock {
                guard services[registryID] != nil else { return false }
                services[registryID] = mappings
                setCalls.append((registryID, mappings.count))
                return true
            }
        }
    }

    private func tempBackupURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hid-backup-\(UUID().uuidString).json")
    }

    func testHIDKeyboardBlockerBlocksAndRestoresExistingMappings() throws {
        let driver = FakeHIDKeyboardDriver()
        driver.granted = true
        let customMap = [HIDKeyMappingPair(src: 0x700000039, dst: 0x700000029)] // Caps Lock -> Esc
        driver.services = [100: customMap, 200: []]
        let backupURL = tempBackupURL()
        defer { try? FileManager.default.removeItem(at: backupURL) }

        let hid = HIDKeyboardBlocker(driver: driver, backupURL: backupURL)
        XCTAssertTrue(hid.syncBlocking())
        XCTAssertTrue(hid.isBlocking)
        XCTAssertEqual(hid.blockedServiceCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        XCTAssertTrue(HIDKeyboardBlocker.isBlockMapping(driver.services[100] ?? []))
        XCTAssertTrue(HIDKeyboardBlocker.isBlockMapping(driver.services[200] ?? []))

        hid.unblockAll()
        XCTAssertFalse(hid.isBlocking)
        XCTAssertEqual(driver.services[100], customMap)
        XCTAssertEqual(driver.services[200], [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    func testHIDKeyboardBlockerRequiresInputMonitoringAndUnblocksIfRevoked() {
        let driver = FakeHIDKeyboardDriver()
        driver.granted = false
        driver.services = [100: []]
        let backupURL = tempBackupURL()
        defer { try? FileManager.default.removeItem(at: backupURL) }

        let hid = HIDKeyboardBlocker(driver: driver, backupURL: backupURL)
        XCTAssertFalse(hid.syncBlocking())
        XCTAssertFalse(hid.isBlocking)
        XCTAssertTrue(driver.setCalls.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))

        driver.granted = true
        XCTAssertTrue(hid.syncBlocking())
        XCTAssertTrue(hid.isBlocking)

        driver.granted = false
        XCTAssertFalse(hid.syncBlocking())
        XCTAssertFalse(hid.isBlocking)
        XCTAssertEqual(driver.services[100], [])
    }

    func testHIDKeyboardBlockerCoversHotpluggedKeyboardWithoutRewritingExisting() {
        let driver = FakeHIDKeyboardDriver()
        driver.granted = true
        driver.services = [100: []]
        let backupURL = tempBackupURL()
        defer { try? FileManager.default.removeItem(at: backupURL) }

        let hid = HIDKeyboardBlocker(driver: driver, backupURL: backupURL)
        XCTAssertTrue(hid.syncBlocking())
        XCTAssertEqual(driver.setCalls.count, 1)

        // Calling sync again with no new keyboard does not re-write service 100.
        XCTAssertTrue(hid.syncBlocking())
        XCTAssertEqual(driver.setCalls.count, 1)

        // Plugging in a second keyboard with its own custom map backs it up and blocks it.
        let custom = [HIDKeyMappingPair(src: 0x7000000E0, dst: 0x7000000E3)]
        driver.services[300] = custom
        XCTAssertTrue(hid.syncBlocking())
        XCTAssertEqual(driver.setCalls.count, 2)
        XCTAssertEqual(driver.setCalls.last?.registryID, 300)
        XCTAssertTrue(HIDKeyboardBlocker.isBlockMapping(driver.services[300] ?? []))

        hid.unblockAll()
        XCTAssertEqual(driver.services[100], [])
        XCTAssertEqual(driver.services[300], custom)
    }

    func testHIDKeyboardBlockerCrashRecoveryRestoresBackupAndClearsSentinel() {
        let driver = FakeHIDKeyboardDriver()
        driver.granted = true
        let custom = [HIDKeyMappingPair(src: 0x700000039, dst: 0x7000000E0)]
        driver.services = [100: custom, 200: []]
        let backupURL = tempBackupURL()
        defer { try? FileManager.default.removeItem(at: backupURL) }

        do {
            let crashedBlocker = HIDKeyboardBlocker(driver: driver, backupURL: backupURL)
            XCTAssertTrue(crashedBlocker.syncBlocking())
        }
        // Also simulate an unrecorded service carrying a leftover block table.
        driver.services[400] = HIDKeyboardBlocker.blockedMappings

        HIDKeyboardBlocker.restoreFromBackupIfPresent(driver: driver, backupURL: backupURL)
        XCTAssertEqual(driver.services[100], custom)
        XCTAssertEqual(driver.services[200], [])
        XCTAssertEqual(driver.services[400], [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL.path))
    }

    func testBlockedMappingsIncludeStandardAndFnKeysAndExcludePower() {
        let sources = Set(HIDKeyboardBlocker.blockedMappings.map(\.src))
        let dsts = Set(HIDKeyboardBlocker.blockedMappings.map(\.dst))
        XCTAssertEqual(dsts, [HIDKeyboardBlocker.disabledKeyDestination])

        // Standard keys, Return, Caps Lock, modifiers, Fn/Globe, Volume Up
        XCTAssertTrue(sources.contains(0x0007_0000_0004)) // 'A'
        XCTAssertTrue(sources.contains(0x0007_0000_0028)) // Return
        XCTAssertTrue(sources.contains(0x0007_0000_0039)) // Caps Lock
        XCTAssertTrue(sources.contains(0x0007_0000_00E1)) // Left Shift
        XCTAssertTrue(sources.contains(0x0007_0000_00E3)) // Left Command
        XCTAssertTrue(sources.contains(0x00FF_0000_0003)) // Fn / Globe
        XCTAssertTrue(sources.contains(0x000C_0000_00E9)) // Volume Up

        // Power / Sleep / Reset must never be blocked.
        XCTAssertFalse(sources.contains(0x0007_0000_0066)) // KeyboardPower
        XCTAssertFalse(sources.contains(0x000C_0000_0030)) // Consumer Power
        XCTAssertFalse(sources.contains(0x000C_0000_0031)) // Consumer Reset
        XCTAssertFalse(sources.contains(0x000C_0000_0032)) // Consumer Sleep
        XCTAssertFalse(sources.contains(0x0001_0000_0081)) // System Power Down
    }

    func testSecureInputCoveredByHIDBlockingSuppressesWarningAndStallUnblocks() {
        final class Box: @unchecked Sendable {
            var secure = true
            var notifications = 0
        }
        let box = Box()
        let driver = FakeHIDKeyboardDriver()
        driver.granted = true
        driver.services = [100: []]
        let backupURL = tempBackupURL()
        defer { try? FileManager.default.removeItem(at: backupURL) }

        let hid = HIDKeyboardBlocker(driver: driver, backupURL: backupURL)
        let testBlocker = LocalInputBlocker(isSecureInputEnabled: { box.secure }, hidBlocker: hid)
        testBlocker.onStateChange = { box.notifications += 1 }

        let now = ProcessInfo.processInfo.systemUptime
        testBlocker.noteMainQueueAlive(at: now)
        testBlocker.evaluateHealth(syncHID: true, tapEnabled: { true }, enableTap: { true }, restartTap: { false })
        XCTAssertTrue(testBlocker.isKeyboardBlockedInSecureInput)
        XCTAssertFalse(testBlocker.isSecureInputActive)
        XCTAssertEqual(box.notifications, 1)

        // Main queue stall clears HID blocking so local keys work again, surfacing Secure Input.
        testBlocker.noteMainQueueAlive(at: now - LocalInputBlocker.mainQueueStallLimit - 1)
        testBlocker.evaluateHealth(syncHID: true, tapEnabled: { true }, enableTap: { true }, restartTap: { false })
        XCTAssertFalse(testBlocker.isKeyboardBlockedInSecureInput)
        XCTAssertTrue(testBlocker.isSecureInputActive)
        XCTAssertEqual(driver.services[100], [])
        XCTAssertEqual(box.notifications, 2)

        // Main queue recovery re-engages HID blocking.
        testBlocker.noteMainQueueAlive(at: now)
        testBlocker.evaluateHealth(syncHID: true, tapEnabled: { true }, enableTap: { true }, restartTap: { false })
        XCTAssertTrue(testBlocker.isKeyboardBlockedInSecureInput)
        XCTAssertFalse(testBlocker.isSecureInputActive)
        XCTAssertTrue(HIDKeyboardBlocker.isBlockMapping(driver.services[100] ?? []))
        XCTAssertEqual(box.notifications, 3)

        testBlocker.stop()
        XCTAssertEqual(driver.services[100], [])
    }

    // MARK: Shaking the pointer to take the Mac back

    private func swing(_ detector: inout PointerShakeDetector, dx: Double, steps: Int, from time: inout TimeInterval) -> Bool {
        var shaken = false
        for _ in 0..<steps {
            time += 0.01
            shaken = detector.add(dx: dx, at: time) || shaken
        }
        return shaken
    }

    func testFastLeftRightShakeIsDetected() {
        var detector = PointerShakeDetector()
        var time: TimeInterval = 100
        var results: [Bool] = []
        for i in 0..<5 {
            results.append(swing(&detector, dx: i.isMultiple(of: 2) ? 20 : -20, steps: 5, from: &time))
        }
        XCTAssertEqual(results, [false, false, false, false, true])
    }

    func testSmallJitterIsNotAShake() {
        var detector = PointerShakeDetector()
        var time: TimeInterval = 100
        for i in 0..<40 {
            XCTAssertFalse(swing(&detector, dx: i.isMultiple(of: 2) ? 5 : -5, steps: 3, from: &time))
        }
    }

    func testSlowBackAndForthIsNotAShake() {
        var detector = PointerShakeDetector()
        var time: TimeInterval = 100
        for i in 0..<10 {
            time += 1
            XCTAssertFalse(swing(&detector, dx: i.isMultiple(of: 2) ? 20 : -20, steps: 5, from: &time))
        }
    }

    func testShakingTheMacsOwnPointerCallsOnShakeAndStaysBlocked() throws {
        let testBlocker = LocalInputBlocker(isSecureInputEnabled: { false })
        final class Count: @unchecked Sendable { var value = 0 }
        let count = Count()
        testBlocker.onShake = { count.value += 1 }
        for i in 0..<5 {
            for _ in 0..<5 {
                let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                                  mouseCursorPosition: CGPoint(x: 10, y: 10), mouseButton: .left))
                event.setDoubleValueField(.mouseEventDeltaX, value: i.isMultiple(of: 2) ? 20 : -20)
                XCTAssertNil(withExtendedLifetime(event) { testBlocker.handle(.mouseMoved, event) })
            }
        }
        XCTAssertEqual(count.value, 1)
    }
}
