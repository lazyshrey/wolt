import Foundation
import IOKit

/// Context from the main battery/adapter telemetry so incoming charger wattage stays 100% synchronized.
public struct ActiveChargerContext: Sendable {
    public let isPluggedIn: Bool
    public let chargerWatts: Double
    public let chargerVoltageVolts: Double
    public let chargerCurrentAmps: Double
    public let adapterName: String
    public let adapterRatedWatts: Int

    public init(
        isPluggedIn: Bool,
        chargerWatts: Double,
        chargerVoltageVolts: Double,
        chargerCurrentAmps: Double,
        adapterName: String,
        adapterRatedWatts: Int
    ) {
        self.isPluggedIn = isPluggedIn
        self.chargerWatts = chargerWatts
        self.chargerVoltageVolts = chargerVoltageVolts
        self.chargerCurrentAmps = chargerCurrentAmps
        self.adapterName = adapterName
        self.adapterRatedWatts = adapterRatedWatts
    }
}

/// Thread-safe, zero-privilege hardware reader for physical USB-C, Thunderbolt, and MagSafe ports.
/// Combines unprivileged IOKit registry services (`IOAccessoryManager`, `IOPortTransportState*`,
/// `AppleTypeCPhy`, `IOThunderboltPort`, `IOUSBHostDevice`, `AppleATCDPAltModePort`,
/// `IOPortFeaturePowerSource`, `AppleSmartBattery`) with live SMC port-rail telemetry (`D1..D4`).
public enum TypeCPortService {

    // Shared SMC connection protected by a lock to avoid repeatedly opening/closing the user client.
    private static let smcClient = SMCPortClient()

    /// Samples all physical ports and correlates generation, speed, connected device, and power usage.
    nonisolated public static func samplePorts(chargerContext: ActiveChargerContext?) -> [TypeCPortInfo] {
        let hpmPorts = readHPMPorts()
        let ccStates = readCCStates()
        let phys = readPhyStates()
        let tbPorts = readThunderboltPorts()
        let usb3States = readUSB3Transports()
        let dpStates = readDPTransports()
        let cioStates = readCIOTransports()
        let displays = readDisplays()
        let usbDevices = readUSBDevices()
        let powerSources = readUSBPDIncomingSources()
        let powerOutList = readBatteryPowerOutDetails()
        let smcChannels = smcClient.readPortChannels()
        let smcContracts = smcClient.readPortContracts()

        // Index lookup tables
        let phyByPort = indexPhyByPort(phys, hpmPorts: hpmPorts)
        let tbBySocket = bestThunderboltBySocket(tbPorts)
        let ccByPortKey = Dictionary(
            ccStates.map { ("\($0.portType):\($0.portNumber)", $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let usb3ByPort = Dictionary(usb3States.map { ($0.portNumber, $0) }, uniquingKeysWith: { a, _ in a })
        let dpByPort = Dictionary(dpStates.map { ($0.portNumber, $0) }, uniquingKeysWith: { a, _ in a })
        let cioByPort = Dictionary(cioStates.map { ($0.portNumber, $0) }, uniquingKeysWith: { a, _ in a })
        let displayByPort = Dictionary(displays.map { ($0.portNumber, $0) }, uniquingKeysWith: { a, _ in a })
        let usbByPort = Dictionary(grouping: usbDevices, by: { $0.portNumber })
        let powerOutByPort = Dictionary(powerOutList.map { ($0.portIndex, $0) }, uniquingKeysWith: { a, _ in a })
        let smcByUUID = Dictionary(smcChannels.map { ($0.normalizedUUID, $0) }, uniquingKeysWith: { a, _ in a })
        let smcContractByUUID = Dictionary(smcContracts.map { ($0.normalizedUUID, $0) }, uniquingKeysWith: { a, _ in a })

        // Build roster: prefer IOAccessoryManager ("Port-USB-C@N" / "Port-MagSafe 3@N"),
        // fall back to Thunderbolt sockets or PHY nodes if HPM isn't published.
        let roster = buildPhysicalRoster(hpmPorts: hpmPorts, ccStates: ccStates, tbBySocket: tbBySocket, phys: phys)

        // Identify which port has incoming PD charger power
        let incomingSourcesByKey = Dictionary(
            powerSources.map { ("\($0.portType):\($0.portNumber)", $0) },
            uniquingKeysWith: { a, _ in a }
        )

        var ports: [TypeCPortInfo] = []
        ports.reserveCapacity(roster.count)

        for entry in roster {
            let portNum = entry.portNumber
            let isMagSafe = (entry.portType == .magSafe)
            let portKey = "\(entry.portType.rawValue):\(portNum)"
            let cc = ccByPortKey[portKey]
            let ccActive = cc?.active ?? entry.connectionActive

            let phy = isMagSafe ? nil : phyByPort[portNum]
            let tb = isMagSafe ? nil : tbBySocket[portNum]
            let usb3 = isMagSafe ? nil : usb3ByPort[portNum]
            let dp = isMagSafe ? nil : dpByPort[portNum]
            let cio = isMagSafe ? nil : cioByPort[portNum]
            let display = isMagSafe ? nil : displayByPort[portNum]
            let rawUSBList = isMagSafe ? [] : (usbByPort[portNum] ?? [])
            let powerOut = isMagSafe ? nil : powerOutByPort[portNum]
            let normUUID = entry.uuid.map { normalizeUUID($0) }
            let smcPower = normUUID.flatMap { smcByUUID[$0] }
            let smcContract = normUUID.flatMap { smcContractByUUID[$0] }
            let incomingPDO = incomingSourcesByKey[portKey]

            // Build attached USB device list cleanly
            let attachedDevices = rawUSBList.map { dev in
                USBAttachedDevice(
                    locationID: dev.locationID,
                    productName: dev.productName,
                    vendorName: dev.vendorName,
                    generationLabel: formatUSBGeneration(bcdUSB: dev.bcdUSB, speedCode: dev.speedCode),
                    speedLabel: formatUSBSpeed(dev.speedCode),
                    speedRank: dev.speedCode,
                    allocatedCurrentMa: dev.currentDrawMa,
                    isHub: dev.deviceClass == 0x09
                )
            }

            // Corroborate Thunderbolt link against PHY lane or IOPortTransportStateCIO
            // (IOThunderboltPort can leave stale Current Link Speed after unplugging).
            let phyHasTB = (phy?.lane0Transport == .thunderbolt || phy?.lane1Transport == .thunderbolt)
            let hasLiveTB = (tb?.isLinkActive ?? false) && (phyHasTB || (cio?.active == true))
            let hasLiveDP = (dp?.active == true) || (phy?.lane0Transport == .displayPort || phy?.lane1Transport == .displayPort)
            let hasLiveUSB = (usb3?.active == true) || (phy?.lane0Transport == .usb || phy?.lane1Transport == .usb) || (phy?.usb2Active == true) || !attachedDevices.isEmpty

            // Resolve per-port power direction and live watts
            let resolvedPower = resolvePowerMetrics(
                portType: entry.portType,
                ccActive: ccActive,
                incomingPDO: incomingPDO,
                smcContract: smcContract,
                smcPower: smcPower,
                powerOut: powerOut,
                attachedDevices: attachedDevices,
                chargerContext: chargerContext
            )

            // Resolve category
            let category: PortConnectionCategory
            if hasLiveTB {
                category = .thunderbolt
            } else if hasLiveDP {
                category = .displayPort
            } else if hasLiveUSB {
                category = .usb
            } else if ccActive && (isMagSafe || resolvedPower?.direction == .incoming || (resolvedPower?.watts ?? 0) > 0.05) {
                category = .charging
            } else {
                category = .idle
            }

            let isConnected = (category != .idle) || ccActive

            // Resolve device name, vendor, generation & speed labels
            let primaryUSB = attachedDevices.first { !$0.isHub } ?? attachedDevices.first
            var deviceName: String? = nil
            var vendorName: String? = nil
            var genLabel: String? = nil
            var speedLabel: String? = nil
            var displayRes: String? = nil

            if let display = display {
                deviceName = display.productName
                if display.maxWidth > 0 && display.maxHeight > 0 {
                    displayRes = "\(display.maxWidth) × \(display.maxHeight)"
                }
            }

            if hasLiveTB, let tb = tb {
                let tbGen = thunderboltGenerationLabel(speedCode: tb.currentLinkSpeed, version: tb.thunderboltVersion)
                let (txLanes, _) = decodeThunderboltWidth(tb.currentLinkWidth)
                let perLane = thunderboltPerLaneGbps(speedCode: tb.currentLinkSpeed)
                let totalGbps = perLane * txLanes
                genLabel = tbGen
                speedLabel = "\(totalGbps) Gbps"
                if deviceName == nil {
                    if let cio = cio, !cio.deviceModel.isEmpty {
                        deviceName = cio.deviceModel
                        vendorName = cio.deviceVendor.isEmpty ? nil : cio.deviceVendor
                    } else if let primary = primaryUSB {
                        deviceName = primary.productName
                        vendorName = primary.vendorName.isEmpty ? nil : primary.vendorName
                    }
                }
            } else if hasLiveDP {
                genLabel = "DisplayPort"
                if let dp = dp, !dp.linkRate.isEmpty {
                    let laneSuffix = dp.laneCount > 0 ? " · \(dp.laneCount)x" : ""
                    speedLabel = "\(dp.linkRate)\(laneSuffix)"
                } else if let phyRate = phy?.dpLinkRate, !phyRate.isEmpty {
                    speedLabel = phyRate
                }
                if deviceName == nil, let primary = primaryUSB {
                    deviceName = primary.productName
                    vendorName = primary.vendorName.isEmpty ? nil : primary.vendorName
                }
            } else if hasLiveUSB {
                if let fastestUSB = attachedDevices.max(by: { $0.speedRank < $1.speedRank }) {
                    if deviceName == nil {
                        deviceName = (primaryUSB ?? fastestUSB).productName
                        let v = (primaryUSB ?? fastestUSB).vendorName
                        vendorName = v.isEmpty ? nil : v
                    }
                    // If USB3 transport reports higher signaling (e.g. Gen 2), prefer it
                    if let usb3 = usb3, usb3.active, !usb3.dataRate.isEmpty {
                        genLabel = formatUSB3TransportGeneration(usb3.generation, dataRate: usb3.dataRate)
                        speedLabel = usb3.dataRate
                    } else {
                        genLabel = fastestUSB.generationLabel
                        speedLabel = fastestUSB.speedLabel
                    }
                } else if let usb3 = usb3, usb3.active {
                    genLabel = formatUSB3TransportGeneration(usb3.generation, dataRate: usb3.dataRate)
                    speedLabel = usb3.dataRate.isEmpty ? nil : usb3.dataRate
                } else if phy?.usb2Active == true {
                    genLabel = "USB 2.0"
                    speedLabel = "480 Mbps"
                }
            } else if category == .charging {
                if let ctx = chargerContext, ctx.isPluggedIn {
                    deviceName = ctx.adapterName
                } else if let smcLabel = smcContract?.label, !smcLabel.isEmpty {
                    deviceName = smcLabel
                } else {
                    deviceName = isMagSafe ? "MagSafe Charger" : "USB-PD Charger"
                }
                if let p = resolvedPower, let cv = p.contractVoltageVolts, let ca = p.contractCurrentAmps, cv > 0, ca > 0 {
                    genLabel = "USB-PD"
                    speedLabel = String(format: "%.0fV · %.1fA", cv, ca)
                } else {
                    genLabel = "USB-PD"
                }
            }

            // If data device is also supplying incoming charger power (dock / monitor PD), keep adapter name only when deviceName is nil
            if deviceName == nil && resolvedPower?.direction == .incoming, let ctx = chargerContext, ctx.isPluggedIn {
                deviceName = ctx.adapterName
            }

            // Cable info from CC SOP'
            var cableDesc: String? = nil
            if let cc = cc, !cc.cableProductType.isEmpty {
                if cc.cablePDRevision > 0 {
                    cableDesc = "\(cc.cableProductType) (PD \(cc.cablePDRevision).0)"
                } else {
                    cableDesc = cc.cableProductType
                }
            }

            // Max controller capability (e.g. "TB4" / "TB5")
            var maxGen: String? = nil
            if let tb = tb {
                maxGen = maxControllerCapability(thunderboltVersion: tb.thunderboltVersion, supportedSpeedMask: tb.supportedLinkSpeed)
            }

            // Link error count from USB ports behind this physical port
            let usbLinkErrors = readUSBPortLinkErrorCount(forPortNumber: portNum)

            let uniqueID = isMagSafe ? (100 + portNum) : portNum

            ports.append(TypeCPortInfo(
                id: uniqueID,
                portNumber: portNum,
                portType: entry.portType,
                uuid: entry.uuid,
                maxControllerGeneration: maxGen,
                isConnected: isConnected,
                category: category,
                deviceName: deviceName,
                vendorName: vendorName,
                generationLabel: genLabel,
                speedLabel: speedLabel,
                displayResolution: displayRes,
                cableDescription: cableDesc,
                power: resolvedPower,
                attachedDevices: attachedDevices,
                overcurrentCount: entry.overcurrentCount,
                linkErrorCount: usbLinkErrors,
                liquidDetected: entry.liquidDetected
            ))
        }

        // Order USB-C ports numerically first, followed by MagSafe if present
        return ports.sorted { lhs, rhs in
            if lhs.portType != rhs.portType {
                return lhs.portType == .usbC
            }
            return lhs.portNumber < rhs.portNumber
        }
    }

    // MARK: - Power Resolution

    nonisolated private static func resolvePowerMetrics(
        portType: PortPhysicalType,
        ccActive: Bool,
        incomingPDO: RawPowerSourcePDO?,
        smcContract: RawSMCPortContract?,
        smcPower: RawSMCPortChannel?,
        powerOut: RawPowerOutEntry?,
        attachedDevices: [USBAttachedDevice],
        chargerContext: ActiveChargerContext?
    ) -> PortPowerMetrics? {
        // 1. Incoming Power (USB-PD power source or MagSafe charger)
        let hasIncomingPDO = (incomingPDO?.maxWattsMw ?? 0) > 0
        let hasValidSMCContract: Bool = {
            guard let c = smcContract, c.powerMw > 0, c.voltageMv >= 4500 else { return false }
            // Ignore channels labeled usb host unless no outgoing power
            if let sp = smcPower, sp.watts > 0.1 { return false }
            return ccActive
        }()

        // MagSafe active CC without USB-C charger claims incoming power
        let isMagSafeCharging = (portType == .magSafe && ccActive && (chargerContext?.isPluggedIn ?? false))

        if (hasIncomingPDO && ccActive) || hasValidSMCContract || isMagSafeCharging {
            let liveWatts = chargerContext?.chargerWatts ?? (Double(incomingPDO?.maxWattsMw ?? smcContract?.powerMw ?? 0) / 1000.0)
            let liveVolts = (chargerContext?.chargerVoltageVolts ?? 0) > 0.5
                ? chargerContext!.chargerVoltageVolts
                : Double(incomingPDO?.voltageMv ?? smcContract?.voltageMv ?? 0) / 1000.0
            let liveAmps = (chargerContext?.chargerCurrentAmps ?? 0) > 0.01
                ? chargerContext!.chargerCurrentAmps
                : (liveVolts > 0.5 ? liveWatts / liveVolts : 0)

            let cWattsMw = incomingPDO?.maxWattsMw ?? smcContract?.powerMw ?? 0
            let cVoltMv = incomingPDO?.voltageMv ?? smcContract?.voltageMv ?? 0
            let cCurrMa = incomingPDO?.maxCurrentMa ?? smcContract?.currentMa ?? 0

            return PortPowerMetrics(
                watts: max(0.0, liveWatts),
                voltageVolts: max(0.0, liveVolts),
                currentAmps: max(0.0, liveAmps),
                contractWatts: cWattsMw > 0 ? Double(cWattsMw) / 1000.0 : nil,
                contractVoltageVolts: cVoltMv > 0 ? Double(cVoltMv) / 1000.0 : nil,
                contractCurrentAmps: cCurrMa > 0 ? Double(cCurrMa) / 1000.0 : nil,
                direction: .incoming,
                isEstimated: (incomingPDO?.hasWinningContract == false && chargerContext == nil)
            )
        }

        // 2. Outgoing Power: Prefer live SMC channel (DxJV * DxJI) by UUID
        if let smc = smcPower, smc.watts > 0.02 {
            let cfgV = (powerOut?.configuredVoltageMv ?? 0) > 0 ? Double(powerOut!.configuredVoltageMv) / 1000.0 : nil
            let cfgA = (powerOut?.configuredCurrentMa ?? 0) > 0 ? Double(powerOut!.configuredCurrentMa) / 1000.0 : nil
            let cfgW = (cfgV != nil && cfgA != nil) ? cfgV! * cfgA! : nil
            return PortPowerMetrics(
                watts: smc.watts,
                voltageVolts: smc.volts,
                currentAmps: smc.amps,
                contractWatts: cfgW,
                contractVoltageVolts: cfgV,
                contractCurrentAmps: cfgA,
                direction: .outgoing,
                isEstimated: false
            )
        }

        // 3. Fallback: AppleSmartBattery.PowerOutDetails
        if let po = powerOut, po.wattsMw > 0 {
            let watts = Double(po.wattsMw) / 1000.0
            let volts = Double(po.adapterVoltageMv) / 1000.0
            let amps = Double(po.currentMa) / 1000.0
            let cfgV = po.configuredVoltageMv > 0 ? Double(po.configuredVoltageMv) / 1000.0 : nil
            let cfgA = po.configuredCurrentMa > 0 ? Double(po.configuredCurrentMa) / 1000.0 : nil
            let cfgW = (cfgV != nil && cfgA != nil) ? cfgV! * cfgA! : nil
            return PortPowerMetrics(
                watts: watts,
                voltageVolts: volts,
                currentAmps: amps,
                contractWatts: cfgW,
                contractVoltageVolts: cfgV,
                contractCurrentAmps: cfgA,
                direction: .outgoing,
                isEstimated: false
            )
        }

        // 4. Fallback: USB host bus-power allocation (when a USB device is active without a VBus meter)
        let totalAllocMa = attachedDevices.reduce(0) { $0 + max(0, $1.allocatedCurrentMa) }
        if totalAllocMa > 0 {
            let amps = Double(totalAllocMa) / 1000.0
            let volts = 5.0
            return PortPowerMetrics(
                watts: volts * amps,
                voltageVolts: volts,
                currentAmps: amps,
                contractWatts: nil,
                contractVoltageVolts: nil,
                contractCurrentAmps: nil,
                direction: .outgoing,
                isEstimated: true
            )
        }

        return nil
    }

    // MARK: - Formatting & Decoding Helpers

    nonisolated private static func normalizeUUID(_ uuid: String) -> String {
        uuid.replacingOccurrences(of: "-", with: "").lowercased()
    }

    nonisolated private static func formatUSBGeneration(bcdUSB: Int, speedCode: Int) -> String {
        switch speedCode {
        case 5: return "USB 3.2 Gen 2x2"
        case 4: return "USB 3.2 Gen 2"
        case 3:
            if bcdUSB >= 0x0320 { return "USB 3.2 Gen 1" }
            if bcdUSB >= 0x0310 { return "USB 3.1 Gen 1" }
            return "USB 3.0"
        case 2: return "USB 2.0"
        case 1: return "USB 1.1"
        case 0: return "USB 1.0"
        default:
            if bcdUSB >= 0x0320 { return "USB 3.2" }
            if bcdUSB >= 0x0310 { return "USB 3.1" }
            if bcdUSB >= 0x0300 { return "USB 3.0" }
            return "USB 2.0"
        }
    }

    nonisolated private static func formatUSB3TransportGeneration(_ signaling: String, dataRate: String) -> String {
        let lowerRate = dataRate.lowercased()
        let lowerSig = signaling.lowercased()
        if lowerRate.contains("20") || lowerSig.contains("2x2") { return "USB 3.2 Gen 2x2" }
        if lowerRate.contains("10") || lowerSig.contains("gen 2") { return "USB 3.2 Gen 2" }
        if lowerRate.contains("5") || lowerSig.contains("gen 1") { return "USB 3.2 Gen 1" }
        return signaling.isEmpty ? "USB 3.x" : "USB 3.2 \(signaling)"
    }

    nonisolated private static func formatUSBSpeed(_ code: Int) -> String {
        switch code {
        case 5: return "20 Gbps"
        case 4: return "10 Gbps"
        case 3: return "5 Gbps"
        case 2: return "480 Mbps"
        case 1: return "12 Mbps"
        case 0: return "1.5 Mbps"
        default: return "480 Mbps"
        }
    }

    nonisolated private static func thunderboltGenerationLabel(speedCode: Int, version: Int) -> String {
        switch speedCode {
        case 0x2: return "Thunderbolt 5"
        case 0x4: return "Thunderbolt 4"
        case 0x8: return "Thunderbolt 3"
        default:
            switch version {
            case 64: return "Thunderbolt 5"
            case 32: return "Thunderbolt 4"
            case 16: return "Thunderbolt 3"
            default: return "Thunderbolt / USB4"
            }
        }
    }

    nonisolated private static func maxControllerCapability(thunderboltVersion: Int, supportedSpeedMask: Int) -> String {
        // Supported Link Speed bitmask is authoritative per-SoC tier:
        // M4 Air/base uses Type7 controller (version 64) with mask 12 (0x4|0x8 = TB4),
        // while M4 Pro/Max sets mask 14 (0x2|0x4|0x8 = TB5).
        if supportedSpeedMask & 0x2 != 0 { return "TB5" }
        if supportedSpeedMask & 0x4 != 0 { return "TB4" }
        if supportedSpeedMask & 0x8 != 0 { return "TB3" }
        switch thunderboltVersion {
        case 64: return "TB5"
        case 32: return "TB4"
        case 16: return "TB3"
        default: return "TB"
        }
    }

    nonisolated private static func thunderboltPerLaneGbps(speedCode: Int) -> Int {
        switch speedCode {
        case 0x2: return 40
        case 0x4: return 20
        case 0x8: return 10
        default: return 20
        }
    }

    nonisolated private static func decodeThunderboltWidth(_ width: Int) -> (tx: Int, rx: Int) {
        switch width {
        case 0x1: return (1, 1)
        case 0x2: return (2, 2)
        case 0x4: return (3, 1)
        case 0x8: return (1, 3)
        default: return (1, 1)
        }
    }

    // MARK: - Internal Raw Structs

    private struct RosterEntry {
        let portNumber: Int
        let portType: PortPhysicalType
        let uuid: String?
        let connectionActive: Bool
        let overcurrentCount: Int
        let liquidDetected: Bool
    }

    private struct RawHPM {
        let portNumber: Int
        let portType: PortPhysicalType
        let uuid: String
        let connectionActive: Bool
        let overcurrentCount: Int
        let liquidDetected: Bool
    }

    private struct RawCC {
        let portNumber: Int
        let portType: String
        let active: Bool
        let cableProductType: String
        let cablePDRevision: Int
    }

    private enum PhyLaneKind { case thunderbolt, displayPort, usb, idle }

    private struct RawPhy {
        let phyID: Int
        let portNumber: Int
        let lane0Transport: PhyLaneKind
        let lane1Transport: PhyLaneKind
        let usb2Active: Bool
        let dpLinkRate: String
    }

    private struct RawTB {
        let socketID: Int
        let currentLinkWidth: Int
        let currentLinkSpeed: Int
        let supportedLinkSpeed: Int
        let thunderboltVersion: Int
        var isLinkActive: Bool { currentLinkWidth > 0 && currentLinkSpeed > 0 }
    }

    private struct RawUSB3 {
        let portNumber: Int
        let active: Bool
        let dataRate: String
        let generation: String
    }

    private struct RawDP {
        let portNumber: Int
        let active: Bool
        let linkRate: String
        let laneCount: Int
    }

    private struct RawCIO {
        let portNumber: Int
        let active: Bool
        let deviceModel: String
        let deviceVendor: String
    }

    private struct RawDisplay {
        let portNumber: Int
        let productName: String
        let maxWidth: Int
        let maxHeight: Int
    }

    private struct RawUSBDevice {
        let portNumber: Int
        let productName: String
        let vendorName: String
        let speedCode: Int
        let bcdUSB: Int
        let deviceClass: Int
        let currentDrawMa: Int
        let locationID: UInt32
    }

    private struct RawPowerSourcePDO {
        let portNumber: Int
        let portType: String
        let maxWattsMw: Int
        let voltageMv: Int
        let maxCurrentMa: Int
        let hasWinningContract: Bool
    }

    private struct RawPowerOutEntry {
        let portIndex: Int
        let wattsMw: Int
        let currentMa: Int
        let adapterVoltageMv: Int
        let configuredVoltageMv: Int
        let configuredCurrentMa: Int
    }

    private struct RawSMCPortChannel {
        let channel: Int
        let normalizedUUID: String
        let present: Bool
        let volts: Double
        let amps: Double
        var watts: Double { volts * amps }
    }

    private struct RawSMCPortContract {
        let channel: Int
        let normalizedUUID: String
        let powerMw: Int
        let voltageMv: Int
        let currentMa: Int
        let label: String
    }

    // MARK: - Roster & Correlation Helpers

    nonisolated private static func buildPhysicalRoster(
        hpmPorts: [RawHPM],
        ccStates: [RawCC],
        tbBySocket: [Int: RawTB],
        phys: [RawPhy]
    ) -> [RosterEntry] {
        if !hpmPorts.isEmpty {
            return hpmPorts.map { hpm in
                RosterEntry(
                    portNumber: hpm.portNumber,
                    portType: hpm.portType,
                    uuid: hpm.uuid.isEmpty ? nil : hpm.uuid,
                    connectionActive: hpm.connectionActive,
                    overcurrentCount: hpm.overcurrentCount,
                    liquidDetected: hpm.liquidDetected
                )
            }
        }

        var entries: [RosterEntry] = []
        let socketIDs = tbBySocket.keys.sorted()
        if !socketIDs.isEmpty {
            for sid in socketIDs {
                entries.append(RosterEntry(portNumber: sid, portType: .usbC, uuid: nil, connectionActive: false, overcurrentCount: 0, liquidDetected: false))
            }
        } else {
            for p in phys {
                let num = p.portNumber > 0 ? p.portNumber : (p.phyID + 1)
                entries.append(RosterEntry(portNumber: num, portType: .usbC, uuid: nil, connectionActive: false, overcurrentCount: 0, liquidDetected: false))
            }
        }

        // Add MagSafe from CC if present when HPM roster was unavailable
        for cc in ccStates where cc.portType.lowercased().contains("magsafe") {
            entries.append(RosterEntry(portNumber: cc.portNumber, portType: .magSafe, uuid: nil, connectionActive: cc.active, overcurrentCount: 0, liquidDetected: false))
        }
        return entries
    }

    nonisolated private static func indexPhyByPort(_ phys: [RawPhy], hpmPorts: [RawHPM]) -> [Int: RawPhy] {
        var byPort: [Int: RawPhy] = [:]
        var hasDirect = false
        for p in phys where p.portNumber > 0 {
            hasDirect = true
            byPort[p.portNumber] = p
        }
        if hasDirect { return byPort }

        let usbcPorts = hpmPorts.filter { $0.portType == .usbC }.sorted { $0.portNumber < $1.portNumber }
        for (i, port) in usbcPorts.enumerated() where i < phys.count {
            byPort[port.portNumber] = phys[i]
        }
        return byPort
    }

    nonisolated private static func bestThunderboltBySocket(_ list: [RawTB]) -> [Int: RawTB] {
        var result: [Int: RawTB] = [:]
        for item in list {
            if let existing = result[item.socketID] {
                if !existing.isLinkActive && item.isLinkActive {
                    result[item.socketID] = item
                }
            } else {
                result[item.socketID] = item
            }
        }
        return result
    }

    // MARK: - IOKit Safe Iteration Helpers

    nonisolated private static func withMatchingServices(className: String, body: (io_service_t) -> Void) {
        let matching = IOServiceMatching(className)
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iter) }

        var services: [io_service_t] = []
        for _ in 0..<3 {
            services.removeAll()
            while case let s = IOIteratorNext(iter), s != 0 {
                services.append(s)
            }
            if IOIteratorIsValid(iter) != 0 {
                break
            }
            for s in services { IOObjectRelease(s) }
            services.removeAll()
            IOIteratorReset(iter)
        }

        for s in services {
            defer { IOObjectRelease(s) }
            body(s)
        }
    }

    nonisolated private static func ioProps(_ s: io_registry_entry_t) -> [String: Any]? {
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(s, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = unmanaged?.takeRetainedValue() as? [String: Any] else { return nil }
        return dict
    }

    nonisolated private static func ioProp(_ s: io_registry_entry_t, key: String) -> Any? {
        IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    nonisolated private static func ioEntryName(_ s: io_registry_entry_t) -> String? {
        var buf = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(s, &buf) == KERN_SUCCESS else { return nil }
        let len = buf.firstIndex(of: 0) ?? buf.count
        return String(decoding: buf[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    nonisolated private static func ioLocationInt(_ s: io_registry_entry_t) -> Int? {
        var buf = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetLocationInPlane(s, kIOServicePlane, &buf) == KERN_SUCCESS else { return nil }
        let len = buf.firstIndex(of: 0) ?? buf.count
        let str = String(decoding: buf[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return Int(str, radix: 16)
    }

    nonisolated private static func ioClassName(_ s: io_registry_entry_t) -> String? {
        var buf = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(s, &buf) == KERN_SUCCESS else { return nil }
        let len = buf.firstIndex(of: 0) ?? buf.count
        return String(decoding: buf[..<len].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    nonisolated private static func ioParentProp(_ s: io_registry_entry_t, key: String) -> Any? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(s, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        return ioProp(parent, key: key)
    }

    nonisolated private static func ioFirstAncestorString(_ s: io_registry_entry_t, key: String, maxLevels: Int) -> String? {
        var current = s
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }
        for _ in 0...maxLevels {
            if let val = ioProp(current, key: key) as? String, !val.isEmpty {
                return val
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(current)
            current = parent
        }
        return nil
    }

    nonisolated private static func ioFirstAncestorDataInt(_ s: io_registry_entry_t, key: String, maxLevels: Int) -> Int? {
        var current = s
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }
        for _ in 0...maxLevels {
            if let val = parseDataInt(ioProp(current, key: key)) {
                return val
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(current)
            current = parent
        }
        return nil
    }

    nonisolated private static func ioHPMUUID(_ s: io_registry_entry_t, maxDepth: Int = 10) -> String {
        var current = s
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }
        for _ in 0..<maxDepth {
            if let cls = ioClassName(current), cls == "AppleHPMDevice" || cls.hasPrefix("AppleHPMDeviceHAL") {
                return (ioProp(current, key: "UUID") as? String) ?? ""
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { return "" }
            IOObjectRelease(current)
            current = parent
        }
        return ""
    }

    nonisolated private static func parseDataInt(_ value: Any?) -> Int? {
        guard let data = value as? Data, data.count >= 4 else { return nil }
        let raw = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return Int(UInt32(littleEndian: raw))
    }

    nonisolated private static func parseInt(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let i = v as? Int { return i }
        if let s = v as? String, let i = Int(s) { return i }
        return 0
    }

    nonisolated private static func parseUInt32(_ v: Any?) -> UInt32 {
        (v as? NSNumber)?.uint32Value ?? 0
    }

    nonisolated private static func parseBool(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return false
    }

    nonisolated private static func usbCPortNumber(fromPath path: String) -> Int? {
        guard let leaf = path.split(separator: "/").last else { return nil }
        let parts = leaf.split(separator: "@")
        guard parts.count == 2, parts[0] == "Port-USB-C" else { return nil }
        guard let num = Int(parts[1], radix: 16), num > 0 else { return nil }
        return num
    }

    // MARK: - Individual Registry Readers

    nonisolated private static func readHPMPorts() -> [RawHPM] {
        var map: [String: RawHPM] = [:]
        withMatchingServices(className: "IOAccessoryManager") { service in
            guard let name = ioEntryName(service), name.hasPrefix("Port-"),
                  let props = ioProps(service) else { return }

            let typeDesc = (props["PortTypeDescription"] as? String) ?? ""
            let portType: PortPhysicalType
            if typeDesc == "USB-C" {
                portType = .usbC
            } else if typeDesc.hasPrefix("MagSafe") {
                portType = .magSafe
            } else {
                return
            }

            if let builtIn = props["BuiltIn"], !parseBool(builtIn) { return }
            guard let portNumber = ioLocationInt(service) ?? (props["PortNumber"] as? Int), portNumber > 0 else { return }

            let entry = RawHPM(
                portNumber: portNumber,
                portType: portType,
                uuid: ioHPMUUID(service),
                connectionActive: parseBool(props["ConnectionActive"]),
                overcurrentCount: parseInt(props["Overcurrent Count"]),
                liquidDetected: parseBool(props["LDCM_LiquidDetected"])
            )

            let key = "\(portType.rawValue):\(portNumber)"
            if let existing = map[key], existing.uuid.isEmpty, !entry.uuid.isEmpty {
                map[key] = entry
            } else if map[key] == nil {
                map[key] = entry
            }
        }
        return map.values.sorted { ($0.portNumber, $0.portType.rawValue) < ($1.portNumber, $1.portType.rawValue) }
    }

    nonisolated private static func readCCStates() -> [RawCC] {
        var map: [String: RawCC] = [:]
        withMatchingServices(className: "IOPortTransportStateCC") { service in
            guard let props = ioProps(service) else { return }
            let portNumber = parseInt(props["ParentBuiltInPortNumber"])
            guard portNumber > 0 else { return }
            let portType = (props["ParentPortTypeDescription"] as? String) ?? ""
            let active = parseBool(props["Active"])

            // Inspect SOP' child for cable type & PD spec revision
            var cableType = ""
            var pdRev = 0
            var iter: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(service, kIOServicePlane, &iter) == KERN_SUCCESS {
                defer { IOObjectRelease(iter) }
                while case let child = IOIteratorNext(iter), child != 0 {
                    defer { IOObjectRelease(child) }
                    if let cProps = ioProps(child),
                       (cProps["ComponentName"] as? String) == "SOP'" {
                        let meta = (cProps["Metadata"] as? [String: Any]) ?? [:]
                        cableType = (meta["Product Type Description"] as? String) ?? ""
                        pdRev = parseInt(cProps["Specification Revision"])
                        break
                    }
                }
            }

            let key = "\(portType):\(portNumber)"
            if map[key] == nil {
                map[key] = RawCC(
                    portNumber: portNumber,
                    portType: portType,
                    active: active,
                    cableProductType: cableType,
                    cablePDRevision: pdRev
                )
            }
        }
        return Array(map.values)
    }

    nonisolated private static func parsePhyLaneKind(_ s: String) -> PhyLaneKind {
        let l = s.lowercased()
        if l.isEmpty { return .idle }
        if l.contains("cio") || l.contains("thunderbolt") || l.contains("usb4") { return .thunderbolt }
        if l.contains("displayport") || l == "dp" { return .displayPort }
        if l.contains("usb") { return .usb }
        return .idle
    }

    nonisolated private static func readPhyStates() -> [RawPhy] {
        var results: [RawPhy] = []
        withMatchingServices(className: "AppleTypeCPhy") { service in
            guard let props = ioProps(service) else { return }
            let portNum = parseDataInt(ioParentProp(service, key: "port-number")) ?? 0
            let lanes = (props["AppleTypeCPhyLane"] as? [String: Any]) ?? [:]
            let l0 = (lanes["Lane 0"] as? [String: Any]) ?? [:]
            let l1 = (lanes["Lane 1"] as? [String: Any]) ?? [:]
            let usb2 = (props["AppleTypeCPhyUSB2"] as? [String: Any]) ?? [:]
            let dpDict = (props["AppleTypeCPhyDisplayPortPclk"] as? [String: Any]) ?? [:]

            var dpRate = ""
            for i in 0..<4 {
                if let child = dpDict["PCLK \(i)"] as? [String: Any],
                   let r = child["Link Rate"] as? String, !r.isEmpty {
                    dpRate = r
                    break
                }
            }

            results.append(RawPhy(
                phyID: parseInt(props["AppleTypeCPhyID"]),
                portNumber: portNum,
                lane0Transport: parsePhyLaneKind((l0["Transport"] as? String) ?? ""),
                lane1Transport: parsePhyLaneKind((l1["Transport"] as? String) ?? ""),
                usb2Active: !((usb2["Transport"] as? String) ?? "").isEmpty,
                dpLinkRate: dpRate
            ))
        }
        return results.sorted { $0.phyID < $1.phyID }
    }

    nonisolated private static func readThunderboltPorts() -> [RawTB] {
        var results: [RawTB] = []
        withMatchingServices(className: "IOThunderboltPort") { service in
            guard let props = ioProps(service),
                  (props["Description"] as? String) == "Thunderbolt Port",
                  let socketStr = props["Socket ID"] as? String,
                  let socketID = Int(socketStr), socketID > 0 else { return }

            results.append(RawTB(
                socketID: socketID,
                currentLinkWidth: parseInt(props["Current Link Width"]),
                currentLinkSpeed: parseInt(props["Current Link Speed"]),
                supportedLinkSpeed: parseInt(props["Supported Link Speed"]),
                thunderboltVersion: parseInt(props["Thunderbolt Version"])
            ))
        }
        return results
    }

    nonisolated private static func readUSB3Transports() -> [RawUSB3] {
        var results: [RawUSB3] = []
        withMatchingServices(className: "IOPortTransportStateUSB3") { service in
            guard let props = ioProps(service) else { return }
            let portNum = parseInt(props["ParentBuiltInPortNumber"])
            guard portNum > 0 else { return }
            results.append(RawUSB3(
                portNumber: portNum,
                active: parseBool(props["Active"]),
                dataRate: (props["DataRateDescription"] as? String) ?? "",
                generation: (props["SuperSpeedSignalingDescription"] as? String) ?? ""
            ))
        }
        return results
    }

    nonisolated private static func readDPTransports() -> [RawDP] {
        var results: [RawDP] = []
        withMatchingServices(className: "IOPortTransportStateDisplayPort") { service in
            guard let props = ioProps(service) else { return }
            let portNum = parseInt(props["ParentBuiltInPortNumber"])
            guard portNum > 0 else { return }
            results.append(RawDP(
                portNumber: portNum,
                active: parseBool(props["Active"]),
                linkRate: (props["LinkRateDescription"] as? String) ?? "",
                laneCount: parseInt(props["LaneCount"])
            ))
        }
        return results
    }

    nonisolated private static func readCIOTransports() -> [RawCIO] {
        var results: [RawCIO] = []
        withMatchingServices(className: "IOPortTransportStateCIO") { service in
            guard let props = ioProps(service) else { return }
            let portNum = parseInt(props["ParentBuiltInPortNumber"])
            guard portNum > 0 else { return }
            results.append(RawCIO(
                portNumber: portNum,
                active: parseBool(props["Active"]),
                deviceModel: (props["Device Model Name"] as? String) ?? "",
                deviceVendor: (props["Device Vendor Name"] as? String) ?? ""
            ))
        }
        return results
    }

    nonisolated private static func readDisplays() -> [RawDisplay] {
        var results: [RawDisplay] = []
        withMatchingServices(className: "AppleATCDPAltModePort") { service in
            guard let props = ioProps(service),
                  let hints = props["DisplayHints"] as? [String: Any],
                  let productName = hints["ProductName"] as? String, !productName.isEmpty else { return }
            let portNum = parseDataInt(ioParentProp(service, key: "port-number")) ?? 0
            guard portNum > 0 else { return }
            results.append(RawDisplay(
                portNumber: portNum,
                productName: productName,
                maxWidth: parseInt(hints["MaxW"]),
                maxHeight: parseInt(hints["MaxH"])
            ))
        }
        return results
    }

    nonisolated private static func readUSBDevices() -> [RawUSBDevice] {
        var results: [RawUSBDevice] = []
        var seenLocations = Set<UInt32>()

        withMatchingServices(className: "IOUSBHostDevice") { service in
            guard let props = ioProps(service),
                  let productName = props["USB Product Name"] as? String, !productName.isEmpty else { return }

            let locationID = parseUInt32(props["locationID"])
            guard locationID > 0, !seenLocations.contains(locationID) else { return }
            seenLocations.insert(locationID)

            guard let portNumber = ioFirstAncestorString(service, key: "UsbIOPort", maxLevels: 15)
                .flatMap(usbCPortNumber(fromPath:))
                ?? ioFirstAncestorDataInt(service, key: "port-number", maxLevels: 10),
                  portNumber > 0 else { return }

            results.append(RawUSBDevice(
                portNumber: portNumber,
                productName: productName,
                vendorName: (props["USB Vendor Name"] as? String) ?? "",
                speedCode: parseInt(props["Device Speed"]),
                bcdUSB: parseInt(props["bcdUSB"]),
                deviceClass: parseInt(props["bDeviceClass"]),
                currentDrawMa: parseInt(props["UsbPowerSinkAllocation"]),
                locationID: locationID
            ))
        }
        return results
    }

    nonisolated private static func readUSBPortLinkErrorCount(forPortNumber portNumber: Int) -> Int {
        var maxErrors = 0
        withMatchingServices(className: "AppleUSBHostPort") { service in
            guard let props = ioProps(service) else { return }
            let pNum: Int?
            if let path = props["UsbIOPort"] as? String, let parsed = usbCPortNumber(fromPath: path) {
                pNum = parsed
            } else {
                pNum = ioFirstAncestorDataInt(service, key: "port-number", maxLevels: 6)
            }
            guard pNum == portNumber else { return }
            if let stats = props["port-statistics"] as? [String: Any] {
                let err = parseInt(stats["kPortStatUSB3LinkFailureCount"])
                maxErrors = max(maxErrors, err)
            }
        }
        return maxErrors
    }

    nonisolated private static func readUSBPDIncomingSources() -> [RawPowerSourcePDO] {
        var results: [RawPowerSourcePDO] = []
        withMatchingServices(className: "IOPortFeaturePowerSource") { service in
            guard let props = ioProps(service),
                  (props["PowerSourceName"] as? String) == "USB-PD" else { return }

            let portType = (props["ParentPortTypeDescription"] as? String) ?? ""
            let portNum = parseInt(props["ParentBuiltInPortNumber"])
            guard portNum > 0 else { return }

            var pdo = (props["WinningPowerSourceOption"] as? [String: Any]) ?? [:]
            let hasWinning = !pdo.isEmpty
            if pdo.isEmpty, let options = props["PowerSourceOptions"] as? [[String: Any]] {
                var bestWatts = 0
                for opt in options {
                    let mw = parseInt(opt["Max Power (mW)"])
                    if mw > bestWatts {
                        bestWatts = mw
                        pdo = opt
                    }
                }
            }

            let maxMw = parseInt(pdo["Max Power (mW)"])
            results.append(RawPowerSourcePDO(
                portNumber: portNum,
                portType: portType,
                maxWattsMw: maxMw,
                voltageMv: parseInt(pdo["Voltage (mV)"]),
                maxCurrentMa: parseInt(pdo["Max Current (mA)"]),
                hasWinningContract: hasWinning && maxMw > 0
            ))
        }
        return results
    }

    nonisolated private static func readBatteryPowerOutDetails() -> [RawPowerOutEntry] {
        var results: [RawPowerOutEntry] = []
        withMatchingServices(className: "AppleSmartBattery") { service in
            guard let raw = ioProp(service, key: "PowerOutDetails"),
                  let list = raw as? [[String: Any]] else { return }
            for dict in list {
                results.append(RawPowerOutEntry(
                    portIndex: parseInt(dict["PortIndex"]),
                    wattsMw: parseInt(dict["Watts"]),
                    currentMa: parseInt(dict["Current"]),
                    adapterVoltageMv: parseInt(dict["AdapterVoltage"]),
                    configuredVoltageMv: parseInt(dict["ConfiguredVoltage"]),
                    configuredCurrentMa: parseInt(dict["ConfiguredCurrent"])
                ))
            }
        }
        return results
    }

    // MARK: - Unprivileged AppleSMC Reader (D1..D4 Port Rails)

    private final class SMCPortClient: @unchecked Sendable {
        private struct SMCParamStruct {
            var key: UInt32 = 0
            var vers: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
            var pLimitData: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
            var keyInfo: (UInt32, UInt32, UInt8) = (0, 0, 0)
            var padding: UInt16 = 0
            var result: UInt8 = 0
            var status: UInt8 = 0
            var data8: UInt8 = 0
            var data32: UInt32 = 0
            var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
                0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
            )
        }

        private var connection: io_connect_t = 0
        private let lock = NSLock()
        private var keySizeCache: [UInt32: UInt32] = [:]

        deinit {
            lock.lock()
            defer { lock.unlock() }
            if connection != 0 {
                IOServiceClose(connection)
                connection = 0
            }
        }

        private func openLocked() -> Bool {
            if connection != 0 { return true }
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
            guard service != 0 else { return false }
            defer { IOObjectRelease(service) }
            var conn: io_connect_t = 0
            guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return false }
            connection = conn
            return true
        }

        func readPortChannels() -> [RawSMCPortChannel] {
            lock.lock()
            defer { lock.unlock() }
            guard openLocked() else { return [] }

            var results: [RawSMCPortChannel] = []
            for idx in 1...4 {
                guard let uiBytes = readKeyLocked("D\(idx)UI"),
                      let uuidHex = decodeUUID(uiBytes), !uuidHex.isEmpty else { continue }
                let present = (readKeyLocked("D\(idx)PR")?.first ?? 0) >= 1
                let volts = Double(readKeyLocked("D\(idx)JV").flatMap(decodeFloat) ?? 0)
                let amps = Double(readKeyLocked("D\(idx)JI").flatMap(decodeFloat) ?? 0)
                results.append(RawSMCPortChannel(
                    channel: idx,
                    normalizedUUID: uuidHex,
                    present: present,
                    volts: max(0, volts),
                    amps: max(0, amps)
                ))
            }
            return results
        }

        func readPortContracts() -> [RawSMCPortContract] {
            lock.lock()
            defer { lock.unlock() }
            guard openLocked() else { return [] }

            var results: [RawSMCPortContract] = []
            for idx in 1...4 {
                guard let uiBytes = readKeyLocked("D\(idx)UI"),
                      let uuidHex = decodeUUID(uiBytes), !uuidHex.isEmpty else { continue }
                let powerMw = readKeyLocked("D\(idx)MP").flatMap(decodeBigEndianInt) ?? 0
                guard powerMw > 0 else { continue }
                let voltageMv = readKeyLocked("D\(idx)MV").flatMap(decodeBigEndianInt) ?? 0
                let currentMa = readKeyLocked("D\(idx)MI").flatMap(decodeBigEndianInt) ?? 0
                let label = readKeyLocked("D\(idx)DE").map(decodeString) ?? ""
                results.append(RawSMCPortContract(
                    channel: idx,
                    normalizedUUID: uuidHex,
                    powerMw: powerMw,
                    voltageMv: voltageMv,
                    currentMa: currentMa,
                    label: label
                ))
            }
            return results
        }

        private func fourCC(_ name: String) -> UInt32 {
            var res: UInt32 = 0
            for b in name.utf8.prefix(4) { res = (res << 8) | UInt32(b) }
            return res
        }

        private func readKeyLocked(_ name: String) -> [UInt8]? {
            let keyCode = fourCC(name)
            let dataSize: UInt32
            if let cached = keySizeCache[keyCode] {
                dataSize = cached
            } else {
                var infoIn = SMCParamStruct()
                infoIn.key = keyCode
                infoIn.data8 = 9 // SMC_CMD_READ_KEYINFO
                var infoOut = SMCParamStruct()
                var outSize = MemoryLayout<SMCParamStruct>.stride
                guard IOConnectCallStructMethod(connection, 2, &infoIn, MemoryLayout<SMCParamStruct>.stride, &infoOut, &outSize) == KERN_SUCCESS,
                      infoOut.result == 0,
                      infoOut.keyInfo.0 > 0, infoOut.keyInfo.0 <= 32 else { return nil }
                dataSize = infoOut.keyInfo.0
                keySizeCache[keyCode] = dataSize
            }

            var readIn = SMCParamStruct()
            readIn.key = keyCode
            readIn.keyInfo.0 = dataSize
            readIn.data8 = 5 // SMC_CMD_READ_BYTES
            var readOut = SMCParamStruct()
            var readOutSize = MemoryLayout<SMCParamStruct>.stride
            guard IOConnectCallStructMethod(connection, 2, &readIn, MemoryLayout<SMCParamStruct>.stride, &readOut, &readOutSize) == KERN_SUCCESS,
                  readOut.result == 0 else { return nil }

            return withUnsafeBytes(of: readOut.bytes) { Array($0.prefix(Int(dataSize))) }
        }

        private func decodeUUID(_ bytes: [UInt8]) -> String? {
            guard bytes.count >= 16 else { return nil }
            let hex = bytes.prefix(16).map { String(format: "%02x", $0) }.joined()
            return hex == String(repeating: "0", count: 32) ? nil : hex
        }

        private func decodeFloat(_ bytes: [UInt8]) -> Float? {
            guard bytes.count >= 4 else { return nil }
            let bits = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
            let value = Float(bitPattern: bits)
            return value.isFinite ? value : nil
        }

        private func decodeBigEndianInt(_ bytes: [UInt8]) -> Int? {
            guard !bytes.isEmpty, bytes.count <= 8 else { return nil }
            let value = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            return Int(exactly: value)
        }

        private func decodeString(_ bytes: [UInt8]) -> String {
            let trimmed = bytes.prefix { $0 != 0 }
            return String(decoding: trimmed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
