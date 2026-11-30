import Foundation
import IOKit
import IOKit.hid

/// One `UserKeyMapping` entry mapping a physical HID usage (`src`) to a destination (`dst`).
struct HIDKeyMappingPair: Codable, Equatable, Sendable {
    let src: UInt64
    let dst: UInt64
}

/// Snapshot of a HID keyboard service and its current `UserKeyMapping`.
struct HIDKeyboardServiceInfo: Sendable {
    let registryID: UInt64
    let existingMapping: [HIDKeyMappingPair]
}

/// Abstracts the `IOKit.hid` calls so `HIDKeyboardBlocker` and `LocalInputBlocker`
/// can be exercised in unit tests without mutating the host Mac's keyboards.
protocol HIDKeyboardSystemDriver: Sendable {
    func isInputMonitoringGranted() -> Bool
    func keyboardServices() -> [HIDKeyboardServiceInfo]
    @discardableResult
    func setUserKeyMapping(_ mappings: [HIDKeyMappingPair], for registryID: UInt64) -> Bool
}

/// Live `IOKit.hid` driver using `IOHIDEventSystemClient` and `UserKeyMapping`.
///
/// `IOHIDKeyboardFilter` runs inside `hidd` below WindowServer and below macOS
/// Secure Input (`EnableSecureEventInput`). When Input Monitoring (`ListenEvent`)
/// is granted, remapping physical keys to `KeyboardNoEvent` (`0x700000000`) causes
/// `IOHIDKeyboardFilter` to drop them before Secure Input or any app sees them,
/// while synthetic `CGEvent.post` events from `InputInjector` still pass.
final class SystemHIDKeyboardDriver: HIDKeyboardSystemDriver, @unchecked Sendable {
    private var client: IOHIDEventSystemClient?
    private var lastGrantedState = false

    private func currentClient() -> IOHIDEventSystemClient {
        let granted = isInputMonitoringGranted()
        if let existing = client, granted == lastGrantedState {
            return existing
        }
        // Recreate the connection if Input Monitoring just became granted so hidd
        // re-evaluates the audit token's TCC status immediately.
        let fresh = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        client = fresh
        lastGrantedState = granted
        return fresh
    }

    private let clientLock = NSLock()

    func isInputMonitoringGranted() -> Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    func keyboardServices() -> [HIDKeyboardServiceInfo] {
        clientLock.withLock {
            let client = currentClient()
            guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else {
                return []
            }
            var result: [HIDKeyboardServiceInfo] = []
            for service in services {
                guard IOHIDServiceClientConformsTo(service,
                                                   UInt32(kHIDPage_GenericDesktop),
                                                   UInt32(kHIDUsage_GD_Keyboard)) != 0 else {
                    continue
                }
                guard let idNumber = IOHIDServiceClientGetRegistryID(service) as? NSNumber else { continue }
                let rawMap = IOHIDServiceClientCopyProperty(service, kIOHIDUserKeyUsageMapKey as CFString)
                result.append(HIDKeyboardServiceInfo(
                    registryID: idNumber.uint64Value,
                    existingMapping: Self.parseMapping(rawMap)
                ))
            }
            return result
        }
    }

    func setUserKeyMapping(_ mappings: [HIDKeyMappingPair], for registryID: UInt64) -> Bool {
        clientLock.withLock {
            let client = currentClient()
            guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else {
                return false
            }
            let cfArray: CFArray = mappings.map { pair in
                [
                    kIOHIDKeyboardModifierMappingSrcKey: NSNumber(value: pair.src),
                    kIOHIDKeyboardModifierMappingDstKey: NSNumber(value: pair.dst),
                ] as NSDictionary
            } as CFArray

            var matched = false
            var allSucceeded = true
            for service in services {
                guard let idNumber = IOHIDServiceClientGetRegistryID(service) as? NSNumber,
                      idNumber.uint64Value == registryID else {
                    continue
                }
                matched = true
                if !IOHIDServiceClientSetProperty(service, kIOHIDUserKeyUsageMapKey as CFString, cfArray) {
                    allSucceeded = false
                }
            }
            return matched && allSucceeded
        }
    }

    private static func parseMapping(_ raw: CFTypeRef?) -> [HIDKeyMappingPair] {
        guard let items = raw as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let src = (item[kIOHIDKeyboardModifierMappingSrcKey] as? NSNumber)?.uint64Value,
                  let dst = (item[kIOHIDKeyboardModifierMappingDstKey] as? NSNumber)?.uint64Value else {
                return nil
            }
            return HIDKeyMappingPair(src: src, dst: dst)
        }
    }
}

/// Drops physical keyboard keystrokes inside `hidd` (`IOHIDKeyboardFilter`) so keys
/// are blocked even while macOS Secure Input is active (e.g. Terminal SSH password
/// prompts or password fields), while leaving Touch ID / power untouched.
final class HIDKeyboardBlocker: @unchecked Sendable {
    /// Destination usage `0x700000000` (`kHIDPage_KeyboardOrKeypad`, usage `0x00` / NoEvent).
    /// `IOHIDKeyboardFilter::processKeyMappings` treats this as invalid (`!key.isValid()`)
    /// and returns `NULL`, dropping both press and release at the HID filter stage.
    static let disabledKeyDestination: UInt64 = UInt64(kHIDPage_KeyboardOrKeypad) << 32

    private static func usage(_ page: UInt32, _ code: UInt32) -> UInt64 {
        (UInt64(page) << 32) | UInt64(code)
    }

    /// All physical keyboard keys (standard keys, modifiers, Fn/Globe, media/brightness)
    /// mapped to `disabledKeyDestination`. Power / Touch ID usages are explicitly omitted.
    static let blockedMappings: [HIDKeyMappingPair] = {
        var pairs: [HIDKeyMappingPair] = []
        let kbdPage = UInt32(kHIDPage_KeyboardOrKeypad)
        // 0x04..0x65: letters, digits, Return/Esc/Tab/Space/Backspace, punctuation,
        // Caps Lock (0x39), F1..F12, arrows, keypad, ISO backslash, Application.
        // Skip 0x66 (KeyboardPower) so hardware power keys stay untouched.
        for code: UInt32 in 0x04...0x65 {
            pairs.append(HIDKeyMappingPair(src: usage(kbdPage, code), dst: disabledKeyDestination))
        }
        // 0x67..0xA4: Keypad =, F13..F24, editing/media, International 1..9, LANG 1..9, etc.
        for code: UInt32 in 0x67...0xA4 {
            pairs.append(HIDKeyMappingPair(src: usage(kbdPage, code), dst: disabledKeyDestination))
        }
        // 0xE0..0xE7: Left/Right Control, Shift, Option, Command.
        for code: UInt32 in 0xE0...0xE7 {
            pairs.append(HIDKeyMappingPair(src: usage(kbdPage, code), dst: disabledKeyDestination))
        }

        // Consumer media/brightness/dictation/search keys (explicitly excluding 0x30 Power,
        // 0x31 Reset, 0x32 Sleep).
        let consumerPage = UInt32(kHIDPage_Consumer)
        let consumerUsages: [UInt32] = [
            0x6F, 0x70,             // Display Brightness +/-
            0x79, 0x7A,             // Keyboard Brightness +/-
            0xB5, 0xB6, 0xB7, 0xB8, // Next, Previous, Stop, Eject
            0xCD, 0xCF,             // Play/Pause, Voice Command / Dictation
            0xE2, 0xE9, 0xEA,       // Mute, Volume +/-
            0x221,                  // AC Search (Spotlight)
        ]
        for code in consumerUsages {
            pairs.append(HIDKeyMappingPair(src: usage(consumerPage, code), dst: disabledKeyDestination))
        }

        // Do Not Disturb / Focus key (Generic Desktop page 0x01, usage 0x9B).
        pairs.append(HIDKeyMappingPair(src: usage(UInt32(kHIDPage_GenericDesktop), 0x9B),
                                       dst: disabledKeyDestination))

        // Apple Top Case vendor page (0x00FF): Fn/Globe (0x03) and top-case brightness/backlight.
        let topCasePage: UInt32 = 0x00FF
        for code: UInt32 in 0x03...0x09 {
            pairs.append(HIDKeyMappingPair(src: usage(topCasePage, code), dst: disabledKeyDestination))
        }

        // Apple Vendor Keyboard page (0xFF01): Spotlight, Launchpad, Mission Control, Brightness.
        let appleKbdPage: UInt32 = 0xFF01
        for code: UInt32 in [0x01, 0x04, 0x10, 0x20, 0x21] {
            pairs.append(HIDKeyMappingPair(src: usage(appleKbdPage, code), dst: disabledKeyDestination))
        }

        return pairs
    }()

    /// Detects whether an existing mapping already looks like our own block table
    /// (e.g. left behind after an unrecovered crash) so we never back it up as "original".
    static func isBlockMapping(_ mappings: [HIDKeyMappingPair]) -> Bool {
        let sampleSrc = usage(UInt32(kHIDPage_KeyboardOrKeypad), 0x04) // 'A'
        return mappings.count >= 50
            && mappings.contains(where: { $0.src == sampleSrc && $0.dst == disabledKeyDestination })
            && mappings.allSatisfy { $0.dst == disabledKeyDestination }
    }

    static func defaultBackupURL() -> URL {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return baseDir
            .appendingPathComponent("localdesktop.host", isDirectory: true)
            .appendingPathComponent("hid_key_mapping_backup.json")
    }

    private let lock = NSLock()
    private let driver: HIDKeyboardSystemDriver
    private let backupURL: URL?
    /// Original `UserKeyMapping` per registry ID for services currently blocked by us.
    private var savedMappings: [UInt64: [HIDKeyMappingPair]] = [:]
    private var _isBlocking = false

    init(driver: HIDKeyboardSystemDriver = SystemHIDKeyboardDriver(),
         backupURL: URL? = HIDKeyboardBlocker.defaultBackupURL()) {
        self.driver = driver
        self.backupURL = backupURL
    }

    var isInputMonitoringGranted: Bool { driver.isInputMonitoringGranted() }
    var isBlocking: Bool { lock.withLock { _isBlocking } }
    var blockedServiceCount: Int { lock.withLock { savedMappings.count } }

    /// Applies the HID block table to all current keyboard services (and any new ones
    /// when called again on hotplug/heartbeat) if Input Monitoring is granted.
    /// Returns whether HID keyboard blocking is active afterward.
    @discardableResult
    func syncBlocking() -> Bool {
        guard driver.isInputMonitoringGranted() else {
            if lock.withLock({ _isBlocking || !savedMappings.isEmpty }) {
                unblockAll()
            }
            return false
        }

        let services = driver.keyboardServices()
        guard !services.isEmpty else {
            lock.withLock { _isBlocking = false }
            return false
        }

        var newlyAdded: [(registryID: UInt64, original: [HIDKeyMappingPair])] = []
        var alreadyBlockedCount = 0
        lock.withLock {
            for svc in services {
                if savedMappings[svc.registryID] != nil {
                    alreadyBlockedCount += 1
                } else {
                    let original = Self.isBlockMapping(svc.existingMapping) ? [] : svc.existingMapping
                    savedMappings[svc.registryID] = original
                    newlyAdded.append((svc.registryID, original))
                }
            }
        }

        // Persist the backup file *before* mutating any new HID service so crash recovery
        // always knows what to restore even on an immediate SIGKILL.
        if !newlyAdded.isEmpty {
            persistBackup()
        }

        var appliedNew = 0
        var failedNewIDs: [UInt64] = []
        for item in newlyAdded {
            if driver.setUserKeyMapping(Self.blockedMappings, for: item.registryID) {
                appliedNew += 1
            } else {
                failedNewIDs.append(item.registryID)
            }
        }

        if !failedNewIDs.isEmpty {
            lock.withLock {
                for id in failedNewIDs {
                    savedMappings.removeValue(forKey: id)
                }
            }
            persistBackup()
        }

        let active = (alreadyBlockedCount + appliedNew) > 0
        lock.withLock { _isBlocking = active }
        if !newlyAdded.isEmpty || !active {
            HostLog.write("hid keyboard blocker sync: existing=\(alreadyBlockedCount) applied=\(appliedNew) failed=\(failedNewIDs.count) active=\(active)")
        }
        return active
    }

    /// Restores all backed-up keyboard services to their original `UserKeyMapping`.
    func unblockAll() {
        let toRestore: [UInt64: [HIDKeyMappingPair]] = lock.withLock {
            defer {
                savedMappings.removeAll()
                _isBlocking = false
            }
            return savedMappings
        }

        guard !toRestore.isEmpty else {
            removeBackupFile()
            return
        }

        for (registryID, original) in toRestore {
            _ = driver.setUserKeyMapping(original, for: registryID)
        }
        removeBackupFile()
        HostLog.write("hid keyboard blocker restored \(toRestore.count) keyboard service(s)")
    }

    /// Restores any leftover `UserKeyMapping` backup left behind by an abnormal exit
    /// (called both by the crash supervisor on parent exit and on host startup).
    static func restoreFromBackupIfPresent(driver: HIDKeyboardSystemDriver = SystemHIDKeyboardDriver(),
                                           backupURL: URL? = defaultBackupURL()) {
        guard let backupURL,
              FileManager.default.fileExists(atPath: backupURL.path) else {
            return
        }
        let raw: [String: [HIDKeyMappingPair]]
        if let data = try? Data(contentsOf: backupURL),
           let decoded = try? JSONDecoder().decode([String: [HIDKeyMappingPair]].self, from: data) {
            raw = decoded
        } else {
            raw = [:]
        }

        let services = driver.keyboardServices()
        let attachedIDs = Set(services.map(\.registryID))
        var restoredIDs = Set<UInt64>()
        for (idStr, original) in raw {
            guard let registryID = UInt64(idStr), attachedIDs.contains(registryID) else { continue }
            _ = driver.setUserKeyMapping(original, for: registryID)
            restoredIDs.insert(registryID)
        }
        // Also clear any attached keyboard that still carries our block table in case
        // its registry ID wasn't in the backup file.
        for svc in services where !restoredIDs.contains(svc.registryID) && isBlockMapping(svc.existingMapping) {
            _ = driver.setUserKeyMapping([], for: svc.registryID)
        }
        try? FileManager.default.removeItem(at: backupURL)
    }

    private func persistBackup() {
        guard let backupURL else { return }
        let snapshot: [String: [HIDKeyMappingPair]] = lock.withLock {
            var dict: [String: [HIDKeyMappingPair]] = [:]
            for (id, mapping) in savedMappings {
                dict[String(id)] = mapping
            }
            return dict
        }
        if snapshot.isEmpty {
            removeBackupFile()
            return
        }
        do {
            try FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: backupURL, options: .atomic)
        } catch {
            HostLog.write("hid keyboard blocker failed to save backup: \(error.localizedDescription)")
        }
    }

    private func removeBackupFile() {
        guard let backupURL else { return }
        try? FileManager.default.removeItem(at: backupURL)
    }
}
