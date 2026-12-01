// FineTune/Audio/DDC/DDCController.swift
// High-level DDC display enumeration, CoreAudio matching, and volume control

#if !APP_STORE

import AppKit
import AudioToolbox
import IOKit
import os

@Observable
@MainActor
final class DDCController {
    /// Set of CoreAudio AudioDeviceIDs that are backed by DDC volume control
    private(set) var ddcBackedDevices: Set<AudioDeviceID> = []

    /// Cached DDC volumes for each backed device (0-100)
    private(set) var cachedVolumes: [AudioDeviceID: Int] = [:]

    private var services: [AudioDeviceID: DDCService] = [:]
    private var deviceUIDs: [AudioDeviceID: String] = [:]  // For persistence keying
    private var debounceTimers: [AudioDeviceID: DispatchWorkItem] = [:]
    private var probeWorkItem: DispatchWorkItem?
    private var displayChangeObserver: NSObjectProtocol?

    /// Shared with every DDCService; flipping it stops all I2C traffic immediately.
    private var abortFlag = DDCAbortFlag()
    /// Bumped on every probe/stop so stale probe results are dropped.
    private var probeGeneration = 0
    private var probeInFlight = false
    /// Last time we put traffic on the I2C bus (probe or volume write).
    private var lastI2CActivity: Date?
    /// External display count seen at the previous screen-change notification.
    private var lastExternalDisplayCount = 0
    private var isRunning = false

    /// Delay before the first probe after launch. At login the display link
    /// (especially through a USB-C → HDMI dongle) may still be training; touching
    /// the DDC bus during that window can prevent the monitor from being detected.
    private let initialProbeDelay: TimeInterval = 10.0
    /// Debounce after a display configuration change before re-probing.
    private let reprobeDelay: TimeInterval = 5.0
    /// If an external display disappears within this window after DDC traffic,
    /// we assume the traffic caused it and disable DDC (circuit breaker).
    private let tripWindow: TimeInterval = 15.0

    private let ddcQueue = DispatchQueue(label: "com.finetune.ddc", qos: .utility)
    private let settingsManager: SettingsManager
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "DDCController")

    /// Callback when DDC probe completes (triggers device list refresh)
    var onProbeCompleted: (() -> Void)?

    /// EDID identifiers read directly from a monitor over I2C.
    private struct DisplayEDID: Sendable {
        let vendorID: UInt32
        let productID: UInt32
        let serialNumber: UInt32
    }

    init(settingsManager: SettingsManager) {
        self.settingsManager = settingsManager
    }

    // MARK: - Lifecycle

    func start() {
        guard settingsManager.appSettings.ddcEnabled else {
            logger.info("DDC disabled in settings; not probing displays")
            return
        }
        guard !isRunning else { return }
        isRunning = true
        lastExternalDisplayCount = Self.externalDisplayCount()
        setupDisplayChangeObserver()
        scheduleProbe(after: initialProbeDelay)
    }

    func stop() {
        isRunning = false
        abortFlag.set(true)
        probeGeneration += 1
        probeInFlight = false
        if let obs = displayChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            displayChangeObserver = nil
        }
        probeWorkItem?.cancel()
        probeWorkItem = nil
        for (_, item) in debounceTimers { item.cancel() }
        debounceTimers.removeAll()
    }

    /// Enables/disables DDC at runtime (Settings toggle). Disabling stops all
    /// I2C traffic and hands DDC-backed devices back to the other volume backends.
    func setEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
            let hadDevices = !ddcBackedDevices.isEmpty
            services = [:]
            deviceUIDs = [:]
            ddcBackedDevices = []
            cachedVolumes = [:]
            if hadDevices { onProbeCompleted?() }
        }
    }

    /// Circuit breaker: DDC traffic appears to have dropped an external display.
    /// Persistently disables DDC so the app stops breaking the display link.
    private func tripCircuitBreaker() {
        logger.error("External display disconnected right after DDC/I2C traffic — disabling DDC to protect the display link (re-enable in Settings → Audio)")
        var newSettings = settingsManager.appSettings
        newSettings.ddcEnabled = false
        settingsManager.appSettings = newSettings
        settingsManager.flushSync()
        setEnabled(false)
    }

    // MARK: - Public API

    /// Whether this CoreAudio device has DDC volume control.
    func isDDCBacked(_ deviceID: AudioDeviceID) -> Bool {
        ddcBackedDevices.contains(deviceID)
    }

    /// Gets the cached DDC volume for a device (0-100), or nil if not DDC-backed.
    func getVolume(for deviceID: AudioDeviceID) -> Int? {
        cachedVolumes[deviceID]
    }

    /// Sets the DDC volume for a device (0-100). Debounced to avoid I2C bus spam.
    func setVolume(for deviceID: AudioDeviceID, to volume: Int) {
        let clamped = max(0, min(100, volume))
        cachedVolumes[deviceID] = clamped

        // Persist
        if let uid = deviceUIDs[deviceID] {
            settingsManager.setDDCVolume(for: uid, to: clamped)
        }

        // Keep the work item @Sendable and avoid `self`; otherwise it inherits
        // @MainActor isolation here and traps when run on `ddcQueue`.
        debounceTimers[deviceID]?.cancel()
        guard let service = services[deviceID], isRunning else { return }
        lastI2CActivity = Date()
        let logger = self.logger
        let item = DispatchWorkItem { @Sendable in
            do {
                try service.setAudioVolume(clamped)
            } catch {
                logger.error("DDC write failed for device \(deviceID): \(error)")
            }
        }
        debounceTimers[deviceID] = item
        ddcQueue.asyncAfter(deadline: .now() + .milliseconds(100), execute: item)
    }

    /// Software mute: saves current volume, sets to 0.
    func mute(for deviceID: AudioDeviceID) {
        guard let uid = deviceUIDs[deviceID] else { return }
        let currentVolume = cachedVolumes[deviceID] ?? 50
        if currentVolume > 0 {
            settingsManager.setDDCSavedVolume(for: uid, to: currentVolume)
        }
        settingsManager.setDDCMuteState(for: uid, to: true)
        // Flush immediately so pre-mute volume survives a crash
        settingsManager.flushSync()
        setVolume(for: deviceID, to: 0)
    }

    /// Software unmute: restores saved volume.
    func unmute(for deviceID: AudioDeviceID) {
        guard let uid = deviceUIDs[deviceID] else { return }
        let savedVolume = settingsManager.getDDCSavedVolume(for: uid) ?? 50
        settingsManager.setDDCMuteState(for: uid, to: false)
        setVolume(for: deviceID, to: savedVolume)
    }

    /// Returns software mute state.
    func isMuted(for deviceID: AudioDeviceID) -> Bool {
        guard let uid = deviceUIDs[deviceID] else { return false }
        return settingsManager.getDDCMuteState(for: uid)
    }

    // MARK: - Display Probing

    /// Called on the main actor when a probe finishes. Returns false if the probe
    /// was superseded (re-probe, display change or DDC disabled) and must be dropped.
    private func acceptProbeResult(_ generation: Int) -> Bool {
        guard generation == probeGeneration, isRunning else { return false }
        probeInFlight = false
        lastI2CActivity = Date()
        return true
    }

    private func scheduleProbe(after delay: TimeInterval) {
        probeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.probe()
            }
        }
        probeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Probes for DDC-capable displays on a background queue, then matches to CoreAudio devices.
    private func probe() {
        guard isRunning else { return }
        // Cancel pending debounced DDC writes — services will be replaced by re-probe
        for (_, item) in debounceTimers { item.cancel() }
        debounceTimers.removeAll()

        probeGeneration += 1
        let generation = probeGeneration
        probeInFlight = true
        lastI2CActivity = Date()
        // Each probe gets its own abort flag so aborting one never leaks into the next.
        self.abortFlag.set(true)
        let abortFlag = DDCAbortFlag()
        self.abortFlag = abortFlag

        // TODO(Swift 6): This closure captures @MainActor self and runs on ddcQueue.
        // Currently safe because accessed properties are nonisolated or dispatched
        // to @MainActor via Task { @MainActor in }.
        let logger = self.logger
        ddcQueue.async { [weak self, logger] in
            guard let self else { return }

            // 1. Discover all DCPAVServiceProxy entries and create DDC services
            let discovered = DDCService.discoverServices(abortFlag: abortFlag)
            logger.info("DDC probe: found \(discovered.count) DCPAVServiceProxy entries")
            guard !discovered.isEmpty else {
                Task { @MainActor [weak self] in
                    guard let self, self.acceptProbeResult(generation) else { return }
                    self.ddcBackedDevices = []
                    self.services = [:]
                    self.onProbeCompleted?()
                }
                return
            }

            // 1b. Gate: only touch the I2C bus if some CoreAudio output could be a
            //     display speaker. Monitors without speakers never need DDC, and every
            //     I2C transaction is a chance to upset a flaky USB-C/HDMI converter.
            let coreAudioDevices = self.getCoreAudioOutputDevices()
            let displayTransports: Set<TransportType> = [.hdmi, .displayPort, .thunderbolt]
            let names = discovered.map { Self.getDisplayName(for: $0.entry) }
            let hasCandidate = coreAudioDevices.contains { ca in
                displayTransports.contains(ca.transport) || names.contains { Self.namesMatch(ca.name, $0) }
            }
            guard hasCandidate else {
                logger.info("DDC probe: no display audio output present; skipping I2C probe")
                for item in discovered { IOObjectRelease(item.entry) }
                Task { @MainActor [weak self] in
                    guard let self, self.acceptProbeResult(generation) else { return }
                    self.ddcBackedDevices = []
                    self.services = [:]
                    self.onProbeCompleted?()
                }
                return
            }

            // 2. Probe each service for audio volume support (VCP 0x62)
            //    Read EDID via I2C (address 0x50) directly from each monitor.
            //    The IORegistry parent walk from DCPAVServiceProxy does NOT work on Apple
            //    Silicon: IODisplay nodes are siblings of DCPAVServiceProxy, not ancestors,
            //    so getDisplayName/getDisplayEDID via IORegistry return "External Display"/nil
            //    for both entries, making name matching and IOKit-EDID matching fail.
            //    I2C EDID reads from the same physical bus as DDC commands, guaranteeing
            //    the EDID belongs to the exact monitor this DDCService controls.
            //    The audio volume read doubles as the capability check, and the EDID
            //    (a 128-byte I2C read) is only fetched lazily if name matching fails.
            var audioCapable: [(entry: io_service_t, service: DDCService, displayName: String, volume: Int)] = []
            for (index, (entry, service)) in discovered.enumerated() {
                let name = names[index]
                if !abortFlag.isAborted, let vol = try? service.getAudioVolume() {
                    audioCapable.append((entry: entry, service: service, displayName: name, volume: vol.current))
                    logger.info("DDC audio-capable display: '\(name)'")
                } else {
                    logger.info("DDC probe: '\(name)' does not support VCP 0x62")
                    IOObjectRelease(entry)
                }
            }

            guard !audioCapable.isEmpty, !abortFlag.isAborted else {
                logger.info("DDC probe: no audio-capable displays found")
                for item in audioCapable { IOObjectRelease(item.entry) }
                Task { @MainActor [weak self] in
                    guard let self, self.acceptProbeResult(generation) else { return }
                    self.ddcBackedDevices = []
                    self.services = [:]
                    self.onProbeCompleted?()
                }
                return
            }

            // 3. CoreAudio output devices (candidates for DDC matching) were fetched above
            for ca in coreAudioDevices {
                logger.info("DDC probe: CoreAudio candidate: '\(ca.name)' (uid: \(ca.uid))")
            }

            // 4. Match DDC displays to CoreAudio devices
            var matched: [AudioDeviceID: DDCService] = [:]
            var matchedUIDs: [AudioDeviceID: String] = [:]
            var volumes: [AudioDeviceID: Int] = [:]
            var matchedDDCIndices = Set<Int>()

            // 4a. First pass: match by display name (fuzzy: case-insensitive, trimmed, substring)
            for caDevice in coreAudioDevices {
                for (i, ddcDisplay) in audioCapable.enumerated() where !matchedDDCIndices.contains(i) {
                    if Self.namesMatch(caDevice.name, ddcDisplay.displayName) {
                        matched[caDevice.id] = ddcDisplay.service
                        matchedUIDs[caDevice.id] = caDevice.uid
                        matchedDDCIndices.insert(i)
                        volumes[caDevice.id] = ddcDisplay.volume

                        logger.info("Matched CoreAudio '\(caDevice.name)' → DDC '\(ddcDisplay.displayName)' (by name)")
                        break
                    }
                }
            }

            // 4b. Second pass: match by I2C EDID vendor+product prefix embedded in the CoreAudio UID.
            //     On Apple Silicon, CoreAudio UIDs for HDMI/DP monitors encode the EDID vendor and
            //     product IDs as the first 8 hex characters: "{vendor:04x}{product:04x}-..."
            //     Example: "1E6D5077-0000-0000-071F-..." → vendor=0x1E6D, product=0x5077.
            //     Reading the same values from the monitor via I2C gives a guaranteed 1:1 mapping.
            for (i, ddcDisplay) in audioCapable.enumerated() where !matchedDDCIndices.contains(i) {
                guard !abortFlag.isAborted, let raw = ddcDisplay.service.readEDID() else { continue }
                let edid = DisplayEDID(vendorID: raw.vendorID, productID: raw.productID, serialNumber: raw.serialNumber)

                for caDevice in coreAudioDevices where !matched.keys.contains(caDevice.id) {
                    if Self.edidMatchesUID(edid, uid: caDevice.uid) {
                        matched[caDevice.id] = ddcDisplay.service
                        matchedUIDs[caDevice.id] = caDevice.uid
                        matchedDDCIndices.insert(i)
                        volumes[caDevice.id] = ddcDisplay.volume

                        logger.info("Matched CoreAudio '\(caDevice.name)' → DDC '\(ddcDisplay.displayName)' (by I2C EDID uid prefix v\(edid.vendorID) p\(edid.productID))")
                        break
                    }
                }
            }

            // 4c. Third pass: transport fallback for any remaining unmatched entries
            //     (HDMI, DisplayPort, Thunderbolt — these are monitor connections)
            let unmatchedDisplayDevices = coreAudioDevices.filter { ca in
                !matched.keys.contains(ca.id) && displayTransports.contains(ca.transport)
            }
            let unmatchedDDC = audioCapable.enumerated().filter { !matchedDDCIndices.contains($0.offset) }

            for (i, ddcDisplay) in unmatchedDDC {
                for caDevice in unmatchedDisplayDevices where !matched.keys.contains(caDevice.id) {
                    matched[caDevice.id] = ddcDisplay.service
                    matchedUIDs[caDevice.id] = caDevice.uid
                    matchedDDCIndices.insert(i)
                    volumes[caDevice.id] = ddcDisplay.volume

                    logger.info("Matched CoreAudio '\(caDevice.name)' → DDC '\(ddcDisplay.displayName)' (by transport fallback: \(caDevice.transport))")
                    break
                }
            }

            // Release IOKit entries
            for item in audioCapable {
                IOObjectRelease(item.entry)
            }

            // 5. Publish results on main thread
            let matchedSnapshot = matched
            let matchedUIDsSnapshot = matchedUIDs
            let volumesSnapshot = volumes
            Task { @MainActor [weak self] in
                guard let self, self.acceptProbeResult(generation) else { return }
                self.services = matchedSnapshot
                self.deviceUIDs = matchedUIDsSnapshot
                self.ddcBackedDevices = Set(matchedSnapshot.keys)

                // Use persisted volumes if available, otherwise use read values
                for (deviceID, uid) in matchedUIDsSnapshot {
                    if let savedVolume = self.settingsManager.getDDCVolume(for: uid) {
                        self.cachedVolumes[deviceID] = savedVolume
                        // Restore saved volume to the display (skip if it already matches)
                        if volumesSnapshot[deviceID] != savedVolume, let service = matchedSnapshot[deviceID] {
                            self.lastI2CActivity = Date()
                            self.ddcQueue.async {
                                try? service.setAudioVolume(savedVolume)
                            }
                        }
                    } else if let readVolume = volumesSnapshot[deviceID] {
                        self.cachedVolumes[deviceID] = readVolume
                    }
                }

                self.logger.info("DDC probe complete: \(matchedSnapshot.count) display(s) matched")
                self.onProbeCompleted?()
            }
        }
    }

    // MARK: - CoreAudio Device Discovery

    private struct CoreAudioDeviceInfo: Sendable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let transport: TransportType
    }

    /// Gets all CoreAudio output devices as candidates for DDC matching.
    /// Includes devices both with and without CoreAudio volume control,
    /// since some monitors report having volume control that doesn't actually work.
    private nonisolated func getCoreAudioOutputDevices() -> [CoreAudioDeviceInfo] {
        guard let deviceIDs = try? AudioObjectID.readDeviceList() else { return [] }

        var results: [CoreAudioDeviceInfo] = []
        for deviceID in deviceIDs {
            guard !deviceID.isAggregateDevice(),
                  !deviceID.isVirtualDevice(),
                  deviceID.hasOutputStreams() else { continue }

            guard let uid = try? deviceID.readDeviceUID(),
                  let name = try? deviceID.readDeviceName() else { continue }

            results.append(CoreAudioDeviceInfo(id: deviceID, uid: uid, name: name, transport: deviceID.readTransportType()))
        }
        return results
    }

    // MARK: - Matching Helpers

    /// Returns true if the EDID vendor+product IDs match the prefix encoded in a CoreAudio UID.
    /// On Apple Silicon, HDMI/DP UIDs have the format "{vendor:04x}{product:04x}-..." (case-insensitive).
    /// The vendor (bytes 8-9) is big-endian in EDID and matches directly.
    /// The product (bytes 10-11) is little-endian in EDID but the UID encodes the raw bytes
    /// big-endian ({byte10:02x}{byte11:02x}), so we swap before comparing.
    private nonisolated static func edidMatchesUID(_ edid: DisplayEDID, uid: String) -> Bool {
        let productSwapped = ((edid.productID & 0xFF) << 8) | ((edid.productID >> 8) & 0xFF)
        let prefix = String(format: "%04x%04x", edid.vendorID, productSwapped)
        return uid.lowercased().hasPrefix(prefix)
    }

    /// Fuzzy name matching: case-insensitive, trimmed, with substring fallback.
    /// CoreAudio device names and IOKit display names both come from EDID but may
    /// differ in casing, whitespace, or truncation.
    private nonisolated static func namesMatch(_ a: String, _ b: String) -> Bool {
        let normA = a.trimmingCharacters(in: .whitespaces).lowercased()
        let normB = b.trimmingCharacters(in: .whitespaces).lowercased()
        if normA == normB { return true }
        // Substring fallback: one contains the other
        if normA.contains(normB) || normB.contains(normA) { return true }
        return false
    }

    // MARK: - Display Name from IOKit

    /// Gets the display product name from the IORegistry entry or its parent framebuffer.
    private nonisolated static func getDisplayName(for entry: io_service_t) -> String {
        // Walk up to find a parent with display info
        var current = entry
        IOObjectRetain(current)

        // Try up to 10 levels of parents to find display info
        // `needsRelease` tracks whether `current` holds an unreleased io_service_t
        var needsRelease = true
        for _ in 0..<10 {
            if let name = displayNameFromEntry(current) {
                IOObjectRelease(current)
                return name
            }

            var next: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &next)
            IOObjectRelease(current)
            guard kr == kIOReturnSuccess else {
                needsRelease = false  // `current` was already released above
                break
            }
            current = next
        }

        // Release the final `current` if the loop exhausted all 10 levels
        if needsRelease {
            IOObjectRelease(current)
        }

        // No display name found in registry hierarchy
        return "External Display"
    }

    private nonisolated static func displayNameFromEntry(_ entry: io_service_t) -> String? {
        guard let info = IODisplayCreateInfoDictionary(entry, IOOptionBits(kIODisplayOnlyPreferredName))?.takeRetainedValue() as? [String: Any],
              let names = info[kDisplayProductName] as? [String: String],
              let name = names.values.first else {
            return nil
        }
        return name
    }

    // MARK: - Display Change Observer

    private func setupDisplayChangeObserver() {
        displayChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDisplayConfigurationChange()
            }
        }
    }

    private func handleDisplayConfigurationChange() {
        guard isRunning else { return }
        let count = Self.externalDisplayCount()
        let previous = lastExternalDisplayCount
        lastExternalDisplayCount = count

        let recentTraffic = probeInFlight
            || (lastI2CActivity.map { Date().timeIntervalSince($0) < tripWindow } ?? false)
        if count < previous && recentTraffic {
            tripCircuitBreaker()
            return
        }

        logger.debug("Display configuration changed, re-probing DDC (after delay)")
        // Stop any in-flight probe from touching a bus that is being reconfigured.
        abortFlag.set(true)
        probeGeneration += 1
        probeInFlight = false
        scheduleProbe(after: reprobeDelay)
    }

    /// Number of online non-built-in displays.
    private static func externalDisplayCount() -> Int {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return 0 }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return 0 }
        return ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }.count
    }
}

#endif
