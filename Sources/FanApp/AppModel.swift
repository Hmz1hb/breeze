import AppKit
import CHardware
import FanCore
import Foundation
import Observation
import ServiceManagement
import WidgetKit
import os

private let logger = Logger(subsystem: "local.breeze.fancontrol", category: "control")

@MainActor @Observable
final class AppModel {
    var snapshot: Snapshot?
    var systemStats: SystemStats?
    var readError: String?
    var message: String?
    var controllerMessage = "macOS manages cooling."
    var enabled = false {
        didSet {
            // App Nap would delay heartbeats past the helper's six-second limit.
            if enabled, controlActivity == nil {
                controlActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                       reason: "Controlling the fans")
            } else if !enabled, let activity = controlActivity {
                ProcessInfo.processInfo.endActivity(activity)
                controlActivity = nil
            }
        }
    }
    var busy = false
    var manual = false
    var appliedPercent: Double?
    var activeMode: CoolingMode = .automatic
    var boosted = false
    var sleeping = false
    var configuration: CoolingConfiguration
    var resumeOnWake: Bool { didSet { preferences.set(resumeOnWake, forKey: "resumeOnWake") } }
    var applyAtLaunch: Bool { didSet { preferences.set(applyAtLaunch, forKey: "applyAtLaunch") } }
    var loginEnabled = SMAppService.mainApp.status == .enabled
    var helperStatus = HelperService.service.status
    var history: [Sample] = []
    var historySeconds = 300
    var savedProfiles: [SavedCoolingProfile]
    var boostEndsAt: Date?
    var page = Page.overview
    var charge: ChargeConfiguration {
        didSet {
            // Top up is a one-time request; never restart it on the next launch.
            var saved = charge
            saved.topUp = nil
            if let data = try? JSONEncoder().encode(saved) { preferences.set(data, forKey: "chargeConfiguration") }
        }
    }
    var chargeStatus: String?
    /// Helper's reason the MagSafe light override isn't applied.
    var magSafeStatus: String?
    var chargingPaused = false
    var automationEnabled: Bool {
        didSet {
            preferences.set(automationEnabled, forKey: "automationEnabled")
            if !automationEnabled { Task { await leaveAutomation() } }
        }
    }
    var automationRules: [AutomationRule] {
        didSet { if let data = try? JSONEncoder().encode(automationRules) { preferences.set(data, forKey: "automationRules") } }
    }
    private(set) var activeAutomationRule: UUID?
    var automationStatus: String?
    var widgetPreferences: WidgetPreferences {
        didSet {
            if let data = try? JSONEncoder().encode(widgetPreferences) {
                preferences.set(data, forKey: "menuWidget")
            }
        }
    }
    var widgetObservers = 0
    let widgetActivity = ActivityModel()
    let widgetStorage = StorageMonitor()
    let menuBarReadings = MenuBarReadings()
    let storage = StorageModel()
    let network = NetworkModel()
    let activity = ActivityModel()
    let macInfo = MacInfoModel()
    let battery = BatteryModel()
    let deviceBatteries = DeviceBatteryModel()
    let alerts: AlertCenter
    let checkup = CheckupModel()
    private let monitor = Monitor()
    private let session: any CoolingSession
    private let preferences: UserDefaults
    private var loop: Task<Void, Never>?
    private var widgetLoop: Task<Void, Never>?
    private var widgetStorageLoop: Task<Void, Never>?
    private var menuBarReadingsLoop: Task<Void, Never>?
    private var devicesLoop: Task<Void, Never>?
    private var appTrafficLoop: Task<Void, Never>?
    private var ticks = 0
    private var observers: [NSObjectProtocol] = []
    private var controlActivity: (any NSObjectProtocol)?
    /// The profile that should be running, kept through lost connections so it can be reapplied.
    private var wantedConfiguration: CoolingConfiguration?
    /// Whether the helper last confirmed it is running a profile.
    private var controlHeld = false
    private var nextRecovery = Date.distantPast
    private var recoveryDelay = 2.0
    enum Page: String, CaseIterable {
        case overview = "Overview", checkup = "Checkup", cooling = "Cooling", statistics = "Statistics", battery = "Battery", storage = "Storage", network = "Network", mac = "This Mac", settings = "Settings"
        var symbol: String {
            switch self {
            case .overview: "square.grid.2x2"
            case .checkup: "stethoscope"
            case .cooling: "fanblades"
            case .statistics: "waveform.path.ecg"
            case .battery: "battery.100percent"
            case .storage: "internaldrive"
            case .network: "network"
            case .mac: "desktopcomputer"
            case .settings: "gearshape"
            }
        }
    }
    struct Sample: Identifiable {
        let id = UUID()
        let date: Date
        let temperature: Double
        let rpm: Double
        let cpu: Double?
    }

    init(defaults: UserDefaults = .standard, session: any CoolingSession = ControlSession()) {
        preferences = defaults
        widgetPreferences = WidgetPreferences.load(from: defaults.data(forKey: "menuWidget"))
        self.session = session
        if let data = defaults.data(forKey: "coolingProfile"),
           let saved = try? JSONDecoder().decode(CoolingConfiguration.self, from: data),
           (try? saved.validate()) != nil {
            configuration = saved
        } else { configuration = CoolingConfiguration() }
        resumeOnWake = defaults.object(forKey: "resumeOnWake") as? Bool ?? true
        applyAtLaunch = defaults.bool(forKey: "applyAtLaunch")
        savedProfiles = SavedCoolingProfile.load(from: defaults.data(forKey: "savedCoolingProfiles"))
        if let data = defaults.data(forKey: "chargeConfiguration"),
           let saved = try? JSONDecoder().decode(ChargeConfiguration.self, from: data), (try? saved.validate()) != nil {
            charge = saved
        } else { charge = ChargeConfiguration() }
        automationEnabled = defaults.bool(forKey: "automationEnabled")
        automationRules = AutomationRule.load(from: defaults.data(forKey: "automationRules"))
        alerts = AlertCenter(defaults: defaults)
    }
    var visibleHistory: [Sample] {
        // Compare seconds directly: the 27.2 SDK's back-deployed Date >= / <=
        // entry points can resolve to null on early macOS 27.2 runtimes.
        let cutoff = Date().timeIntervalSinceReferenceDate - Double(historySeconds)
        return history.filter { $0.date.timeIntervalSinceReferenceDate >= cutoff }
    }
    /// At most about 150 points for a chart, keeping the highest reading of each fixed time slot
    /// so spikes survive and drawn points don't shift as new samples arrive.
    static func thinned(_ samples: [Sample], by value: KeyPath<Sample, Double>) -> [Sample] {
        guard let first = samples.first, let last = samples.last else { return samples }
        let span = last.date.timeIntervalSince(first.date)
        let slot: Double = span > 330 ? 5 : span > 150 ? 3 : 1
        guard slot > 1 else { return samples }
        var result: [Sample] = [], current: Double?
        for sample in samples {
            let index = (sample.date.timeIntervalSinceReferenceDate / slot).rounded(.down)
            if index != current { result.append(sample); current = index }
            else if let kept = result.last, sample[keyPath: value] > kept[keyPath: value] { result[result.count - 1] = sample }
        }
        return result
    }
    var boostRemaining: String? {
        guard let boostEndsAt else { return nil }
        let seconds = max(0, Int(ceil(boostEndsAt.timeIntervalSinceNow)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    func stage(_ preset: CoolingPreset) {
        configuration = preset.configuration(boostTemperature: configuration.boostTemperature)
    }
    @discardableResult func saveProfile(named name: String) -> Bool {
        do {
            let profile = try SavedCoolingProfile(name: name, configuration: configuration)
            guard savedProfiles.count < 24 else { throw FanError("You can save up to 24 profiles. Remove one to make room.") }
            guard !savedProfiles.contains(where: { $0.name.localizedCaseInsensitiveCompare(profile.name) == .orderedSame }) else {
                throw FanError("A profile with that name already exists. Choose another name.")
            }
            savedProfiles.append(profile)
            persistProfiles()
            message = nil
            return true
        } catch { message = error.localizedDescription; return false }
    }
    func deleteProfile(_ id: UUID) {
        savedProfiles.removeAll { $0.id == id }
        persistProfiles()
    }
    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(savedProfiles) { preferences.set(data, forKey: "savedCoolingProfiles") }
    }
    var rpmLabel: String {
        guard let fans = snapshot?.fans, !fans.isEmpty else { return "—" }
        return "\(Int(fans.map(\.current).max() ?? 0))"
    }
    var statusTitle: String {
        guard let snapshot else { return "Waiting for sensors" }
        if snapshot.fans.isEmpty { return "Passively cooled" }
        if sleeping { return "Sleeping" }
        if !enabled && snapshot.fans.contains(where: \.isManual) { return "External manual control" }
        if boosted { return "Heat boost · 100%" }
        if let appliedPercent, manual {
            if appliedPercent >= 99 { return "Maximum cooling" }
            return "\(activeMode.title) · \(Int(appliedPercent))%"
        }
        return "System cooling"
    }
    /// The title without its live percentage, so only a change of state animates.
    var statusTitleKey: String { statusTitle.filter { !$0.isNumber } }
    var statusDetail: String {
        if !enabled && snapshot?.fans.contains(where: \.isManual) == true { return "Another session is setting fan targets" }
        if snapshot == nil { return "Waiting for a live hardware reading" }
        return controllerMessage
    }
    func start() {
        guard loop == nil else { return }
        activity.connectHelper = { [weak self] in Task { await self?.enable() } }
        Task { [macInfo] in await macInfo.refresh() }
        widgetStorageLoop = Task { [weak self, widgetStorage] in
            await widgetStorage.run(when: { [weak self] in
                guard let self, !self.sleeping else { return false }
                return self.widgetPreferences.needsStorageInMenuBar ||
                    (self.widgetObservers > 0 && self.widgetPreferences.needsStorageInPopover)
            })
        }
        menuBarReadingsLoop = Task { [weak self, menuBarReadings] in
            await menuBarReadings.run(network: { [weak self] in
                guard let self, !self.sleeping else { return false }
                return self.widgetPreferences.needsNetworkInMenuBar
            }, battery: { [weak self] in
                guard let self, !self.sleeping else { return false }
                return self.widgetPreferences.needsBatteryInMenuBar
            })
        }
        widgetLoop = Task { [weak self, widgetActivity] in
            await widgetActivity.run(when: { [weak self] in
                guard let self, !self.sleeping else { return false }
                return self.widgetPreferences.needsActivityInMenuBar ||
                    (self.widgetObservers > 0 && self.widgetPreferences.needsActivityInPopover)
            }, includeProcesses: { [weak self] in
                guard let self else { return false }
                return self.widgetObservers > 0 && self.widgetPreferences.sections.contains(.processes)
            })
        }
        devicesLoop = Task { [weak self, deviceBatteries] in
            await deviceBatteries.run(when: { [weak self] in
                guard let self, !self.sleeping else { return false }
                return self.page == .battery || (self.widgetObservers > 0 && self.widgetPreferences.sections.contains(.devices))
            }, announce: { [weak self] in self?.page != .battery })
        }
        // Per-app totals cover the whole session, not just the time the Network page is open.
        appTrafficLoop = Task { [network] in await network.monitorApps() }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.willSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.didWake() }
        })
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                helperStatus = HelperService.service.status
                if !sleeping {
                    do {
                        let reading = try await monitor.read()
                        snapshot = reading.snapshot; systemStats = reading.stats; readError = nil
                        if let t = reading.snapshot.hottest {
                            history.append(Sample(date: Date(), temperature: t,
                                                  rpm: reading.snapshot.fans.map(\.current).max() ?? 0,
                                                  cpu: reading.stats?.cpuPercent))
                            let cutoff = Date().addingTimeInterval(-600)
                            history.removeAll { $0.date < cutoff }
                        }
                    } catch { readError = error.localizedDescription; snapshot = nil }
                    await finishExpiredBoost()
                    await keepControl()
                    ticks += 1
                    if ticks % 3 == 0 { await evaluateAutomation() }
                    if ticks % 60 == 1 { await publishWidgetSnapshot() }
                    await alerts.evaluate(hottest: snapshot?.hottest)
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        if applyAtLaunch { Task { await apply() } }
        else if charge.needsHelper { Task { await applyCharge() } }
    }
    func enable() async {
        guard !busy else { return }
        busy = true; message = nil
        defer { busy = false }
        do { try await connect() }
        catch { message = error.localizedDescription }
    }
    private func connect() async throws {
        do { try HelperService.prepare() }
        catch {
            helperStatus = HelperService.service.status
            page = .settings
            throw error
        }
        helperStatus = HelperService.service.status
        let reply = try await session.enable()
        enabled = true
        consume(reply)
        // Each new helper session starts with charging under macOS control.
        if charge.needsHelper { consume(try await session.request(Command(.charge, charge: charge))) }
    }
    /// Charge to 100% once, then return to the limit when unplugged.
    func topUp(_ on: Bool) async {
        charge.topUp = on ? true : nil
        if on { charge.discharge = nil }
        await applyCharge()
    }
    /// Starts, updates or stops the helper's charge limiter. Connecting is needed only to turn it on.
    func applyCharge() async {
        guard !busy else { return }
        busy = true; message = nil
        defer { busy = false }
        do {
            try charge.validate()
            if !enabled {
                guard charge.needsHelper else { chargeStatus = nil; chargingPaused = false; return }
                try await connect() // connect() sends the charge configuration.
                return
            }
            consume(try await session.request(Command(.charge, charge: charge)))
        } catch { message = error.localizedDescription }
    }
    func apply() async {
        if await applyConfiguration(configuration, persist: true) { boostEndsAt = nil }
    }
    @discardableResult private func applyConfiguration(_ requested: CoolingConfiguration, persist: Bool) async -> Bool {
        guard !busy else { return false }
        busy = true; message = nil
        defer { busy = false }
        do {
            // Returning control to macOS must work even while the editor has invalid draft values.
            var profile = requested.mode == .automatic ? CoolingConfiguration() : requested
            profile.mode = requested.mode
            profile.manualPercent = profile.manualPercent.rounded()
            profile.targetTemperature = profile.targetTemperature.rounded()
            try profile.validate()
            wantedConfiguration = profile
            if !enabled { try await connect() }
            let reply = try await session.request(Command(.configure, configuration: profile))
            consume(reply)
            if reply.ok, persist, let data = try? JSONEncoder().encode(profile) { preferences.set(data, forKey: "coolingProfile") }
            return reply.ok
        } catch { message = error.localizedDescription; return false }
    }
    func startTimedBoost(minutes: Int) async {
        guard [1, 5, 10, 15, 30].contains(minutes) else { return }
        var profile = configuration
        profile.mode = .manual
        profile.manualPercent = 100
        let previous = wantedConfiguration
        if await applyConfiguration(profile, persist: false) {
            boostEndsAt = Date().addingTimeInterval(Double(minutes * 60))
        } else { wantedConfiguration = previous } // Never retry a boost that has no end time.
    }
    func endTimedBoost() async {
        guard boostEndsAt != nil else { return }
        guard enabled else { // The helper already returned control to macOS when it disconnected.
            boostEndsAt = nil; wantedConfiguration = nil; activeAutomationRule = nil
            return
        }
        var profile = configuration
        profile.mode = .automatic
        // Keep the deadline on failure so the monitoring loop retries restoration.
        if await applyConfiguration(profile, persist: false) {
            boostEndsAt = nil
            activeAutomationRule = nil // Let a matching switching rule take over again.
        }
    }
    func finishExpiredBoost(now: Date = .now) async {
        guard let boostEndsAt, boostEndsAt.timeIntervalSince(now) <= 0, !busy else { return }
        await endTimedBoost()
    }
    /// Sends the heartbeat, then reapplies the wanted profile if the helper or macOS dropped it.
    func keepControl(now: Date = .now) async {
        if enabled && !busy {
            let held = controlHeld
            do { consume(try await session.request(Command(.heartbeat))) }
            catch { disconnected(error) }
            if held && !controlHeld { logger.error("Fan control lost: \(self.message ?? self.controllerMessage, privacy: .public)") }
        }
        guard let wanted = wantedConfiguration, wanted.mode != .automatic else { return }
        if controlHeld {
            // Only a profile that has held for a while earns a quick first retry again.
            if now.timeIntervalSince(nextRecovery) > 30 { recoveryDelay = 2 }
            return
        }
        guard !busy, !sleeping, helperStatus == .enabled, snapshot?.canControl != false,
              now.timeIntervalSince(nextRecovery) >= 0 else { return }
        nextRecovery = now.addingTimeInterval(recoveryDelay)
        recoveryDelay = min(30, recoveryDelay * 2)
        if await applyConfiguration(wanted, persist: false) { logger.notice("Fan control recovered.") }
    }
    func maximum() async {
        guard !busy else { return }
        configuration.mode = .manual
        configuration.manualPercent = 100
        await apply()
    }
    func automatic() async {
        guard !busy else { return }
        configuration.mode = .automatic
        await apply()
    }
    private func consume(_ reply: Reply) {
        chargeStatus = reply.charging
        magSafeStatus = reply.magSafeLED
        chargingPaused = reply.chargingPaused ?? false
        // The helper ends a top up once the adapter is unplugged.
        if charge.topUp == true, reply.toppingUp == false { charge.topUp = nil }
        if let power = reply.power { activity.helperPower = (power, Date()) }
        controlHeld = reply.ok && reply.mode != .automatic && !reply.suspended
        manual = reply.manual
        appliedPercent = reply.percent
        activeMode = reply.mode
        boosted = reply.boosted
        controllerMessage = reply.message
        if !reply.ok { message = reply.message }
    }
    private func disconnected(_ error: any Error) {
        controlHeld = false
        enabled = false; manual = false; appliedPercent = nil; boosted = false; activeMode = .automatic
        chargeStatus = nil; chargingPaused = false; magSafeStatus = nil
        message = error.localizedDescription
        controllerMessage = "Control connection lost. Check the live fan modes below."
    }
    private func willSleep() async {
        sleeping = true
        guard enabled else { return }
        do { consume(try await session.request(Command(.sleep))) }
        catch { disconnected(error) }
    }
    private func didWake() async {
        sleeping = false
        if let boostEndsAt, boostEndsAt.timeIntervalSinceNow <= 0 { await endTimedBoost(); return }
        guard resumeOnWake, let profile = wantedConfiguration, profile.mode != .automatic else {
            wantedConfiguration = nil
            boostEndsAt = nil
            if enabled { do { consume(try await session.request(Command(.automatic))) } catch { disconnected(error) } }
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if enabled { consume(try await session.request(Command(.wake, configuration: profile))) }
            else {
                try await connect()
                consume(try await session.request(Command(.configure, configuration: profile)))
            }
        } catch { disconnected(error) }
    }
    func setLoginEnabled(_ value: Bool) async {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try await SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            if value && !loginEnabled { message = "Approve Breeze in System Settings → General → Login Items." }
        } catch { loginEnabled = SMAppService.mainApp.status == .enabled; message = error.localizedDescription }
    }
    func setupHelper() {
        message = nil
        do { try HelperService.prepare() }
        catch { message = error.localizedDescription }
        helperStatus = HelperService.service.status
        if helperStatus == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }
    func openHelperSettings() { SMAppService.openSystemSettingsLoginItems() }
    func removeHelper() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await disable()
        do { try await HelperService.service.unregister(); message = "Cooling helper removed. macOS manages cooling." }
        catch { message = error.localizedDescription }
        helperStatus = HelperService.service.status
    }
    func disable() async {
        wantedConfiguration = nil
        controlHeld = false
        boostEndsAt = nil
        await session.stop()
        enabled = false; manual = false; appliedPercent = nil; activeMode = .automatic; boosted = false
        chargeStatus = nil; chargingPaused = false; magSafeStatus = nil
    }
    func quit() async {
        loop?.cancel()
        widgetLoop?.cancel()
        widgetStorageLoop?.cancel()
        menuBarReadingsLoop?.cancel()
        devicesLoop?.cancel()
        appTrafficLoop?.cancel()
        await disable()
        NSApplication.shared.reply(toApplicationShouldTerminate: true)
    }

    // MARK: Automatic switching

    /// The profile you last applied yourself, used when no rule matches.
    private var baseProfile: CoolingConfiguration {
        if let data = preferences.data(forKey: "coolingProfile"),
           let saved = try? JSONDecoder().decode(CoolingConfiguration.self, from: data) { return saved }
        var automatic = CoolingConfiguration(); automatic.mode = .automatic
        return automatic
    }
    func evaluateAutomation() async {
        guard automationEnabled, boostEndsAt == nil, !busy, !sleeping, snapshot?.canControl == true else { return }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let now = Calendar.current.dateComponents([.hour, .minute], from: .now)
        let minute = (now.hour ?? 0) * 60 + (now.minute ?? 0)
        let match = automationRules.first { $0.matches(runningApps: running, onBattery: AutomationRule.onBattery, minute: minute) }
        guard match?.id != activeAutomationRule else { return }
        // Record the transition first so an unavailable helper isn't retried every few seconds.
        activeAutomationRule = match?.id
        if let match {
            automationStatus = "\(match.title) · \(match.profileName)"
            await applyConfiguration(match.configuration, persist: false)
        } else {
            automationStatus = nil
            await applyConfiguration(baseProfile, persist: false)
        }
    }
    private func leaveAutomation() async {
        guard activeAutomationRule != nil else { return }
        activeAutomationRule = nil; automationStatus = nil
        if boostEndsAt == nil { await applyConfiguration(baseProfile, persist: false) }
    }
    func addAutomationRule(_ rule: AutomationRule) {
        guard automationRules.count < 24 else { return }
        automationRules.append(rule)
        if !automationEnabled { automationEnabled = true }
    }
    func removeAutomationRule(_ id: UUID) {
        automationRules.removeAll { $0.id == id }
        if activeAutomationRule == id { Task { await leaveAutomation() } }
    }
    func moveAutomationRule(_ id: UUID, up: Bool) {
        guard let index = automationRules.firstIndex(where: { $0.id == id }) else { return }
        let target = up ? index - 1 : index + 1
        guard automationRules.indices.contains(target) else { return }
        automationRules.swapAt(index, target)
    }

    // MARK: Desktop widget

    /// Writes the shared status file about once a minute. WidgetKit budgets reloads,
    /// so timelines are requested at most every 15 minutes; the widget shows its update time.
    private func publishWidgetSnapshot() async {
        guard WidgetSnapshot.fileURL != nil else { return }
        var value = WidgetSnapshot()
        value.status = statusTitle
        value.temperature = snapshot?.hottest
        value.fanRPM = snapshot?.fans.map(\.current).max()
        value.fanCount = snapshot?.fans.count ?? 0
        value.cpuPercent = systemStats?.cpuPercent
        if let stats = systemStats, stats.memoryTotal > 0 { value.memoryPercent = Double(stats.memoryUsed) / Double(stats.memoryTotal) * 100 }
        let battery = await BatteryReader.read()
        value.batteryPercent = battery.percent
        value.charging = chargeStatus
        if let space = DiskSpace.startup() { value.diskFree = space.free; value.diskTotal = space.total }
        try? value.save()
        if ticks % 900 == 1 { WidgetCenter.shared.reloadAllTimelines() }
    }
}
