import Foundation

/// Physical connector family for a monitored port
public enum PortPhysicalType: String, Sendable, Equatable {
    case usbC = "USB-C"
    case magSafe = "MagSafe 3"
}

/// High-level active transport/mode on a port
public enum PortConnectionCategory: String, Sendable, Equatable {
    case thunderbolt = "Thunderbolt"
    case displayPort = "DisplayPort"
    case usb = "USB"
    case charging = "Charging"
    case idle = "Idle"
}

/// Power flow direction relative to this Mac
public enum PortPowerDirection: Sendable, Equatable {
    case incoming   // Charger / powered dock supplying the Mac
    case outgoing   // Mac powering a peripheral (SSD, iPhone, hub, etc.)
    case none
}

/// Per-port electrical & USB-PD power metrics
public struct PortPowerMetrics: Sendable, Equatable {
    public let watts: Double
    public let voltageVolts: Double
    public let currentAmps: Double
    public let contractWatts: Double?
    public let contractVoltageVolts: Double?
    public let contractCurrentAmps: Double?
    public let direction: PortPowerDirection
    public let isEstimated: Bool

    public init(
        watts: Double,
        voltageVolts: Double = 0,
        currentAmps: Double = 0,
        contractWatts: Double? = nil,
        contractVoltageVolts: Double? = nil,
        contractCurrentAmps: Double? = nil,
        direction: PortPowerDirection,
        isEstimated: Bool = false
    ) {
        self.watts = watts
        self.voltageVolts = voltageVolts
        self.currentAmps = currentAmps
        self.contractWatts = contractWatts
        self.contractVoltageVolts = contractVoltageVolts
        self.contractCurrentAmps = contractCurrentAmps
        self.direction = direction
        self.isEstimated = isEstimated
    }

    public var compactWattsLabel: String {
        let prefix = isEstimated ? "~" : ""
        switch direction {
        case .incoming:
            return String(format: "%@%.1fW In", prefix, watts)
        case .outgoing:
            return String(format: "%@%.1fW Out", prefix, watts)
        case .none:
            return "—"
        }
    }
}

/// Individual USB device attached behind a Type-C port (direct or via hub)
public struct USBAttachedDevice: Identifiable, Sendable, Equatable {
    public var id: UInt32 { locationID }
    public let locationID: UInt32
    public let productName: String
    public let vendorName: String
    public let generationLabel: String   // e.g. "USB 3.2 Gen 2", "USB 2.0"
    public let speedLabel: String        // e.g. "10 Gbps", "480 Mbps"
    public let speedRank: Int            // Higher = faster (0...5)
    public let allocatedCurrentMa: Int   // UsbPowerSinkAllocation (mA)
    public let isHub: Bool

    public init(
        locationID: UInt32,
        productName: String,
        vendorName: String,
        generationLabel: String,
        speedLabel: String,
        speedRank: Int,
        allocatedCurrentMa: Int,
        isHub: Bool
    ) {
        self.locationID = locationID
        self.productName = productName
        self.vendorName = vendorName
        self.generationLabel = generationLabel
        self.speedLabel = speedLabel
        self.speedRank = speedRank
        self.allocatedCurrentMa = allocatedCurrentMa
        self.isHub = isHub
    }
}

/// Complete correlated live state of a single physical USB-C or MagSafe port
public struct TypeCPortInfo: Identifiable, Sendable, Equatable {
    public let id: Int
    public let portNumber: Int
    public let portType: PortPhysicalType
    public let uuid: String?
    public let maxControllerGeneration: String?  // e.g. "TB4", "TB5", "TB3"

    public let isConnected: Bool
    public let category: PortConnectionCategory
    public let deviceName: String?
    public let vendorName: String?
    public let generationLabel: String?          // e.g. "USB 3.2 Gen 2", "Thunderbolt 4", "USB 2.0", "USB-PD"
    public let speedLabel: String?               // e.g. "10 Gbps", "40 Gbps", "480 Mbps"
    public let displayResolution: String?        // e.g. "3840 × 2160"
    public let cableDescription: String?         // e.g. "Active Cable (PD 3.0)"
    public let power: PortPowerMetrics?
    public let attachedDevices: [USBAttachedDevice]

    // Port reliability & safety signals
    public let overcurrentCount: Int
    public let linkErrorCount: Int
    public let liquidDetected: Bool

    public init(
        id: Int,
        portNumber: Int,
        portType: PortPhysicalType,
        uuid: String? = nil,
        maxControllerGeneration: String? = nil,
        isConnected: Bool = false,
        category: PortConnectionCategory = .idle,
        deviceName: String? = nil,
        vendorName: String? = nil,
        generationLabel: String? = nil,
        speedLabel: String? = nil,
        displayResolution: String? = nil,
        cableDescription: String? = nil,
        power: PortPowerMetrics? = nil,
        attachedDevices: [USBAttachedDevice] = [],
        overcurrentCount: Int = 0,
        linkErrorCount: Int = 0,
        liquidDetected: Bool = false
    ) {
        self.id = id
        self.portNumber = portNumber
        self.portType = portType
        self.uuid = uuid
        self.maxControllerGeneration = maxControllerGeneration
        self.isConnected = isConnected
        self.category = category
        self.deviceName = deviceName
        self.vendorName = vendorName
        self.generationLabel = generationLabel
        self.speedLabel = speedLabel
        self.displayResolution = displayResolution
        self.cableDescription = cableDescription
        self.power = power
        self.attachedDevices = attachedDevices
        self.overcurrentCount = overcurrentCount
        self.linkErrorCount = linkErrorCount
        self.liquidDetected = liquidDetected
    }

    public var displayTitle: String {
        switch portType {
        case .usbC:
            return "Port \(portNumber)"
        case .magSafe:
            return "MagSafe"
        }
    }

    public var fullDisplayTitle: String {
        switch portType {
        case .usbC:
            return "USB-C Port \(portNumber)"
        case .magSafe:
            return "MagSafe 3"
        }
    }

    /// Concise summary of connected device generation & speed for home screen rows
    public var homeSummaryLabel: String {
        if !isConnected || category == .idle {
            return "Idle"
        }
        if let gen = generationLabel, !gen.isEmpty {
            if let spd = speedLabel, !spd.isEmpty {
                return "\(gen) · \(spd)"
            }
            return gen
        }
        if let name = deviceName, !name.isEmpty {
            return name
        }
        return category.rawValue
    }
}
