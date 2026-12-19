# Wolt v1.2.1 — macOS (Apple Silicon)

### What's Changed
* **Compact Idle Type-C Ports:** Collapses the home screen Type-C Ports section to a single `All Idle` row when nothing is plugged in, and shows only active ports when connected.
* **Accurate Battery Health:** Matches macOS System Settings (`Maximum Capacity %`) via cached `system_profiler SPPowerDataType` with `NominalChargeCapacity` fallback, instead of volatile raw gas-gauge capacity.
* **Nominal Capacity Diagnostic:** Added `Nominal Capacity` alongside `Full Charge Capacity` in the Battery Health page.
* **Swift 6 Cleanup:** Resolved the `healthCacheLock` concurrency warning for a zero-warning build.

### Installation
1. Download **`Wolt-1.2.1-arm64.dmg`**.
2. Drag **Wolt** into **Applications** and launch.

### Checksum
| Asset | SHA-256 |
| :--- | :--- |
| **`Wolt-1.2.1-arm64.dmg`** | `ee5d30db5bb1a3d427cbf48a670238e23249c045f74963f5199778fb234c2e76` |
