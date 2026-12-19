import Foundation
import IOKit
import IOKit.ps
import Darwin
import Combine

/// Clean, real-time telemetry service reading directly from Apple Silicon hardware registers.
/// Uses an adaptive energy-saving architecture:
/// - Active (Window Open): Calm, smooth 2.0s updates for zero-lag reading without hyperactivity.
/// - Idle (Window Closed): Relaxed 10.0s background heartbeat (zero battery drain, App Nap friendly).
/// - AC State Change: 0ms instant kernel notification on plug/unplug.
@MainActor
public final class PowerService: ObservableObject {
    public static let shared = PowerService()
    
    @Published public private(set) var telemetry: BatteryTelemetry = .placeholder
    @Published public private(set) var ports: [TypeCPortInfo] = []
    @Published public private(set) var lastUpdated: Date = Date()
    @Published public private(set) var sampleTick: Int = 0
    @Published public private(set) var isWindowVisible: Bool = false
    @Published public var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published public var isPasswordlessConfigured: Bool = false
    
    // Dedicated background queue for hardware telemetry polling
    private let telemetryQueue = DispatchQueue(label: "app.wolt.telemetry.queue", qos: .utility)
    private var timerSource: DispatchSourceTimer?
    private var runLoopSource: CFRunLoopSource?
    private var ioNotifyPort: IONotificationPortRef?
    private var ioIterators: [io_iterator_t] = []
    private var debouncedPortRefreshItem: DispatchWorkItem?
    private var activityToken: NSObjectProtocol?
    
    // Cache last known system load to smooth instant unplug transitions
    private var lastKnownSystemLoad: Double = 5.0
    
    // State tracking for instant Mach CPU load deltas
    nonisolated(unsafe) private static var prevCPUTicks: (UInt32, UInt32, UInt32, UInt32)? = nil
    
    // Thread-safe cache for macOS official Battery Health (System Settings / system_profiler parity)
    nonisolated private static let healthCacheLock = NSLock()
    nonisolated(unsafe) private static var cachedOfficialHealthPct: Double? = nil
    nonisolated(unsafe) private static var cachedOfficialCondition: String? = nil
    nonisolated(unsafe) private static var lastOfficialHealthFetch: Date = .distantPast
    nonisolated(unsafe) private static var isFetchingOfficialHealth: Bool = false
    
    public init() {
        // Initial immediate sample (includes ports) and async official health fetch
        refresh()
        refreshOfficialBatteryHealth(force: true)
        checkPasswordlessConfig()
        
        // Start in relaxed background mode (10s interval)
        startMonitoring(intervalSeconds: 10.0)
        
        // Register instant kernel-level notification for AC power connect/disconnect & USB-C hotplug
        setupHardwareNotification()
        setupUSBPortNotifications()
        
        // Register system notification for Low Power Mode changes
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }
    }
    
    deinit {
        debouncedPortRefreshItem?.cancel()
        if let timer = timerSource {
            timer.setEventHandler(handler: nil)
            timer.cancel()
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        for iter in ioIterators {
            IOObjectRelease(iter)
        }
        if let notifyPort = ioNotifyPort {
            IONotificationPortDestroy(notifyPort)
        }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
        }
    }
    
    /// Called when the user opens or closes the menu bar popover to dynamically scale polling frequency
    public func setWindowVisible(_ visible: Bool) {
        guard self.isWindowVisible != visible else { return }
        self.isWindowVisible = visible
        
        if visible {
            // User opened window: Elevate power activity and switch to calm 2.0s refresh
            beginWindowActivity()
            refresh()
            refreshOfficialBatteryHealth(force: false)
            startMonitoring(intervalSeconds: 2.0)
        } else {
            // User closed window: Release power assertions and drop to 10.0s background mode
            endWindowActivity()
            startMonitoring(intervalSeconds: 10.0)
        }
    }
    
    private func beginWindowActivity() {
        if activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated],
                reason: "Live power telemetry display"
            )
        }
    }
    
    private func endWindowActivity() {
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }
    
    // MARK: - Low Power Mode Management
    nonisolated private static var pmsetPath: String {
        if FileManager.default.fileExists(atPath: "/usr/bin/pmset") {
            return "/usr/bin/pmset"
        }
        return "/usr/sbin/pmset"
    }
    
    public func checkPasswordlessConfig() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let path = Self.pmsetPath
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            task.arguments = ["-n", path, "-g"]
            var isConfigured = false
            do {
                try task.run()
                task.waitUntilExit()
                isConfigured = (task.terminationStatus == 0)
            } catch {
                isConfigured = false
            }
            Task { @MainActor [weak self] in
                self?.isPasswordlessConfigured = isConfigured
            }
        }
    }
    
    public func toggleLowPowerMode() {
        setLowPowerMode(enabled: !isLowPowerMode)
    }
    
    public func setLowPowerMode(enabled: Bool) {
        let targetArg = enabled ? "1" : "0"
        let path = Self.pmsetPath
        
        // 1. Silent non-interactive attempt (0 prompts if passwordless is configured)
        let silentProcess = Process()
        silentProcess.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        silentProcess.arguments = ["-n", path, "-a", "lowpowermode", targetArg]
        
        do {
            try silentProcess.run()
            silentProcess.waitUntilExit()
            if silentProcess.terminationStatus == 0 {
                self.isLowPowerMode = enabled
                self.isPasswordlessConfigured = true
                self.refresh()
                return
            }
        } catch {
            // Sudo password needed
        }
        
        // 2. Fallback: prompt macOS native authentication (Touch ID / Admin password)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scriptSource = "do shell script \"\(path) -a lowpowermode \(targetArg)\" with administrator privileges"
            var error: NSDictionary?
            if let script = NSAppleScript(source: scriptSource) {
                script.executeAndReturnError(&error)
            }
            Task { @MainActor [weak self] in
                self?.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                self?.refresh()
            }
        }
    }
    
    public func setupPasswordlessRule(completion: @escaping @Sendable (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let user = NSUserName()
            let path = Self.pmsetPath
            let rule = "\(user) ALL=(ALL) NOPASSWD: \(path)"
            let scriptSource = "do shell script \"mkdir -p /etc/sudoers.d && echo '\(rule)' > /etc/sudoers.d/wolt-pmset && chmod 0440 /etc/sudoers.d/wolt-pmset\" with administrator privileges"
            var error: NSDictionary?
            let success: Bool
            if let script = NSAppleScript(source: scriptSource) {
                script.executeAndReturnError(&error)
                success = (error == nil)
            } else {
                success = false
            }
            Task { @MainActor [weak self] in
                self?.checkPasswordlessConfig()
                completion(success)
            }
        }
    }
    
    /// Starts polling at a specified interval (e.g. 2.0s when visible, 10.0s in background)
    public func startMonitoring(intervalSeconds: Double = 10.0) {
        stopMonitoring()
        
        let includePorts = isWindowVisible
        let fallback = lastKnownSystemLoad
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: telemetryQueue)
        timer.schedule(
            deadline: .now() + intervalSeconds,
            repeating: .milliseconds(Int(intervalSeconds * 1000)),
            leeway: .milliseconds(150)
        )
        timer.setEventHandler { [weak self] in
            let (sample, ports) = Self.sampleAll(fallbackSystemLoad: fallback, includePorts: includePorts)
            Task { @MainActor [weak self] in
                self?.applySample(sample, ports: ports)
            }
        }
        timer.resume()
        self.timerSource = timer
    }
    
    public func stopMonitoring() {
        if let timer = timerSource {
            timer.setEventHandler(handler: nil)
            timer.cancel()
            self.timerSource = nil
        }
    }
    
    /// Asynchronously triggers a fresh sample immediately
    public func triggerImmediateRefresh() {
        refreshOfficialBatteryHealth(force: true)
        let fallback = lastKnownSystemLoad
        telemetryQueue.async { [weak self] in
            let (sample, ports) = Self.sampleAll(fallbackSystemLoad: fallback, includePorts: true)
            Task { @MainActor [weak self] in
                self?.applySample(sample, ports: ports)
            }
        }
    }
    
    /// Lazily fetches Apple's official Battery Health ("Maximum Capacity %") from `system_profiler SPPowerDataType -json`
    /// on a background queue, cached for 10 minutes so the 2s polling loop stays zero-overhead.
    private func refreshOfficialBatteryHealth(force: Bool) {
        let shouldFetch: Bool = {
            Self.healthCacheLock.lock()
            defer { Self.healthCacheLock.unlock() }
            if Self.isFetchingOfficialHealth { return false }
            if !force && Self.cachedOfficialHealthPct != nil && Date().timeIntervalSince(Self.lastOfficialHealthFetch) < 600 {
                return false
            }
            Self.isFetchingOfficialHealth = true
            return true
        }()
        
        guard shouldFetch else { return }
        
        telemetryQueue.async { [weak self] in
            let result = Self.readSystemProfilerBatteryHealth()
            Self.healthCacheLock.lock()
            if let pct = result.maxCapacityPct {
                Self.cachedOfficialHealthPct = pct
            }
            if let cond = result.condition {
                Self.cachedOfficialCondition = cond
            }
            Self.lastOfficialHealthFetch = Date()
            Self.isFetchingOfficialHealth = false
            Self.healthCacheLock.unlock()
            
            guard result.maxCapacityPct != nil || result.condition != nil else { return }
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }
    
    nonisolated private static func readSystemProfilerBatteryHealth() -> (maxCapacityPct: Double?, condition: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPPowerDataType", "-json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = root["SPPowerDataType"] as? [[String: Any]] else {
                return (nil, nil)
            }
            
            for item in items {
                guard let healthInfo = item["sppower_battery_health_info"] as? [String: Any] else { continue }
                var parsedPct: Double? = nil
                if let maxCapStr = healthInfo["sppower_battery_health_maximum_capacity"] as? String {
                    let digits = maxCapStr.trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "%", with: "")
                    if let val = Double(digits), val > 0, val <= 100 {
                        parsedPct = val
                    }
                }
                
                var parsedCond: String? = nil
                if let rawCond = healthInfo["sppower_battery_health"] as? String {
                    switch rawCond.lowercased() {
                    case "good", "normal":
                        parsedCond = "Normal"
                    case "fair":
                        parsedCond = "Fair"
                    case "poor", "check battery", "replace soon", "replace now", "service recommended":
                        parsedCond = "Service Recommended"
                    default:
                        parsedCond = rawCond
                    }
                }
                return (parsedPct, parsedCond)
            }
        } catch {
            return (nil, nil)
        }
        return (nil, nil)
    }
    
    /// Synchronously samples telemetry and updates published state immediately on MainActor
    public func refresh() {
        let (sample, ports) = Self.sampleAll(fallbackSystemLoad: lastKnownSystemLoad, includePorts: true)
        self.applySample(sample, ports: ports)
    }
    
    private func applySample(_ sample: BatteryTelemetry, ports: [TypeCPortInfo]? = nil) {
        if sample.systemLoadWatts > 0.5 {
            self.lastKnownSystemLoad = sample.systemLoadWatts
        }
        self.objectWillChange.send()
        self.telemetry = sample
        if let ports = ports {
            self.ports = ports
        }
        self.lastUpdated = Date()
        self.sampleTick += 1
    }
    
    /// Coalesces rapid IOKit hotplug notifications when the popover is open
    public func scheduleDebouncedPortRefresh() {
        guard isWindowVisible else { return }
        debouncedPortRefreshItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.triggerImmediateRefresh()
        }
        debouncedPortRefreshItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
    }
    
    /// Registers instant kernel-level callback from macOS IOPowerSources
    private func setupHardwareNotification() {
        let callback: IOPowerSourceCallbackType = { context in
            guard let context = context else { return }
            let service = Unmanaged<PowerService>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                service.refresh()
            }
        }
        
        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            self.runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }
    
    /// Registers zero-polling IOKit notifications for USB-C / USB device connect & disconnect
    private func setupUSBPortNotifications() {
        guard let notifyPort = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.ioNotifyPort = notifyPort
        if let rlSource = IONotificationPortGetRunLoopSource(notifyPort)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), rlSource, .commonModes)
        }
        
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            while case let entry = IOIteratorNext(iterator), entry != 0 {
                IOObjectRelease(entry)
            }
            guard let refcon = refcon else { return }
            let service = Unmanaged<PowerService>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in
                service.scheduleDebouncedPortRefresh()
            }
        }
        
        let classes = ["IOPortTransportStateCC", "IOUSBHostDevice"]
        let notifTypes = [kIOMatchedNotification, kIOTerminatedNotification]
        for cls in classes {
            for notif in notifTypes {
                var iter: io_iterator_t = 0
                if IOServiceAddMatchingNotification(
                    notifyPort,
                    notif,
                    IOServiceMatching(cls),
                    callback,
                    refcon,
                    &iter
                ) == KERN_SUCCESS {
                    // Drain initial iterator to arm future notifications
                    while case let entry = IOIteratorNext(iter), entry != 0 {
                        IOObjectRelease(entry)
                    }
                    ioIterators.append(iter)
                }
            }
        }
    }
    
    nonisolated public static func sampleAll(fallbackSystemLoad: Double, includePorts: Bool) -> (BatteryTelemetry, [TypeCPortInfo]?) {
        let batt = sampleHardware(fallbackSystemLoad: fallbackSystemLoad)
        guard includePorts else { return (batt, nil) }
        let ctx = ActiveChargerContext(
            isPluggedIn: batt.isPluggedIn,
            chargerWatts: batt.chargerInputWatts,
            chargerVoltageVolts: batt.adapterVoltageVolts,
            chargerCurrentAmps: batt.adapterCurrentAmps,
            adapterName: batt.adapter.name,
            adapterRatedWatts: batt.adapter.ratedWatts
        )
        let ports = TypeCPortService.samplePorts(chargerContext: ctx)
        return (batt, ports)
    }
    
    // MARK: - Hardware Sampling (Thread-Safe & Non-Isolated)
    
    /// Helper to convert signed/unsigned CFNumber milliwatts to Double Watts
    nonisolated private static func parseMilliwatts(_ raw: Any?) -> Double {
        guard let raw = raw else { return 0.0 }
        if let num = raw as? NSNumber {
            let signedVal = Int64(bitPattern: num.uint64Value)
            return Double(signedVal) / 1000.0
        }
        if let intVal = raw as? Int {
            return Double(intVal) / 1000.0
        }
        return 0.0
    }
    
    /// Samples real-time Mach kernel CPU load to calculate instant power fluctuations (0.001ms latency)
    nonisolated private static func sampleInstantCPULoad() -> Double {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var cpuInfo = host_cpu_load_info()
        let result = withUnsafeMutablePointer(to: &cpuInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 15.0 }
        
        let cur = (cpuInfo.cpu_ticks.0, cpuInfo.cpu_ticks.1, cpuInfo.cpu_ticks.2, cpuInfo.cpu_ticks.3)
        guard let prev = prevCPUTicks else {
            prevCPUTicks = cur
            return 15.0
        }
        
        let dUser = Double(cur.0 - prev.0)
        let dSys = Double(cur.1 - prev.1)
        let dIdle = Double(cur.2 - prev.2)
        let dNice = Double(cur.3 - prev.3)
        let dTotal = dUser + dSys + dIdle + dNice
        prevCPUTicks = cur
        
        return dTotal > 0 ? ((dUser + dSys + dNice) / dTotal) * 100.0 : 15.0
    }
    
    /// USB-IF Vendor ID to Brand Name resolver (e.g. 0x2717 -> Xiaomi, 0x05AC -> Apple)
    nonisolated private static func vendorName(for vid: Int) -> String? {
        switch vid {
        case 0x05AC: return "Apple"
        case 0x2717: return "Xiaomi"
        case 0x04E8: return "Samsung"
        case 0x17EF: return "Lenovo"
        case 0x413C: return "Dell"
        case 0x03F0: return "HP"
        case 0x2972, 0x203A: return "Anker"
        case 0x2B7E: return "Ugreen"
        case 0x2E04: return "Baseus"
        case 0x18D1: return "Google"
        case 0x045E: return "Microsoft"
        case 0x322B: return "Belkin"
        case 0x0B05, 0x1043: return "ASUS"
        case 0x1532: return "Razer"
        case 0x2F8B: return "Satechi"
        case 0x291A: return "Aukey"
        case 0x29A9: return "RavPower"
        case 0x310B: return "Sharge"
        case 0x043E: return "LG"
        default: return nil
        }
    }
    
    /// Samples live telemetry directly from the AppleSmartBattery hardware service.
    /// Completely nonisolated and safe to run on background queues.
    nonisolated public static func sampleHardware(fallbackSystemLoad: Double) -> BatteryTelemetry {
        // High-level fallbacks
        var percentage: Int = 100
        var timeRemainingMinutes: Int? = nil
        
        // 1. Read high-level percentage and time remaining
        if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] {
            for source in sources {
                if let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] {
                    if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
                       let max = desc[kIOPSMaxCapacityKey as String] as? Int, max > 0 {
                        percentage = Int((Double(cur) / Double(max)) * 100.0)
                    }
                    if let isChg = desc[kIOPSIsChargingKey as String] as? Bool, isChg {
                        if let time = desc[kIOPSTimeToFullChargeKey as String] as? Int, time > 0 {
                            timeRemainingMinutes = time
                        }
                    } else {
                        if let time = desc[kIOPSTimeToEmptyKey as String] as? Int, time > 0 {
                            timeRemainingMinutes = time
                        }
                    }
                }
            }
        }
        
        // 2. Query AppleSmartBattery Hardware Service
        var isPluggedIn: Bool = false
        var isCharging: Bool = false
        var currentMah: Int = 0
        var maxMah: Int = 4629
        var nominalMah: Int = 0
        var designMah: Int = 4629
        var cycleCount: Int = 0
        var designCycleCount: Int = 1000
        var voltageMv: Int = 12000
        var amperageMa: Int = 0
        var condition: String = "Normal"
        
        var rawChargerInWatts: Double = 0.0
        var rawBatteryPowerWatts: Double = 0.0
        var rawSystemLoadWatts: Double = 0.0
        var adapterVoltageVolts: Double = 0.0
        var adapterCurrentAmps: Double = 0.0
        
        var cachedBatteryDict: [String: Any]? = nil
        
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = props?.takeRetainedValue() as? [String: Any] {
                
                cachedBatteryDict = dict
                
                // Hardware pin status (0 latency physical connection switch)
                if let ext = dict["ExternalConnected"] as? Bool {
                    isPluggedIn = ext
                } else if let ext = dict["ExternalConnected"] as? Int {
                    isPluggedIn = (ext != 0)
                }
                
                if let chg = dict["IsCharging"] as? Bool {
                    isCharging = chg
                } else if let chg = dict["IsCharging"] as? Int {
                    isCharging = (chg != 0)
                }
                
                if let v = dict["Voltage"] as? Int {
                    voltageMv = v
                }
                if let a = dict["InstantAmperage"] as? Int {
                    amperageMa = a
                } else if let a = dict["Amperage"] as? Int {
                    amperageMa = a
                }
                
                if let cc = dict["CycleCount"] as? Int {
                    cycleCount = cc
                }
                if let dc = dict["DesignCycleCount9C"] as? Int {
                    designCycleCount = dc
                }
                if let cond = dict["PermanentFailureStatus"] as? Int, cond != 0 {
                    condition = "Service Recommended"
                }
                
                // Read BatteryData subdictionary for true mAh metrics
                if let bData = dict["BatteryData"] as? [String: Any] {
                    if let val = bData["AppleRawCurrentCapacity"] as? Int ?? bData["RemainingCapacity"] as? Int {
                        currentMah = val
                    }
                    if let val = bData["AppleRawMaxCapacity"] as? Int ?? bData["FullChargeCapacity"] as? Int {
                        maxMah = val
                    }
                    if let val = bData["NominalChargeCapacity"] as? Int, val > 100 {
                        nominalMah = val
                    }
                    if let val = bData["DesignCapacity"] as? Int, val > 0 {
                        designMah = val
                    }
                }
                
                // Fallbacks if BatteryData wasn't present
                if currentMah == 0 {
                    if let val = dict["AppleRawCurrentCapacity"] as? Int {
                        currentMah = val
                    } else if let val = dict["CurrentCapacity"] as? Int {
                        currentMah = Int((Double(val) / 100.0) * Double(designMah))
                    }
                }
                if maxMah <= 100 {
                    if let val = dict["AppleRawMaxCapacity"] as? Int, val > 100 {
                        maxMah = val
                    } else if nominalMah > 100 {
                        maxMah = nominalMah
                    } else {
                        maxMah = designMah
                    }
                }
                if nominalMah <= 100 {
                    nominalMah = maxMah
                }
                if let val = dict["DesignCapacity"] as? Int, val > 0 {
                    designMah = val
                }
                
                // Also update percentage from CurrentCapacity if high-level API didn't report
                if let curCap = dict["CurrentCapacity"] as? Int, curCap > 0 {
                    percentage = curCap
                }
                
                // Read Live Power Flow Telemetry from Apple Silicon PMU
                // Always read PowerTelemetryData regardless of plugged state!
                if let ptData = dict["PowerTelemetryData"] as? [String: Any] {
                    rawChargerInWatts = max(0.0, parseMilliwatts(ptData["SystemPowerIn"]))
                    rawBatteryPowerWatts = parseMilliwatts(ptData["BatteryPower"])
                    rawSystemLoadWatts = max(0.0, parseMilliwatts(ptData["SystemLoad"]))
                    adapterVoltageVolts = max(0.0, parseMilliwatts(ptData["SystemVoltageIn"]))
                    adapterCurrentAmps = max(0.0, parseMilliwatts(ptData["SystemCurrentIn"]))
                }
                
                // Fallback for negotiated voltage only if PMU hasn't reported SystemVoltageIn yet
                if adapterVoltageVolts < 0.5, let pDist = dict["PowerDistribution"] as? [String: Any] {
                    adapterVoltageVolts = parseMilliwatts(pDist["IPDInputVoltage"])
                }
            }
        }
        
        let voltageVolts = Double(voltageMv) / 1000.0
        let amperageAmps = Double(amperageMa) / 1000.0
        let directBatteryWatts = voltageVolts * amperageAmps
        
        // 3. Read Battery Pack Temperature from AppleSmartBatteryPack
        var tempCelsius: Double = 31.0
        let packService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBatteryPack"))
        if packService != 0 {
            defer { IOObjectRelease(packService) }
            var packProps: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(packService, &packProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let packDict = packProps?.takeRetainedValue() as? [String: Any],
               let bData = packDict["BatteryData"] as? [String: Any],
               let rawTemp = bData["Temperature"] as? Int ?? bData["VirtualTemperature"] as? Int {
                if rawTemp > 1000 {
                    tempCelsius = Double(rawTemp) / 100.0
                } else if rawTemp > 100 {
                    tempCelsius = Double(rawTemp) / 10.0
                } else {
                    tempCelsius = Double(rawTemp)
                }
            }
        }
        
        // 4. Read Adapter info strictly when plugged in using accurate USB Vendor ID detection
        let adapter = readAdapterInfo(isPluggedIn: isPluggedIn, batteryDict: cachedBatteryDict)
        
        // 5. Sample instant CPU load for real-time responsiveness (calm 2.0s cadence)
        let cpuLoad = sampleInstantCPULoad()
        let cpuDeltaWatts = (cpuLoad - 15.0) * 0.03
        
        // 6. Clean, Authoritative Power Flow Math
        var finalChargerInWatts: Double = 0.0
        var finalBatteryPowerWatts: Double = 0.0
        var finalSystemLoadWatts: Double = 0.0
        
        if !isPluggedIn {
            // Physically disconnected: 100% on battery
            finalChargerInWatts = 0.0
            adapterVoltageVolts = 0.0
            adapterCurrentAmps = 0.0
            
            // System load: PMU SystemLoad + instant CPU fluctuation
            let baselineLoad: Double
            if rawSystemLoadWatts > 0.5 {
                baselineLoad = rawSystemLoadWatts
            } else if abs(directBatteryWatts) > 0.5 {
                baselineLoad = abs(directBatteryWatts)
            } else {
                baselineLoad = max(2.5, fallbackSystemLoad)
            }
            finalSystemLoadWatts = max(1.8, baselineLoad + cpuDeltaWatts)
            
            // Battery is supplying all power to the Mac
            finalBatteryPowerWatts = -finalSystemLoadWatts
        } else {
            // Physically connected to AC power
            let baselineLoad: Double
            if rawSystemLoadWatts > 0.5 {
                baselineLoad = rawSystemLoadWatts
            } else {
                baselineLoad = max(3.5, fallbackSystemLoad)
            }
            finalSystemLoadWatts = max(1.8, baselineLoad + cpuDeltaWatts)
            
            // Raw battery wattage reading directly from hardware
            let hardwareBatteryWatts = abs(rawBatteryPowerWatts) > 0.05 ? rawBatteryPowerWatts : directBatteryWatts
            
            // 1. Determine True Live Wall Draw (Instantaneous, not contract max)
            let vTimesI = (adapterVoltageVolts > 0 && adapterCurrentAmps > 0) ? (adapterVoltageVolts * adapterCurrentAmps) : 0.0
            
            if rawChargerInWatts > 0.5 {
                finalChargerInWatts = max(1.0, rawChargerInWatts + (cpuDeltaWatts > 0 ? cpuDeltaWatts : 0.0))
            } else if vTimesI > 0.5 {
                finalChargerInWatts = vTimesI
            } else if hardwareBatteryWatts > 0.5 {
                // If battery is actively taking charge, wall must be delivering at least battery + system
                finalChargerInWatts = hardwareBatteryWatts + finalSystemLoadWatts
            } else {
                // During initial handshake / standby before PMU telemetry updates
                // The connected AC adapter powers the system load directly
                finalChargerInWatts = finalSystemLoadWatts
            }
            
            // 2. Eliminate 30-45s Stale Negative Lag from Battery Gas Gauge:
            // When connected to AC power and wall power is active,
            // the battery cannot be discharging into the Mac unless system load exceeds wall input.
            // Any negative battery reading when wall >= system is STALE rolling-average lag from pre-plug!
            if finalChargerInWatts >= (finalSystemLoadWatts - 0.5) {
                if hardwareBatteryWatts > 0.5 {
                    // Actively charging cells
                    finalBatteryPowerWatts = hardwareBatteryWatts
                } else if percentage >= 95 || !isCharging {
                    // Battery full / top-off: Hardware Power Bypass active
                    finalBatteryPowerWatts = 0.0
                } else {
                    // Not full: surplus power goes to charging
                    let surplus = finalChargerInWatts - finalSystemLoadWatts
                    finalBatteryPowerWatts = max(0.0, surplus)
                }
            } else {
                // Legitimate Supplemental Battery Mode:
                // Wall delivery is genuinely less than system demand (e.g. weak 5W charger under high load)
                if hardwareBatteryWatts < -0.5 {
                    finalBatteryPowerWatts = hardwareBatteryWatts
                } else {
                    finalBatteryPowerWatts = -(finalSystemLoadWatts - finalChargerInWatts)
                }
            }
            
            // 3. Ensure live current reflects true instantaneous draw (P = V * I)
            if adapterVoltageVolts > 0.5 && (adapterCurrentAmps < 0.05 || (adapterVoltageVolts * adapterCurrentAmps > finalChargerInWatts * 1.5)) {
                adapterCurrentAmps = finalChargerInWatts / adapterVoltageVolts
            }
        }
        
        // Health Calculation:
        // Prefer macOS official Maximum Capacity % (matches System Settings / system_profiler).
        // Fall back to temperature-compensated NominalChargeCapacity / DesignCapacity (rounded),
        // rather than volatile AppleRawMaxCapacity which dips with temperature & partial charges.
        healthCacheLock.lock()
        let officialPct = cachedOfficialHealthPct
        let officialCond = cachedOfficialCondition
        healthCacheLock.unlock()
        
        let healthPct: Double
        if let officialPct = officialPct {
            healthPct = officialPct
        } else if designMah > 0 && nominalMah > 0 {
            healthPct = min(100.0, ((Double(nominalMah) / Double(designMah)) * 100.0).rounded())
        } else if designMah > 0 && maxMah > 0 {
            healthPct = min(100.0, ((Double(maxMah) / Double(designMah)) * 100.0).rounded())
        } else {
            healthPct = 100.0
        }
        
        if condition == "Normal", let officialCond = officialCond {
            condition = officialCond
        }
        
        return BatteryTelemetry(
            percentage: max(0, min(100, percentage)),
            isCharging: isCharging,
            isPluggedIn: isPluggedIn,
            timeRemainingMinutes: timeRemainingMinutes,
            chargerInputWatts: max(0.0, finalChargerInWatts),
            batteryPowerWatts: finalBatteryPowerWatts,
            systemLoadWatts: max(0.0, finalSystemLoadWatts),
            adapterVoltageVolts: adapterVoltageVolts,
            adapterCurrentAmps: adapterCurrentAmps,
            currentCapacityMah: currentMah,
            maxCapacityMah: maxMah,
            nominalCapacityMah: nominalMah,
            designCapacityMah: designMah,
            healthPercentage: healthPct,
            cycleCount: cycleCount,
            designCycleCount: designCycleCount,
            condition: condition,
            temperatureCelsius: tempCelsius,
            voltageVolts: voltageVolts,
            amperageAmps: amperageAmps,
            liveWatts: abs(directBatteryWatts),
            adapter: adapter
        )
    }
    
    /// Reads connected power adapter details with USB-IF Vendor ID matching (Juicy parity)
    nonisolated private static func readAdapterInfo(isPluggedIn: Bool, batteryDict: [String: Any]?) -> PowerAdapterInfo {
        guard isPluggedIn else {
            return .disconnected
        }
        
        var watts: Int = 0
        var rawName: String = ""
        var rawManufacturer: String = ""
        var detectedVendorID: Int? = nil
        
        // 1. Detect USB Vendor ID from FedDetails in AppleSmartBattery
        if let dict = batteryDict, let fedDetails = dict["FedDetails"] as? [[String: Any]] {
            for port in fedDetails {
                if let ext = port["FedExternalConnected"] as? Int, ext == 1,
                   let vid = port["FedVendorID"] as? Int, vid > 0 {
                    detectedVendorID = vid
                    break
                }
            }
        }
        
        // 2. Read rated wattage from AppleRawAdapterDetails
        if let dict = batteryDict, let rawAdapters = dict["AppleRawAdapterDetails"] as? [[String: Any]], let first = rawAdapters.first {
            if let w = first["Watts"] as? Int {
                watts = w
            }
            if let d = first["Description"] as? String, !d.isEmpty {
                rawName = d
            }
        }
        
        // 3. Fallback / supplement from IOPS external details
        if let details = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            if watts == 0, let w = details[kIOPSPowerAdapterWattsKey as String] as? Int ?? details["Watts"] as? Int {
                watts = w
            }
            if rawName.isEmpty {
                if let n = details["Name"] as? String, !n.isEmpty {
                    rawName = n
                } else if let d = details["Description"] as? String, !d.isEmpty {
                    rawName = d
                }
            }
            if let m = details["Manufacturer"] as? String, !m.isEmpty {
                rawManufacturer = m
            }
        }
        
        // 4. Resolve Brand via USB-IF Vendor ID
        let brand = detectedVendorID.flatMap(vendorName(for:))
        let manufacturer = brand ?? (rawManufacturer.isEmpty ? "Standard USB-PD" : rawManufacturer)
        
        let cleanName: String
        if let brand = brand {
            if brand == "Apple" {
                switch watts {
                case 140...: cleanName = "Apple 140W USB-C Power Adapter"
                case 96...:  cleanName = "Apple 96W USB-C Power Adapter"
                case 70...:  cleanName = "Apple 70W USB-C Power Adapter"
                case 67...:  cleanName = "Apple 67W USB-C Power Adapter"
                case 35...:  cleanName = "Apple 35W Dual USB-C Adapter"
                case 30...:  cleanName = "Apple 30W USB-C Power Adapter"
                case 1...:   cleanName = "Apple \(watts)W USB-C Power Adapter"
                default:     cleanName = "Apple USB-C Power Adapter"
                }
            } else {
                if watts > 0 {
                    cleanName = "\(brand) \(watts)W Charger"
                } else {
                    cleanName = "\(brand) USB-C Charger"
                }
            }
        } else if !rawName.isEmpty && !rawName.lowercased().contains("pd charger") && !rawName.lowercased().contains("power adapter") {
            cleanName = rawName
        } else if watts > 0 {
            cleanName = "\(watts)W USB-C Charger"
        } else {
            cleanName = "USB-C Power Adapter"
        }
        
        let isFast = watts >= 60
        let isSlow = watts > 0 && watts <= 20
        
        let desc = isSlow
            ? "Slow charging — power delivery limited"
            : (isFast ? "Fast charging (Optimal power delivery)" : "Standard power delivery")
        
        return PowerAdapterInfo(
            isConnected: true,
            name: cleanName,
            manufacturer: manufacturer,
            ratedWatts: watts,
            isFastCharging: isFast,
            isSlowCharging: isSlow,
            description: desc
        )
    }
}