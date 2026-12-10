# ⚡ Wolt — Native macOS Battery, Power & USB-C Port Monitor

A lightweight, clutter-free macOS menu bar application designed in Apple's native design language. Built with **Swift 6**, **SwiftUI**, **AppleSMC**, and native **IOKit** hardware APIs for Apple Silicon.

---

## 📸 App Preview

<p align="center">
  <img src="assets/screenshots/wolt-battery-home.jpg" width="31%" alt="Running on Battery" />
  &nbsp;
  <img src="assets/screenshots/wolt-charging-power.jpg" width="31%" alt="Connected to Power & Power Distribution" />
  &nbsp;
  <img src="assets/screenshots/wolt-health-details.jpg" width="31%" alt="Battery Health & Diagnostics" />
</p>

| **Running on Battery** | **Connected to Power** | **Battery Health & Diagnostics** |
| :---: | :---: | :---: |
| Instantaneous system draw, remaining runtime, 1-click Low Power Mode toggle | Live USB-PD power, dual-proportion charging vs system distribution bar | True chemical health %, cycle count, live milliampere drain, pack voltage & capacity |

---

## 🌟 Why Wolt?

Unlike other battery monitors that overwhelm you with multi-tab dashboards, constant low-battery notifications, or background battery drain, **Wolt** keeps things minimalist, elegant, and fast.

* **🔌 USB-C / Type-C Port & Power Meter:** Live hardware inspection of every physical USB-C and MagSafe port — detects connected device generation (**Thunderbolt 3/4/5**, **USB4**, **USB 3.2 Gen 1/2/2x2**, **USB 2.0**, **DisplayPort**, **USB-PD**) and real-time directional power usage (`W In` / `W Out`).
* **⚡ Power Adapter & Live Meter:** Instantly detect the connected power adapter (e.g. *Xiaomi 67W Charger*, *Apple 30W/70W USB-C Adapter*), its rated wattage, and the real-time power flow into your Mac and battery.
* **🍃 1-Click Low Power Mode Toggle:** Effortlessly switch Low Power Mode on and off right from the popover home screen with native visual amber/yellow indicator.
* **🔄 Dual-Proportion Power Flow Bar:** Intelligently visualizes how much wall power charges the battery vs powering your Mac hardware.
* **🌡️ Live Battery Pack Temperature:** Direct hardware sensor extraction from `AppleSmartBatteryPack` in Celsius and Fahrenheit.
* **🔋 Dedicated Health & Electrical Diagnostics:** Real hardware cycle count, maximum chemical capacity %, pack voltage, and live milliampere (mA) current drain.
* **📌 Native macOS NSPopover with Notch:** Anchored directly to your status bar item with Apple's native pointer notch and silky-smooth spring slide animation.
* **🚀 Dual-Engine Startup:** Native `SMAppService` + User `LaunchAgent` for 100% reliable launch-at-login across all macOS restarts.
* **🪶 0% Bloat, < 1MB Size:** No third-party dependencies, zero tracking, zero admin privileges required for telemetry.

---

## 📸 Interface Overview

Wolt sits discreetly in your macOS menu bar. Clicking it opens a native translucent glass popover:

### 1. ⚡ Home Screen
* **Hero Battery Section:**
  * Clean large battery percentage (`75%`) with level capsule progress bar.
  * **1-Click Low Power Mode Toggle:** An interactive capsule button (`[leaf Low Power]`) that glows amber/yellow when active and updates macOS power state instantly.
  * Real-time remaining runtime estimate (or time to full charge).
* **Power & Source:**
  * Live power consumption / wall delivery in Watts (e.g. `12.1 W`).
  * Connected power source (e.g. `30W USB-C Charger` or `Battery`).
* **Type-C Ports Live List:**
  * Placed directly below **Power & Power Source**, listing every physical USB-C port with live connection status, controller capability (`TB4` / `TB5`), connected device name, USB/Thunderbolt generation & speed (e.g. `USB 3.2 Gen 2 · 10 Gbps`), and directional wattage (`W In` / `W Out`).
  * Tap the **Type-C Ports** header or any port row to open the dedicated inspector page.
* **Power Distribution Bar (When Plugged In):**
  * Proportional bar showing exact allocation: e.g. `Battery +2.6W` • `System 9.4W`.
  * Automatic detection of hardware power bypass when full.
* **Temperature & Navigation:**
  * Real-time battery temperature sensor readout (`32.9 °C`).
  * One-tap access to **Battery Health & Details** and **Settings...**.

### 2. 🔌 Dedicated Type-C Ports Page
* **Active Port Summary:** Displays active/total port count alongside aggregate incoming and outgoing wattage (`W In` / `W Out`).
* **Per-Port Hardware Breakdown:**
  * **Device & Generation:** Resolves connected peripherals, hubs, displays (with resolution), and chargers along with negotiated protocol and speed (**Thunderbolt 3/4/5**, **USB 3.2 Gen 1/2/2x2**, **USB 2.0**, **DisplayPort Alt-Mode**, **USB-PD**).
  * **Live Power Meter:** Direct per-port wattage, voltage, and current via normalized HPM UUID correlation against `AppleSMC` (`D1..D4` rails), `IOPortFeaturePowerSource`, and `PowerOutDetails`.
  * **USB-PD Contract & Cable:** Shows negotiated voltage/current/wattage ceiling and `SOP'` cable type (`Passive` / `Active Cable` + PD revision).
  * **Multi-Device Tree & Safety:** Lists nested devices behind USB hubs/docks and surfaces liquid-detection, overcurrent, or link-error warnings if triggered.

### 3. 🔋 Dedicated Battery Health Page
* **Maximum Capacity Gauge:** Circular indicator of true chemical battery health (100% against factory design).
* **Cycle Counter:** Hardware cycle count with longevity progress bar (rated for 1,000 Apple Silicon cycles).
* **Real-Time Electrical & Drain Diagnostics:**
  * **Current Drain / Flow:** Live milliampere usage (e.g. `209 mA`).
  * **Pack Voltage:** Live battery bus voltage (e.g. `12.40 V`).
  * **Live Battery Power:** Net wattage into or out of cells (e.g. `2.59 W`).
  * **Charge Capacities:** Current usable (`3,302 mAh`) vs. full charge capacity (`4,641 mAh`).
  * **Temperature:** Reading in both °C and °F (`32.9 °C (91.2 °F)`).

### 4. ⚙️ Minimalist Settings Panel
* **Menu Bar Appearance:**
  * `Icon + Percentage` (Default) — Clean battery glyph + live percentage.
  * `Percentage Only` — Minimalist `%` display.
  * `Icon Only` — Subtle battery glyph.
  * `Icon + Wattage` — Displays live wattage directly in the menu bar.
* **Low Power Mode Permissions:** Setup 1-click passwordless toggle via standard sudoers rule.
* **Launch at Login:** Toggle to start Wolt automatically on boot.
* **Actions:** Manual refresh and quit actions.

---

## 🚀 How to Run Wolt

### Quick Launch (Pre-compiled .app)
The compiled application bundle is located in `build/Wolt.app`. You can launch it immediately:

1. **Via Terminal:**
   ```bash
   open build/Wolt.app
   ```
2. **Via Finder:**
   * Open the `build` folder in Finder.
   * Double-click **Wolt.app**.
   * It will appear immediately in your top-right macOS menu bar!

---

## 🛠️ Project Structure

```
Wolt/
├── build.sh                             # Automated build script (compiles Wolt.app)
├── build/
│   └── Wolt.app/                        # Ready-to-run native macOS application bundle
├── Resources/
│   ├── AppIcon.icns                     # High-resolution macOS application icon
│   └── Info.plist                       # macOS bundle configuration (LSUIElement = true)
├── Sources/
│   └── Wolt/
│       ├── App.swift                    # Single-instance mutex & NSApplicationDelegate
│       ├── Models/
│       │   ├── BatteryModel.swift       # Telemetry & Power Adapter data structures
│       │   ├── TypeCPortModel.swift     # Physical USB-C/MagSafe port & power meter models
│       │   └── AppSettings.swift        # Persistent preferences (UserDefaults)
│       ├── Services/
│       │   ├── TypeCPortService.swift   # Unprivileged IOKit & AppleSMC per-port telemetry reader
│       │   ├── PowerService.swift       # IOKit, IOPowerSources & hotplug orchestrator
│       │   └── StatusBarController.swift# Native NSStatusItem & NSPopover lifecycle
│       └── Views/
│           └── PopoverContentView.swift # Home screen, Type-C Ports, Health & Settings views
└── Package.swift                        # Swift Package Manager manifest
```

---

## 🔨 Rebuilding from Source

If you make any changes to the Swift code, recompile instantly by running:
```bash
./build.sh
```
To package a production DMG installer:
```bash
./build.sh --dmg
```
This builds an optimized Apple Silicon binary in under 5 seconds using `swiftc`.
