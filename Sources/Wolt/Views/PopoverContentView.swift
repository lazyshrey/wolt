import SwiftUI

enum PopoverPage {
    case home
    case ports
    case health
    case settings
}

@MainActor
public struct PopoverContentView: View {
    @ObservedObject var powerService: PowerService
    @ObservedObject var settings: AppSettings
    
    @State private var activePage: PopoverPage = .home
    
    public init() {
        self.powerService = PowerService.shared
        self.settings = AppSettings.shared
    }
    
    public init(powerService: PowerService, settings: AppSettings) {
        self.powerService = powerService
        self.settings = settings
    }
    
    public var body: some View {
        let t = powerService.telemetry
        let isCharging = t.batteryPowerWatts > 0.05
        let isAssisting = t.batteryPowerWatts < -0.5 && (t.chargerInputWatts < t.systemLoadWatts - 0.5 || t.chargerInputWatts <= 0.5)
        
        ZStack {
            switch activePage {
            case .home:
                homeView(t: t, isCharging: isCharging, isAssisting: isAssisting)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(x: -16)),
                        removal: .opacity.combined(with: .offset(x: -16))
                    ))
            case .ports:
                portsView()
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(x: 16)),
                        removal: .opacity.combined(with: .offset(x: 16))
                    ))
            case .health:
                healthView(t: t)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(x: 16)),
                        removal: .opacity.combined(with: .offset(x: 16))
                    ))
            case .settings:
                settingsView()
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(x: 16)),
                        removal: .opacity.combined(with: .offset(x: 16))
                    ))
            }
        }
        .frame(width: 270)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: activePage)
        .onAppear {
            powerService.setWindowVisible(true)
        }
        .onDisappear {
            powerService.setWindowVisible(false)
        }
    }
    
    // ─────────────────────────────────────────────────────────────────────────
    // 1. HOME SCREEN (Clean Reference Layout)
    // ─────────────────────────────────────────────────────────────────────────
    private func homeView(t: BatteryTelemetry, isCharging: Bool, isAssisting: Bool) -> some View {
        VStack(spacing: 0) {
            // SECTION 1: BATTERY HEADER & LOW POWER TOGGLE
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(t.percentage)")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                    Text("%")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                    
                    Spacer()
                    
                    // Home Screen Quick Low Power Mode Button
                    Button {
                        powerService.toggleLowPowerMode()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: powerService.isLowPowerMode ? "leaf.fill" : "leaf")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(powerService.isLowPowerMode ? "Low Power" : "Low Power")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(powerService.isLowPowerMode ? Color.yellow : Color.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(powerService.isLowPowerMode ? Color.yellow.opacity(0.16) : Color.primary.opacity(0.06))
                        .clipShape(Capsule())
                        .overlay(
                            Capsule()
                                .stroke(powerService.isLowPowerMode ? Color.yellow.opacity(0.35) : Color.clear, lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Low Power Mode")
                    
                    if t.isPluggedIn {
                        Text(t.isCharging ? "Charging" : (t.percentage >= 95 ? "Full" : "Plugged In"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(t.isCharging ? .green : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(t.isCharging ? Color.green.opacity(0.12) : Color.primary.opacity(0.06))
                            .clipShape(Capsule())
                    }
                }
                
                Text(t.isPluggedIn ? "Connected to Power" : (powerService.isLowPowerMode ? "Running in Low Power Mode" : "Running on Battery Power"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                
                // Horizontal Battery Level Bar (Capsule Track)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                            .frame(height: 6.5)
                        
                        let pct = CGFloat(max(0.02, min(1.0, Double(t.percentage) / 100.0)))
                        let barColor: Color = {
                            if t.isCharging { return .green }
                            if powerService.isLowPowerMode { return .yellow }
                            if t.percentage <= 20 { return .red }
                            return .primary.opacity(0.8)
                        }()
                        
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(6.5, geo.size.width * pct), height: 6.5)
                    }
                }
                .frame(height: 6.5)
                .padding(.top, 2)
                
                // Remaining Time or Bypass State (Clean, non-repeating)
                Text(t.isPluggedIn && !t.isCharging ? "Power bypass active" : t.timeRemainingDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)
            
            Divider().opacity(0.5)
            
            // SECTION 2: POWER & POWER SOURCE
            VStack(spacing: 8) {
                // Power Row
                HStack {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.blue)
                            .frame(width: 14)
                        Text("Power")
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                    }
                    
                    Spacer()
                    
                    let powerWatts = t.isPluggedIn ? t.chargerInputWatts : (t.systemLoadWatts > 0 ? t.systemLoadWatts : t.liveWatts)
                    Text(String(format: "%.1f W", powerWatts))
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                }
                
                // Power Source Row
                HStack {
                    HStack(spacing: 8) {
                        Image(systemName: t.isPluggedIn ? "powerplug.fill" : "battery.100percent")
                            .font(.system(size: 11))
                            .foregroundStyle(t.isPluggedIn ? .green : .secondary)
                            .frame(width: 14)
                        Text("Power Source")
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                    }
                    
                    Spacer()
                    
                    Text(t.isPluggedIn ? t.adapter.name : "Battery")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            
            // SECTION 2B: TYPE-C PORTS LIST (Below Power & Power Source)
            if !powerService.ports.isEmpty {
                Divider().opacity(0.5)
                typeCPortsHomeSection(ports: powerService.ports)
            }
            
            // SECTION 3: POWER DISTRIBUTION (When Plugged In)
            if t.isPluggedIn {
                Divider().opacity(0.5)
                
                VStack(spacing: 7) {
                    HStack {
                        Text("Power Distribution")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Total: \(String(format: "%.1fW", max(t.chargerInputWatts, t.systemLoadWatts + max(0, t.batteryPowerWatts))))")
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    
                    // Dual Proportion Bar
                    GeometryReader { geo in
                        HStack(spacing: 2) {
                            if isCharging {
                                let total = max(1.0, max(t.chargerInputWatts, t.batteryPowerWatts + t.systemLoadWatts))
                                let battFraction = max(0.04, min(0.96, t.batteryPowerWatts / total))
                                let sysFraction = max(0.04, 1.0 - battFraction)
                                
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.green)
                                    .frame(width: max(4, geo.size.width * CGFloat(battFraction)))
                                
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.blue)
                                    .frame(width: max(4, geo.size.width * CGFloat(sysFraction)))
                            } else if isAssisting {
                                let total = max(0.5, t.systemLoadWatts)
                                let wallFraction = max(0.0, min(1.0, t.chargerInputWatts / total))
                                let battFraction = max(0.0, min(1.0, abs(t.batteryPowerWatts) / total))
                                
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.blue)
                                    .frame(width: max(4, geo.size.width * CGFloat(wallFraction)))
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.orange)
                                    .frame(width: max(4, geo.size.width * CGFloat(battFraction)))
                            } else {
                                // Hardware Bypass: 100% wall
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.blue)
                                    .frame(width: geo.size.width)
                            }
                        }
                    }
                    .frame(height: 5)
                    .animation(.smooth(duration: 0.35), value: t.chargerInputWatts)
                    .animation(.smooth(duration: 0.35), value: t.batteryPowerWatts)
                    
                    // Distribution Labels
                    HStack {
                        if isCharging {
                            HStack(spacing: 4) {
                                Circle().fill(Color.green).frame(width: 5, height: 5)
                                Text("Battery +\(String(format: "%.1fW", abs(t.batteryPowerWatts)))")
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                Circle().fill(Color.blue).frame(width: 5, height: 5)
                                Text("System \(String(format: "%.1fW", t.systemLoadWatts))")
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.blue)
                            }
                        } else if isAssisting {
                            HStack(spacing: 4) {
                                Circle().fill(Color.blue).frame(width: 5, height: 5)
                                Text("Wall \(String(format: "%.1fW", t.chargerInputWatts))")
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.blue)
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                Circle().fill(Color.orange).frame(width: 5, height: 5)
                                Text("Battery -\(String(format: "%.1fW", abs(t.batteryPowerWatts)))")
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.orange)
                            }
                        } else {
                            HStack(spacing: 4) {
                                Circle().fill(Color.blue).frame(width: 5, height: 5)
                                Text("System \(String(format: "%.1fW", t.systemLoadWatts)) (100% Wall Power)")
                                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            
            Divider().opacity(0.5)
            
            // SECTION 4: TEMPERATURE & HEALTH PAGE NAVIGATION
            VStack(spacing: 6) {
                // Temperature Row (Always visible on home screen)
                HStack {
                    HStack(spacing: 8) {
                        Image(systemName: "thermometer.medium")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text("Temperature")
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                    }
                    Spacer()
                    Text(String(format: "%.1f °C", t.temperatureCelsius))
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                
                // Dedicated Health Page Link Row
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        activePage = .health
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "heart")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text("Battery Health & Details")
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(Int(t.healthPercentage))%")
                            .font(.system(size: 11.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 6)
            
            Divider().opacity(0.5)
            
            // SECTION 5: SETTINGS BUTTON
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    activePage = .settings
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text("Settings...")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
    
    // ─────────────────────────────────────────────────────────────────────────
    // HOME SECTION: TYPE-C PORTS SUMMARY & LIVE METER
    // ─────────────────────────────────────────────────────────────────────────
    private func typeCPortsHomeSection(ports: [TypeCPortInfo]) -> some View {
        let usbCPorts = ports.filter { $0.portType == .usbC }
        let displayedPorts = usbCPorts.isEmpty ? ports : usbCPorts
        let activeCount = displayedPorts.filter(\.isConnected).count
        
        return VStack(spacing: 6) {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    activePage = .ports
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "cable.connector")
                        .font(.system(size: 11))
                        .foregroundStyle(activeCount > 0 ? .blue : .secondary)
                        .frame(width: 14)
                    Text("Type-C Ports")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(activeCount > 0 ? "\(activeCount)/\(displayedPorts.count) Active" : "Idle")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(activeCount > 0 ? Color.blue : Color.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            
            VStack(spacing: 5) {
                ForEach(displayedPorts) { port in
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            activePage = .ports
                        }
                    } label: {
                        HStack(alignment: .center, spacing: 6) {
                            Circle()
                                .fill(portColor(for: port))
                                .frame(width: 5.5, height: 5.5)
                            
                            if port.isConnected {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(port.displayTitle)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.primary)
                                        if let device = port.deviceName, !device.isEmpty {
                                            Text("· \(device)")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                    }
                                    Text(port.homeSummaryLabel)
                                        .font(.system(size: 9.5, design: .rounded))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                                
                                Spacer(minLength: 4)
                                
                                Text(port.power?.compactWattsLabel ?? "0.0W")
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .foregroundStyle(portPowerColor(port.power))
                            } else {
                                Text(port.displayTitle)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                if let maxGen = port.maxControllerGeneration {
                                    Text(maxGen)
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.05))
                                        .clipShape(RoundedRectangle(cornerRadius: 3))
                                }
                                Spacer()
                                Text("Idle")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.leading, 22)
                        .padding(.vertical, 1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
    
    private func pageHeader(title: String) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        activePage = .home
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Back")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                
                Spacer()
                
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                
                Spacer()
                
                Text("Back").font(.system(size: 12)).opacity(0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            
            Divider().opacity(0.5)
        }
    }
    
    // ─────────────────────────────────────────────────────────────────────────
    // DEDICATED TYPE-C PORTS & POWER METER PAGE
    // ─────────────────────────────────────────────────────────────────────────
    private func portsView() -> some View {
        let ports = powerService.ports
        let activeCount = ports.filter(\.isConnected).count
        let totalIn = ports.reduce(0.0) { $0 + ($1.power?.direction == .incoming ? $1.power!.watts : 0.0) }
        let totalOut = ports.reduce(0.0) { $0 + ($1.power?.direction == .outgoing ? $1.power!.watts : 0.0) }
        
        return VStack(spacing: 0) {
            pageHeader(title: "Type-C Ports")
            
            // Summary Bar
            HStack {
                Text("\(activeCount)/\(ports.count) Active")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if totalIn > 0.05 || totalOut > 0.05 {
                    HStack(spacing: 6) {
                        if totalIn > 0.05 {
                            Text(String(format: "%.1fW In", totalIn))
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.green)
                        }
                        if totalOut > 0.05 {
                            Text(String(format: "%.1fW Out", totalOut))
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.blue)
                        }
                    }
                } else {
                    Text("No active power")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            
            Divider().opacity(0.5)
            
            if ports.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "cable.connector.slash")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text("No ports detected")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(ports.enumerated()), id: \.element.id) { index, port in
                            if index > 0 {
                                Divider().opacity(0.5)
                            }
                            portDetailSection(port)
                        }
                    }
                }
                .frame(maxHeight: 380)
            }
        }
    }
    
    private func portDetailSection(_ port: TypeCPortInfo) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            // Port Title & Protocol Pill
            HStack(spacing: 6) {
                Circle()
                    .fill(portColor(for: port))
                    .frame(width: 6, height: 6)
                
                Text(port.fullDisplayTitle)
                    .font(.system(size: 12, weight: .semibold))
                
                if let maxGen = port.maxControllerGeneration {
                    Text(maxGen)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(Capsule())
                }
                
                Spacer()
                
                Text(port.category.rawValue)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(portColor(for: port))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(portColor(for: port).opacity(0.12))
                    .clipShape(Capsule())
            }
            
            if port.isConnected {
                VStack(spacing: 5) {
                    if let device = port.deviceName, !device.isEmpty {
                        HealthSpecRow(
                            label: "Device",
                            value: device
                        )
                    }
                    
                    if let gen = port.generationLabel, !gen.isEmpty {
                        let genValue = port.speedLabel.map { "\($0.isEmpty ? gen : "\(gen) (\($0))")" } ?? gen
                        HealthSpecRow(
                            label: "Generation",
                            value: genValue
                        )
                    }
                    
                    if let res = port.displayResolution {
                        HealthSpecRow(label: "Display", value: res)
                    }
                    
                    if let pwr = port.power {
                        HealthSpecRow(
                            label: pwr.direction == .incoming ? "Power In" : (pwr.direction == .outgoing ? "Power Out" : "Power"),
                            value: String(format: "%@%.2f W", pwr.isEstimated ? "~" : "", pwr.watts),
                            valueColor: portPowerColor(pwr)
                        )
                        
                        if pwr.voltageVolts > 0.1 || pwr.currentAmps > 0.005 {
                            HealthSpecRow(
                                label: "Voltage / Current",
                                value: String(format: "%.2f V · %.0f mA", pwr.voltageVolts, pwr.currentAmps * 1000.0)
                            )
                        }
                        
                        if let cw = pwr.contractWatts, let cv = pwr.contractVoltageVolts, let ca = pwr.contractCurrentAmps, cw > 0 {
                            HealthSpecRow(
                                label: "PD Contract",
                                value: String(format: "%.0fV @ %.1fA (%.0fW)", cv, ca, cw)
                            )
                        }
                    } else {
                        HealthSpecRow(label: "Power Usage", value: "0.00 W", valueColor: .secondary)
                    }
                    
                    if let cable = port.cableDescription {
                        HealthSpecRow(label: "Cable", value: cable)
                    }
                    
                    // Multiple attached USB devices behind a hub/dock
                    if port.attachedDevices.count > 1 {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Connected USB Tree (\(port.attachedDevices.count))")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                            ForEach(port.attachedDevices) { dev in
                                HStack {
                                    Text(dev.productName)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(dev.generationLabel) · \(dev.speedLabel)")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                    
                    if port.liquidDetected || port.overcurrentCount > 0 || port.linkErrorCount > 0 {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                            Text(portWarningSummary(port))
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                        }
                        .padding(.top, 2)
                    }
                }
            } else {
                Text(port.maxControllerGeneration != nil ? "Idle • Supports \(port.maxControllerGeneration!) & USB-PD" : "Idle • No device connected")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
    
    private func portColor(for port: TypeCPortInfo) -> Color {
        switch port.category {
        case .thunderbolt: return .blue
        case .displayPort: return .orange
        case .usb:         return .teal
        case .charging:    return .green
        case .idle:        return .secondary.opacity(0.45)
        }
    }
    
    private func portPowerColor(_ power: PortPowerMetrics?) -> Color {
        guard let power = power, power.watts > 0.02 else { return .secondary }
        switch power.direction {
        case .incoming: return .green
        case .outgoing: return .blue
        case .none:     return .secondary
        }
    }
    
    private func portWarningSummary(_ port: TypeCPortInfo) -> String {
        var parts: [String] = []
        if port.liquidDetected { parts.append("Liquid detected") }
        if port.overcurrentCount > 0 { parts.append("\(port.overcurrentCount) overcurrent") }
        if port.linkErrorCount > 0 { parts.append("\(port.linkErrorCount) link errors") }
        return parts.joined(separator: " · ")
    }
    
    // ─────────────────────────────────────────────────────────────────────────
    // 2. DEDICATED HEALTH & DIAGNOSTICS PAGE
    // (Milliampere drain, voltage, cycle count, capacity breakdown)
    // ─────────────────────────────────────────────────────────────────────────
    private func healthView(t: BatteryTelemetry) -> some View {
        VStack(spacing: 0) {
            pageHeader(title: "Battery Health")
            
            // Capacity & Condition Overview
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .stroke(Color.primary.opacity(0.08), lineWidth: 4.5)
                            .frame(width: 44, height: 44)
                        
                        Circle()
                            .trim(from: 0.0, to: CGFloat(t.healthPercentage) / 100.0)
                            .stroke(
                                t.healthPercentage >= 80 ? Color.green : Color.orange,
                                style: StrokeStyle(lineWidth: 4.5, lineCap: .round)
                            )
                            .frame(width: 44, height: 44)
                            .rotationEffect(.degrees(-90))
                        
                        Text("\(Int(t.healthPercentage))%")
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Maximum Capacity")
                            .font(.system(size: 12, weight: .semibold))
                        
                        HStack(spacing: 4) {
                            Text("Condition:")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(t.condition)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(t.condition == "Normal" ? .green : .red)
                        }
                        
                        Text("Design: \(t.designCapacityMah.formatted()) mAh")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                
                // Cycle Count Bar
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Cycle Count")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(t.cycleCount) / \(t.designCycleCount)")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                    }
                    
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.06))
                                .frame(height: 5)
                            
                            let progress = min(1.0, Double(t.cycleCount) / Double(max(1, t.designCycleCount)))
                            Capsule()
                                .fill(Color.blue)
                                .frame(width: max(5, geo.size.width * CGFloat(progress)), height: 5)
                        }
                    }
                    .frame(height: 5)
                }
                .padding(.horizontal, 16)
                
                Divider().opacity(0.5).padding(.top, 4)
                
                // Real-Time Electrical & Drain Diagnostics
                VStack(spacing: 8) {
                    HealthSpecRow(
                        label: "Current Drain / Flow",
                        value: String(format: "%.0f mA", t.amperageAmps * 1000.0),
                        valueColor: t.amperageAmps < 0 ? .orange : (t.amperageAmps > 0 ? .green : .primary)
                    )
                    
                    Divider().opacity(0.3)
                    
                    HealthSpecRow(
                        label: "Pack Voltage",
                        value: String(format: "%.2f V", t.voltageVolts)
                    )
                    
                    Divider().opacity(0.3)
                    
                    HealthSpecRow(
                        label: "Live Battery Power",
                        value: String(format: "%.2f W", t.batteryPowerWatts),
                        valueColor: t.batteryPowerWatts > 0 ? .green : (t.batteryPowerWatts < -0.5 ? .orange : .primary)
                    )
                    
                    Divider().opacity(0.3)
                    
                    HealthSpecRow(
                        label: "Remaining Capacity",
                        value: "\(t.currentCapacityMah.formatted()) mAh"
                    )
                    
                    Divider().opacity(0.3)
                    
                    HealthSpecRow(
                        label: "Full Charge Capacity",
                        value: "\(t.maxCapacityMah.formatted()) mAh"
                    )
                    
                    Divider().opacity(0.3)
                    
                    HealthSpecRow(
                        label: "Temperature",
                        value: String(format: "%.1f °C (%.1f °F)", t.temperatureCelsius, t.temperatureFahrenheit)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        }
    }
    
    // ─────────────────────────────────────────────────────────────────────────
    // 3. MINIMALIST SETTINGS PAGE
    // ─────────────────────────────────────────────────────────────────────────
    private func settingsView() -> some View {
        VStack(spacing: 0) {
            pageHeader(title: "Settings")
            
            // Settings Rows
            VStack(spacing: 12) {
                // Low Power Mode Toggle
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: Binding(
                        get: { powerService.isLowPowerMode },
                        set: { powerService.setLowPowerMode(enabled: $0) }
                    )) {
                        HStack(spacing: 6) {
                            Image(systemName: "leaf.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.green)
                            Text("Low Power Mode")
                                .font(.system(size: 12))
                        }
                    }
                    .toggleStyle(.switch)
                    
                    if !powerService.isPasswordlessConfigured {
                        Button {
                            powerService.setupPasswordlessRule { success in
                                // updated
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "lock.shield")
                                    .font(.system(size: 9.5))
                                Text("Enable 1-Click Toggle (No Password)")
                                    .font(.system(size: 9.5))
                            }
                            .foregroundStyle(.blue)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 1)
                    }
                }
                
                Divider().opacity(0.4)
                
                // Menu Bar Style Picker
                HStack {
                    Text("Menu Bar Style")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $settings.displayMode) {
                        ForEach(MenuBarDisplayMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                
                Divider().opacity(0.4)
                
                // Launch at Login Toggle
                Toggle(isOn: $settings.launchAtLogin) {
                    Text("Launch at Login")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                
                Divider().opacity(0.4)
                
                // Action Buttons
                HStack(spacing: 10) {
                    Button("Refresh Now") {
                        powerService.triggerImmediateRefresh()
                    }
                    .buttonStyle(.bordered)
                    .font(.system(size: 11))
                    .frame(maxWidth: .infinity)
                    
                    Button("Quit Wolt") {
                        NSApplication.shared.terminate(nil)
                    }
                    .buttonStyle(.bordered)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
                }
                .padding(.top, 4)
                
                Text("Wolt v1.2 • Apple Silicon")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 6)
            }
            .padding(16)
        }
    }
}

private struct HealthSpecRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary
    
    var body: some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(valueColor)
        }
    }
}
