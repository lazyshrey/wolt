# Release v1.2 — Wolt for macOS (Apple Silicon)

> **Real-time battery, power flow & USB-C port intelligence engine for Apple Silicon Macs.**

Wolt is a native, ultra-lightweight menu bar companion that connects directly to the Apple Power Management Unit (PMU), AppleSMC, and IOKit hardware registers to provide real-time visibility into power flow, live wattage, USB-C port telemetry, battery health, and charging profiles.

---

### ⚡ What's New in v1.2

#### 1. USB-C / Type-C Port & Live Power Meter
* **Home Screen Port List:** Directly below the **Power** and **Power Source** rows, Wolt now lists every physical USB-C port with its live status dot, controller tier (`TB4` / `TB5`), connected device name, negotiated generation & speed (e.g., `USB 3.2 Gen 2 · 10 Gbps`, `Thunderbolt 4 · 40 Gbps`), and directional wattage (`W In` / `W Out`).
* **Dedicated Type-C Ports Page:** Tap **Type-C Ports** or any port row to open a clean hardware breakdown page with:
  * **Generation & Link Speed:** Correlates `IOThunderboltPort`, `AppleTypeCPhy`, `IOPortTransportState*`, and `IOUSBHostDevice` (`bcdUSB` & `Device Speed`) to identify **Thunderbolt 3/4/5**, **USB4**, **USB 3.2 Gen 1/2/2x2**, **USB 2.0**, **DisplayPort Alt-Mode** (including monitor resolution), and **USB-PD**.
  * **Live Per-Port Power Usage:** Joins HPM controller UUIDs against `AppleSMC` port rails (`D1..D4`), `IOPortFeaturePowerSource`, and `PowerOutDetails` for real-time incoming and outgoing `W`, `V`, `mA`, and negotiated PD contracts.
  * **Cable, Hub Tree & Reliability Signals:** Surfaces `SOP'` cable type & PD spec revision, multi-device USB hub trees, and liquid-detection / overcurrent / link-error warnings.
* **Zero-Polling Hotplug & Dynamic Sizing:** Uses `IONotificationPort` match/terminate callbacks for instant connect/disconnect updates while open, and enables `preferredContentSize` sizing on the native `NSPopover`.

---

### 💻 System Requirements
* **Architecture:** Apple Silicon (M1, M2, M3, M4, Pro, Max, Ultra)
* **OS Version:** macOS 14.0 Sonoma or macOS 15.0+ Sequoia / newer
* **Permissions:** 100% Read-Only hardware telemetry.

---

### 📦 Installation

1. Download **`Wolt-1.2-arm64.dmg`** below.
2. Open the disk image and drag **Wolt** into your **Applications** folder.
3. Launch Wolt from Applications or Spotlight. It will appear directly in your menu bar.

---

### 🔐 Checksums & Verification

| Asset | SHA-256 Checksum |
| :--- | :--- |
| **`Wolt-1.2-arm64.dmg`** | `9d9dddcd265598ee4649c329a33736c602dbf473e3aa15202a51f31b635ff21b` |
