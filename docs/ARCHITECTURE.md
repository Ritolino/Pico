# ARCHITECTURE.md — Pico System Architecture

> Technical reference for **Pico** (`arm64` macOS menu bar monitor). Keep aligned with `Sources/` and `Scripts/`.

## 1. Vision, Scope & Efficiency SLOs
- **Goal:** Ultra-lightweight macOS Apple Silicon menu bar monitor for **CPU**, **GPU**, and **RAM** with minimal `phys_footprint`, `0.0%` idle CPU, and minimal idle wakeups.
- **Target Hardware & OS:** Apple Silicon (`arm64`, M1–M5+); `LSMinimumSystemVersion = 14.0` (verified on Apple M5 10-core: 6 Efficiency + 4 Super, 16.0 GB RAM, macOS 27.2).
- **In Scope:** 3 native `NSStatusItem`s (`CPU | GPU | RAM`), 3 native `NSMenu`s with `1.0 s` on-demand details, `SMAppService` login item, isolated GitHub Releases auto-updater, CLI diagnostics (`--dump-metrics`, `--json`).
- **Out of Scope:** Intel Macs, charts/history ring buffers, preferences windows, SwiftUI/popovers, active fan speed control (requires privileged root helper + conflicts with `thermalmonitord`), network/disk monitors.
- **SLO Targets:**

| Metric | AppKit Baseline | Max Limit | Target | Tool |
|---|---|---|---|---|
| **Idle `phys_footprint`** | `~12 MB` | `< 20 MB` cold / `~25 MB` post-Glass | `<= 15 MB` (`11–17 MB` launch, `24–25 MB` post-menu Glass) | `footprint -p <pid>` |
| **Footprint Growth** | `0 MB` (`T+10s -> T+60s`) | `0 MB/hr` | Stable (`0 leaks`) | `footprint` + `leaks` |
| **Idle CPU %** | `0.0%` | `< 0.1%` | `< 0.05%` (`0.036%` measured) | `ps` / Activity Monitor |
| **Idle Wakeups** | `0/s` (no timer) | `<= 1 / 3 s` (`~0.33/s`) | Coalesced `3.0 s` + `500 ms` leeway | Activity Monitor / `powermetrics` |

## 2. Hard Invariants
- **Zero monitoring subprocesses (`Process`/`NSTask`):** Never spawn `top`, `ps`, `vm_stat`, `ioreg`, `powermetrics`, or `sysctl` binaries inside the app.
- **Zero `sudo`/root:** All telemetry runs under standard user permissions; inaccessible SIP processes/sensors yield `N/A` (never fabricated).
- **Minimal frameworks:** Pure Swift + AppKit + CoreGraphics custom views + C (`Sources/CShim/`). Forbidden: `SwiftUI`, `Combine`, `Charts`, 3rd-party packages. Linked libraries (`otool -L`): `AppKit`, `Foundation`, `IOKit`, `CoreGraphics`, `CoreFoundation`, `ServiceManagement` (plus system `libSystem`/`libobjc`).
- **Ephemeral networking:** Auto-updater runs in short-lived self-invoked worker subprocesses so `CFNetwork`/TLS never maps into the resident menu bar process.

## 3. Repository Layout
```text
Pico/
├── AGENTS.md / CHANGELOG.md / LICENSE / README*.md
├── Sources/
│   ├── App/        # main.swift, AppConfig, AppDelegate, MenuController, MenuViews, StatusItemFormatter, LoginItemManager, UpdateManager
│   ├── Metrics/    # CPUCollector, GPUCollector, RAMCollector, ProcessCollector, ThermalCollector, PowerCollector
│   └── CShim/      # CShim.h, CShim.c (Mach, IOKit, AppleSMC, IOReport dlopen, libproc, sysctl)
├── Resources/      # Info.plist (LSUIElement=true), AppIcon.icns ("The Gauge" vector icon)
├── Scripts/        # build.sh, install.sh
├── docs/           # ARCHITECTURE.md, DECISIONS_AND_BUGS.md, BENCHMARKS_AND_DESIGN.md
├── assets/         # App icon PNGs & vector renders
└── Progetto/       # design/ (master SVGs), logs/ (sensor dumps, soak CSV/reports), scripts/ (measure.sh, soak_test.sh, dump_sensors.sh, generate_vector_logo.swift)
```

## 4. Dual-Loop Timer, UI & Memory Lifecycle
```text
Idle (menus closed) ──► DispatchSourceTimer (3.0 s, 500 ms leeway) in autoreleasepool
                          └─ Reads ONLY CPU %, GPU %, RAM % -> updates 3 NSStatusItems (32x22 pt template NSImage)
Menu open           ──► barTimer pauses; MenuController detailTimer (1.0 s, RunLoop .eventTracking)
                          └─ Reads ONLY active tab details + bar counters -> CoreGraphics views + 1:1 bar sync
Menu closed         ──► detailTimer invalidated; SMC/battery/HID/temp buffers released immediately
```
- **Bar Rendering (`StatusItemFormatter`):** 3 `NSStatusItem`s (`CPU | GPU | RAM`, instantiated `ram`, `gpu`, `cpu`, `autosaveName` persisted). Single-instance dynamic `NSImage` (`32.0 × 22.0 pt`, `isTemplate = true`, `7.0 pt bold` label + `10.5 pt medium` monospaced digits). Reuses `currentImage` if `%` is unchanged; replaces and immediately frees prior `CGImage` on change (`~384 KB` CG backing store vs `11 MB` static cache).
- **Menu UI (`MenuController`, `MenuViews`):** `300.0 pt` width, zero-subview CoreGraphics `draw(_:)` (`MenuHeroView` with `60/85%` CPU/GPU and `75/90%` RAM thresholds; `MenuClusterView` cards with cluster `[ XX% ]` pill + 2-column core grid; `MenuRowView` micro-bars). `NSWindow.didUpdateNotification` shifts `NSPopupMenuWindow` up by `screen.visibleFrame.maxY - win.frame.maxY` to eliminate the ~16 pt MacBook notch gap.
- **Deterministic Memory & Power:** Every timer tick runs inside `autoreleasepool`. Mach `host_processor_info` buffers are freed with `vm_deallocate`; `CFRelease`/`IOObjectRelease` balanced on all branches; fixed BSS arrays (`PICO_MAX_CORES = 32`, `2048` `pid_t`, `64` SMC thermal keys). `NSWorkspace.willSleepNotification` calls `pico_release_gpu_service()`; `didWakeNotification` triggers immediate `updateBarItems()` and rate-limited update check.

## 5. Collectors & Kernel APIs (`Sources/Metrics/` + `Sources/CShim/`)
- **CPU (`CPUCollector`):** `host_processor_info(PROCESSOR_CPU_LOAD_INFO)` tick deltas `(user+system+nice)/total` per core and total. Cluster names/counts resolved dynamically via `sysctl hw.perflevel*` (`Performance`/`Super` + `Efficiency`; note M5 `host_processor_info` maps `0..5` Efficiency, `6..9` Super).
- **GPU (`GPUCollector`):** Fast-path `pico_read_gpu_bar_percent` reads cumulative hardware residency via lazy `dlopen`/`dlsym` on `/usr/lib/libIOReport.dylib` (`"GPU Stats"` / `"GPU Performance States"` -> `"GPUPH"`, `>= 150 ms` delta window, primed in `init()`), avoiding `PerformanceStatistics` dictionary serialization at idle. Falls back to IOKit `IOAccelerator` (`AGXAccelerator*` `"Device Utilization %"`) on tick `0` or post-sleep. `pico_read_gpu_raw` collects `Renderer`/`Tiler`/VRAM for `--dump-metrics` / `--json`.
- **RAM (`RAMCollector`):** `host_statistics64(HOST_VM_INFO64)` + `vm_kernel_page_size` + `hw.memsize` matching Activity Monitor Formula A (`App = internal - purgeable`, `Used = App + Wired + Compressed`), `Cached Files` (`external + purgeable`), `Memory Pressure` (`sysctlbyname("kern.memorystatus_vm_pressure_level")`: `Normal`/`Warning`/`Critical`), and `Swap Used` (`sysctlbyname("vm.swapusage")` via shared `formatSwap`: `"0.00 GB"` `< 1 MB`, `"%.0f MB"` `< 1023.5 MB`, `"%.2f GB"` `>= 1023.5 MB`; `--json` keeps raw `swap_used_bytes`).
- **Top 5 Processes (`ProcessCollector`):** `proc_listpids(PROC_ALL_PIDS)` into a static 2048-PID BSS buffer + `proc_pid_rusage(RUSAGE_INFO_V4)` (`ri_phys_footprint`), in-place Top-5 selection, `proc_name` resolved on the 5 winners only (< 2 ms). SIP hides footprint of certain hardened system daemons without root.
- **Thermals, Fans & Power (`ThermalCollector`, `PowerCollector`):**
  - `Thermal State`: `ProcessInfo.processInfo.thermalState` mapped to `Normal` / `Warning` / `Critical`.
  - CPU/GPU Die Temps: Once-per-session `AppleSMC` `#KEY` scan (`TVC0`/`TCXC`/`TC0P`/`Tp*`/`Te*`/`Ta*`/`Tc*` CPU, `TVG0`/`Tg*` GPU; `flt ` & `sp78` types), automatic `IOHIDEventSystemClient` (`dlopen`/`dlsym`) fallback if SMC yields no valid sensors; values `<= 0` or `> 130 °C` discarded.
  - Fan Speed: On-demand SMC (`FNum`, `F0Ac..F3Ac`); renders `N/A` on fanless Macs.
  - System Power (W): SMC (`PSTR` / `PPBR` / `PDTR`), since unprivileged `libIOReport` CPU `Energy Model` channels return `0` without root on macOS 27.2.
  - Battery Charging (W, WIP): On-demand IOKit `AppleSmartBattery` (`pico_read_charging_power` / `pico_release_battery_service`); shown in green below `System Power` only while actively charging (`>= 0.1 W`).
- **Login Item, Activity Monitor & Auto-Updater:**
  - `LoginItemManager`: `SMAppService.mainApp` auto-registers silently on first launch from `/Applications/Pico.app` (required by macOS BTM).
  - `openActivityMonitor`: Uses `NSWorkspace.shared.openApplication` (replaced `NSAppleScript` in WIP to avoid TCC prompts).
  - `UpdateManager`: Checks `api.github.com` 15 s after launch and max 1×/24h on wake via `--internal-update-check` / `--internal-update-download`, verifies `CC_SHA256`, extracts via `ditto --noqtn`, validates bundle ID + `--verify-build`, atomically swaps `/Applications/Pico.app`, cleans `/tmp/pico-update-*` + LaunchServices, and restores `SMAppService`. Offline opt-out: `PicoDisableAutoUpdate` (`defaults write`) or `--no-update-check`.

## 6. Build, Install & Verification Commands
```bash
# Build release bundle (clang -Oz + swiftc -Osize + ad-hoc codesign) -> build/Pico.app
./Scripts/build.sh

# Build + install to /Applications/Pico.app + clear quarantine + lsregister + launch
./Scripts/install.sh

# Verify binary, dynamic links, signature & login item
./build/Pico.app/Contents/MacOS/Pico --verify-build
otool -L ./build/Pico.app/Contents/MacOS/Pico
codesign -dvv ./build/Pico.app
/Applications/Pico.app/Contents/MacOS/Pico --test-login-item   # or --toggle-login-item

# Telemetry & memory stress tests (0 leaks expected)
/Applications/Pico.app/Contents/MacOS/Pico --dump-metrics
/Applications/Pico.app/Contents/MacOS/Pico --json | python3 -m json.tool
leaks --atExit -- ./build/Pico.app/Contents/MacOS/Pico --stress-menus 50
./build/Pico.app/Contents/MacOS/Pico --test-update-logic

# Lab diagnostics (Progetto/scripts/)
./Progetto/scripts/measure.sh [PID] [label]
./Progetto/scripts/soak_test.sh [duration_sec] [interval_sec] [PID]
./Progetto/scripts/dump_sensors.sh
```

## 7. Current Status & Open Roadmap
- **Released (`v1.2.5`, `CFBundleVersion = 4`):** Full dual-loop monitoring, M1–M5 dynamic thermal/cluster discovery, CoreGraphics `300 pt` menus, `IOReport GPUPH` continuity, `1.0 s` live bar/menu sync, `Memory Pressure`, `Fan Speed` RPM, isolated auto-updater, CLI `--json`.
- **In Progress (WIP post-`v1.2.5`):**
  - [x] Conditional `Charging` battery wattage (`AppleSmartBattery`) in CPU menu & CLI.
  - [x] AppleScript-free Activity Monitor launch (`NSWorkspace.shared.openApplication`).
  - [ ] **Bundle ID Migration (`v1.3.0`):** Switch legacy bundle ID to `io.github.ritolino.pico` across `Resources/Info.plist`, `Scripts/build.sh`, `Sources/App/UpdateManager.swift` (`expectedBundleID`), and `README*.md` (`defaults write` commands). Requires a one-time manual `.zip` update for `v1.2.5` users; prune pre-`v1.3.0` GitHub Releases immediately after release.
- **Deferred Backlog:** Group Top-5 child processes by `responsible_pid` (~50 KB temp heap when RAM menu open); optional compact single-item `CPU | GPU | RAM` bar mode.
