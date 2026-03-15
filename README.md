# mac-check

A single-script diagnostic suite for validating used Apple Silicon Macs. Collects hardware specs, battery and SSD health, security posture, peripheral status, and optionally runs a simultaneous CPU + GPU + Neural Engine stress test with real-time thermal and power monitoring. Outputs a clean pass/warn/fail report saved to your Desktop.

Built for the scenario where you're inspecting a used MacBook Pro before buying — run one command and know exactly what you're getting.

## What It Checks

| Category | Checks | Method |
|---|---|---|
| **Hardware Info** | Model, chip, CPU/GPU core counts, memory, serial number, macOS version, uptime | `system_profiler`, `sysctl`, `sw_vers` |
| **Battery Health** | Health %, cycle count, condition, temperature, capacity, charging state | `ioreg AppleSmartBattery`, `system_profiler SPPowerDataType` |
| **SSD Health** | SMART status, wear %, data written/read, power-on hours, unsafe shutdowns, media errors | `diskutil`, `system_profiler SPNVMeDataType`, `smartctl` |
| **Security** | Activation Lock, MDM/DEP enrollment, SIP, FileVault, Firewall, Find My Mac, Gatekeeper, SSH | `profiles`, `csrutil`, `fdesetup`, `spctl`, `nvram` |
| **Peripherals** | WiFi, Bluetooth, camera, speakers/mics, Thunderbolt ports, display | `system_profiler` (6 data types), `airport` |
| **Stress Test** | CPU (all cores), GPU (Metal compute), Neural Engine (CoreML inference), thermal throttling, power draw, frequency stability | Bash workers, embedded Swift + Metal, embedded Swift + CoreML, `powermetrics` |
| **Interactive** | Dead pixels, speakers, microphone, trackpad force touch, keyboard | Color fills + user prompts, `afplay`, `ioreg` |

**22+ individual checks** with automatic pass/warn/fail scoring.

## Quick Start

```bash
# Transfer to the Mac, then:
chmod +x mac-check.sh
./mac-check.sh --full
```

That runs everything: hardware info, security audit, 5-minute stress test, and interactive checks. A plain-text report is saved to your Desktop when it finishes.

## Usage

```
./mac-check.sh [OPTIONS]
```

| Flag | Description |
|---|---|
| `--info` | Hardware info + security checks only (default if no flags) |
| `--stress` | Include CPU/GPU/ANE stress tests |
| `--duration N` | Stress test duration in seconds (default: 300 / 5 minutes) |
| `--interactive` | Include manual/hybrid tests (display, audio, trackpad) |
| `--full` | Run everything: info + stress + interactive |
| `--no-color` | Disable colored terminal output |
| `--verbose` | Show raw command output |
| `--help` | Show help |

### Examples

```bash
# Quick scan — hardware, battery, SSD, security, peripherals (~15 seconds)
./mac-check.sh

# Info + 5-minute stress test
./mac-check.sh --stress

# Full validation with stress + interactive checks
./mac-check.sh --full

# Longer 10-minute stress test (better for catching intermittent thermal issues)
./mac-check.sh --stress --duration 600

# Pipe-friendly plain text output
./mac-check.sh --no-color > results.txt
```

## Requirements

| Requirement | Needed For | How to Get |
|---|---|---|
| **macOS 12+** on Apple Silicon | Everything | Already installed |
| **Xcode Command Line Tools** | GPU + ANE stress tests | Script auto-offers `xcode-select --install` if missing |
| **sudo access** | Thermal/power monitoring via `powermetrics` | Optional — stress test still runs without it, just no power data |
| **smartmontools** | Detailed SSD SMART data (wear %, data written, power-on hours) | Optional — `brew install smartmontools` |
| **Python 3 + coremltools** | Generating the ANE stress model (one-time) | Optional — `pip3 install coremltools numpy` |

If Xcode CLI tools are missing when you run `--stress`, the script will ask if you'd like to install them. You can decline, and it will fall back to CPU-only stress testing.

## How Each Test Works

### Hardware Info

Pulls data from three sources to build the machine profile:

- **`system_profiler SPHardwareDataType`** — model name, model identifier, chip name, memory, serial number, hardware UUID, and activation lock status in one call.
- **`sysctl hw.*`** — fine-grained CPU details that `system_profiler` doesn't expose. Specifically `hw.perflevel0.logicalcpu` and `hw.perflevel1.logicalcpu` to get the Performance vs Efficiency core breakdown (e.g., "10 cores = 8P + 2E"). These sysctl keys were introduced in macOS 12 for Apple Silicon.
- **`sw_vers`** — macOS product name, version, and build number.
- **`uptime`** — how long the machine has been running since last reboot.

The GPU core count is parsed from the hardware data type output. On Apple Silicon Macs the total core line includes both CPU and GPU breakdowns.

### Battery Health

This is one of the most critical checks when buying used. The script reads the IORegistry directly for the most accurate data:

```
ioreg -r -c AppleSmartBattery -w0
```

**Important Apple Silicon gotcha:** The commonly referenced `MaxCapacity` field is broken on M-series Macs — it always returns `100` regardless of actual battery wear. The script uses `AppleRawMaxCapacity` instead, which returns the true current full-charge capacity in mAh.

**Health percentage formula:**

```
Health % = (AppleRawMaxCapacity / DesignCapacity) * 100
```

For example, a design capacity of 8693 mAh with a current max of 8100 mAh = 93.2% health.

**Fields collected:**

| Field | Source Key | Notes |
|---|---|---|
| Cycle count | `CycleCount` | Apple rates batteries for 1000 cycles |
| Design capacity | `DesignCapacity` | Factory mAh rating |
| Current max capacity | `AppleRawMaxCapacity` | Actual full-charge mAh today |
| Temperature | `Temperature` | In centi-degrees C (divide by 100) |
| Voltage | `Voltage` | Current voltage in mV |
| Charging state | `IsCharging` / `ExternalConnected` | Determines power source |
| Condition | via `system_profiler SPPowerDataType` | "Normal" or "Service Recommended" |

**Pass/Warn/Fail thresholds:**

| Check | PASS | WARN | FAIL |
|---|---|---|---|
| Health % | >= 80% | 60-79% | < 60% |
| Cycle count | < 500 | 500-799 | >= 800 |
| Condition | "Normal" | Anything else | — |
| Temperature | <= 35°C | 36-45°C | > 45°C |

### SSD Health

Apple's internal NVMe SSDs don't expose standard SMART attributes through `ioreg` or `diskutil` alone. The script uses a two-layer approach:

**Layer 1 — Always available (no dependencies):**

- **`diskutil info disk0`** — device name, capacity, protocol, and the basic S.M.A.R.T. status field. A "Verified" status means the drive's internal diagnostics pass. This is a coarse check — it won't tell you *how* worn the drive is.
- **`system_profiler SPNVMeDataType`** — NVMe controller details including model, TRIM support, and link speed.

**Layer 2 — Detailed SMART via smartctl (requires Homebrew):**

If `smartctl` from `smartmontools` is installed, the script reads the full NVMe SMART log:

```bash
sudo smartctl --all /dev/disk0
```

This unlocks the fields that actually matter for assessing drive life:

| Field | What It Tells You |
|---|---|
| **Percentage Used** | How much of the drive's rated write endurance has been consumed. 2% after 2 years of use is great; 80% means the drive is approaching end-of-life. |
| **Available Spare** | Percentage of spare flash blocks remaining. Starts at 100%, decreases as blocks wear out. |
| **Data Units Written** | Total data written over the drive's lifetime, in 512-byte units. Converted to TB in the output. |
| **Data Units Read** | Total data read. |
| **Power On Hours** | How long the drive has been powered on total. |
| **Unsafe Shutdowns** | Hard power losses (held power button, battery died, kernel panic). A handful is normal; hundreds suggest a problematic history. |
| **Media and Data Integrity Errors** | Unrecoverable read/write errors. Should be 0. Any non-zero value is a red flag. |

**Pass/Warn/Fail thresholds:**

| Check | PASS | WARN | FAIL |
|---|---|---|---|
| SMART Status | "Verified" | — | Anything else |
| Percentage Used | < 50% | 50-79% | >= 80% |
| Media Errors | 0 | — | > 0 |
| Unsafe Shutdowns | < 50 | >= 50 | — |

If smartctl is not installed, the script prints a suggestion to install it:
```
brew install smartmontools
```

### Security Status

These checks are critical when buying a used Mac. An MDM-locked or activation-locked machine can be rendered unusable.

**Activation Lock** — Checks via `system_profiler SPHardwareDataType` for the "Activation Lock Status" field. Available on Apple Silicon and T2 Macs. If enabled, the previous owner's iCloud account is still tied to the hardware. The Mac may become unusable after an erase unless they sign out.

**MDM / DEP Enrollment** — Uses `profiles status -type enrollment` to check if the Mac is enrolled in Mobile Device Management. A "Yes" result means an organization controls this Mac and can remotely wipe it, install profiles, or lock it. DEP (Device Enrollment Program) enrollment means the device is registered in Apple Business Manager and will auto-enroll in MDM even after a factory reset — this is the most dangerous scenario for a used purchase.

**SIP (System Integrity Protection)** — Checked via `csrutil status`. SIP should always be enabled. A disabled SIP indicates the machine was booted into Recovery Mode and had its security intentionally lowered — could be legitimate (developer use), could be a sign of tampering.

**FileVault** — Uses `fdesetup status` to check full-disk encryption. Not a dealbreaker if off, but good to know.

**Firewall** — Queries the application firewall via `/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate`. Reports enabled (state 1 or 2) or disabled (state 0).

**Find My Mac** — Checks for the presence of an `fmm-mobileme-token-FMM` token in NVRAM via `nvram -x -p`. If present, Find My Mac is active, meaning the previous owner can locate and remotely lock this machine. They need to disable it before transfer.

**Gatekeeper** — Uses `spctl --status` to verify macOS app verification is enabled. Disabled Gatekeeper means unsigned/unnotarized apps can run freely.

**Remote Login (SSH)** — Uses `systemsetup -getremotelogin` to check if SSH is enabled. Unexpected SSH access on a supposedly clean machine warrants investigation.

**What you want to see on a clean used Mac:**

| Check | Ideal for Purchase |
|---|---|
| Activation Lock | **Disabled** (signed out of iCloud) |
| MDM | **Not enrolled** |
| SIP | **Enabled** |
| FileVault | On or Off (not critical for purchase) |
| Firewall | Enabled or Disabled (not critical) |
| Find My Mac | **Disabled** (signed out) |
| Gatekeeper | Enabled |
| SSH | Off |

### Peripheral Detection

Runs `system_profiler` with six different data types to verify all hardware subsystems are present and functional:

| Peripheral | Data Type | What's Checked |
|---|---|---|
| **WiFi** | `SPAirPortDataType` | Card type detected + active network scan via the `airport` CLI tool. The network count confirms the radio is actually transmitting/receiving, not just that the chip exists. |
| **Bluetooth** | `SPBluetoothDataType` | Chipset model and firmware version. Presence of a chipset confirms the hardware is functional. |
| **Camera** | `SPCameraDataType` | FaceTime camera model ID. If absent, the camera module may be disconnected or damaged. |
| **Audio** | `SPAudioDataType` | Counts both output (speaker) and input (microphone) devices. The 16-inch MacBook Pro should show 6 speakers and 3 microphones. |
| **Thunderbolt** | `SPThunderboltDataType` | Port count and bus info. The M1 Max MacBook Pro has 3 Thunderbolt 4 ports. |
| **Display** | `SPDisplaysDataType` | Native resolution and display features (Retina, ProMotion, XDR). |

A failed peripheral check doesn't necessarily mean a hardware defect — some may require drivers or specific conditions — but it warrants hands-on investigation.

### Stress Testing

The stress test is designed to simultaneously max out all three compute engines on the M1 Max (CPU, GPU, and Neural Engine) while monitoring thermal behavior and power draw. This is the closest you can get to replicating real sustained workloads.

#### CPU Stress (No Dependencies)

Spawns one bash arithmetic worker per logical CPU core:

```bash
cores=$(sysctl -n hw.logicalcpu)  # 10 on M1 Max
```

Each worker runs a tight integer multiply-add loop using a linear congruential generator:

```bash
x=$(( (x * 1103515245 + 12345) % 2147483647 ))
```

This keeps all 10 cores (8 Performance + 2 Efficiency) fully saturated. The arithmetic loop was chosen over `yes > /dev/null` because it creates actual computational work rather than just I/O, producing more realistic thermal behavior.

#### GPU Stress (Requires Xcode CLI Tools)

On Apple Silicon, the GPU is **only** accessible through the Metal API. There is no OpenGL compute path, no command-line GPU benchmark that ships with macOS, and no bash-only way to stress the GPU. The script solves this by embedding a complete Swift program that is compiled at runtime.

**How it works:**

1. The script writes an embedded Swift source file to the temp directory.
2. It compiles with `swiftc -O -framework Metal -framework CoreGraphics`.
3. The compiled binary runs for the specified duration.

**The Metal compute shader:**

The Swift program uses `MTLDevice.makeLibrary(source:options:)` to compile a Metal Shading Language kernel from an inline string at runtime — no separate `.metal` file or pre-compiled `.metallib` needed.

The kernel runs on 8 million `float4` elements (128 MB buffer) and performs 1000 iterations per element of:
- Fused multiply-add (`fma`)
- Transcendental functions (`sin`, `cos`)
- More FMA operations

This workload is designed to saturate the GPU's ALUs and transcendental function units simultaneously. The 32-core GPU on the M1 Max will be fully utilized dispatching across all cores.

Each dispatch waits for completion before the next, and the total dispatch count is reported at the end as a rough throughput metric.

#### ANE Stress (Requires Xcode CLI Tools)

The Apple Neural Engine is a dedicated 16-core inference accelerator. The only way to exercise it is through CoreML, which decides at runtime whether to route computations to the ANE, GPU, or CPU based on the model architecture.

**Model generation:**

The included `models/generate_model.py` script builds a minimal convolutional neural network using `coremltools`:
- Input: 3x224x224 tensor (image-like — the ANE strongly prefers these shapes)
- Conv2D: 3 → 16 channels, 3x3 kernel, stride 2, ReLU
- Conv2D: 16 → 32 channels, 3x3 kernel, stride 2, ReLU
- Output: 32x56x56

Convolution operations are the workload type most likely to be scheduled on the ANE by CoreML's internal optimizer. The model is compiled to `.mlmodelc` format and can be base64-encoded for embedding.

**Runtime behavior:**

The Swift ANE stress program:
1. Loads the compiled CoreML model with `computeUnits = .all` (allowing ANE scheduling).
2. Creates an input `MLMultiArray` matching the model's expected shape.
3. Runs `model.prediction()` in a tight loop for the specified duration.
4. Reports total inferences and throughput (inferences/second).

If no CoreML model is available, the script falls back to an `MLMultiArray` element-wise compute loop. This fallback may route to CPU or GPU instead of the ANE, so the script notes this in the output.

At runtime, if Python 3 and `coremltools` are available on the target Mac, the script will attempt to generate the model on the fly. Otherwise, it uses the fallback compute approach.

#### Thermal and Power Monitoring

During the stress test, the script runs `powermetrics` in the background (requires sudo):

```bash
sudo powermetrics --samplers cpu_power,gpu_power,thermal \
    --sample-interval 2000 --sample-count $N \
    -o /tmp/mac-check-XXXX/monitor.log
```

This captures at 2-second intervals:
- **Combined power draw** (CPU + GPU + ANE in Watts)
- **Thermal pressure** state (Nominal / Moderate / Heavy / Critical / Sleeping)
- **Per-cluster CPU frequency** (P-cluster and E-cluster MHz)
- **GPU active residency** and frequency

**Real-time display:** While the stress test runs, the terminal shows a live progress bar with current thermal pressure, power draw, and time remaining.

**Post-test analysis** parses the full `powermetrics` log and reports:
- Peak and average power consumption
- Thermal pressure distribution (how many samples at each level)
- Throttling detection: any "Heavy" or "Critical" thermal pressure samples trigger a FAIL
- Frequency stability: compares average P-core frequency from the first 10 seconds vs the last 10 seconds. A drop greater than 10% is flagged as frequency degradation

**Without sudo:** Falls back to polling `sysctl machdep.xcpm.cpu_thermal_level` which provides a coarse thermal throttle level (0 = nominal, higher = throttling). The stress test itself still runs; you just get less monitoring detail.

### Interactive Tests

These require a human in the loop and are only run with `--interactive` or `--full`.

**Dead Pixel Test** — Opens full-screen solid-color HTML pages (red, green, blue, white, black) one at a time. You visually inspect for stuck or dead pixels against each background. The script prompts for a y/n verdict after each color.

**Speaker Test** — Plays three macOS system sounds (`Funk.aiff`, `Glass.aiff`, `Ping.aiff`) through the built-in speakers using `afplay`. You confirm whether sound was audible from both left and right speakers.

**Microphone Test** — Detects input devices via `system_profiler SPAudioDataType` and reports the count. For a full test, the script recommends opening Voice Memos to make a test recording (a CLI audio recorder doesn't ship with macOS).

**Trackpad Test** — Reads `ioreg -r -n AppleMultitouchTrackpad` for the `ForceSupported` property to verify Force Touch hardware is present, then prompts you to force-click and confirm you feel the haptic feedback.

**Keyboard Test** — Directs you to open Keyboard Viewer (System Settings > Keyboard) and press every key to verify they all register. The script records your verdict.

## Understanding the Report

The script produces colored terminal output and saves a plain-text copy to your Desktop:

```
~/Desktop/mac-check-report-20260313-143000.txt
```

### Result Indicators

| Indicator | Meaning |
|---|---|
| `[PASS]` | Check passed — value is within normal/healthy range |
| `[WARN]` | Warning — not necessarily a problem, but worth noting (e.g., firewall disabled, moderate battery wear) |
| `[FAIL]` | Failed — likely a problem that should influence your purchase decision (e.g., MDM enrolled, SIP disabled, media errors on SSD) |
| `[INFO]` | Informational — no pass/fail judgment, just data |
| `[SKIP]` | Test was skipped (dependency missing or user declined) |

### Example Output

```
╔══════════════════════════════════════════════╗
║  MacBook Pro Diagnostic Report               ║
║  2026-03-13 14:30:00                         ║
║  mac-check v1.0.0                            ║
╚══════════════════════════════════════════════╝

=== HARDWARE INFO ===
  Model:               MacBook Pro (16-inch, 2021)
  Identifier:          MacBookPro18,2
  Chip:                Apple M1 Max
  CPU Cores:           10 (8P + 2E)
  GPU Cores:           32
  Memory:              64 GB
  Serial Number:       XXXXXXXXXXXX
  macOS:               macOS 14.5 (23F79)

=== BATTERY HEALTH ===
  Cycle Count:         247
  Design Capacity:     8693 mAh
  Current Max Cap:     8100 mAh
  [PASS] Battery Health: 93.2% (8100/8693 mAh)
  [PASS] Cycle Count: 247 (< 500)
  [PASS] Condition: Normal
  [PASS] Battery Temperature: 31.2°C (normal)

=== SSD HEALTH ===
  Device:              APPLE SSD AP2048Z
  Capacity:            2.00 TB
  [PASS] SMART Status: Verified
  --- Detailed SMART (smartctl) ---
  Percentage Used:     2%
  Data Written:        24.3 TB
  Power On Hours:      4,521
  [PASS] SSD Wear: 2% used
  [PASS] Media Errors: 0
  [PASS] Unsafe Shutdowns: 12

=== SECURITY STATUS ===
  [PASS] Activation Lock: Disabled (good for resale)
  [PASS] MDM Enrollment: None
  [PASS] SIP: Enabled
  [PASS] FileVault: On
  [WARN] Firewall: Disabled
  [PASS] Find My Mac: Not enabled (or signed out)
  [PASS] Gatekeeper: Enabled
  [PASS] Remote Login (SSH): Off

=== PERIPHERALS ===
  [PASS] WiFi: BCM4387 (12 networks visible)
  [PASS] Bluetooth: (FW: 20.3.022)
  [PASS] Camera: FaceTime HD Camera
  [PASS] Audio: Output (2) + Input (1) devices detected
  [PASS] Thunderbolt: 3 port(s) detected
  [PASS] Display: 3456 x 2234

=== STRESS TEST (300s) ===
  [PASS] GPU: 847 Metal compute dispatches completed
  [PASS] ANE: 1247 inferences (4.2 inf/s)
  --- Stress Test Analysis ---
  Peak Power:          42.3W
  Avg Power:           38.1W
  [PASS] No thermal throttling detected
  [PASS] Frequency stable (2% variation)

=== SUMMARY ===
  Total Checks: 24
  Passed: 23
  Warnings: 1
  Failed: 0

  Some warnings — review above for details.

=== MANUAL CHECKLIST ===
  [ ] Screen: no backlight bleed at edges (dark room)
  [ ] True Tone: shifts color when toggled in Display settings
  [ ] ProMotion: smooth 120Hz scrolling in Safari
  [ ] Keyboard: all keys register (Keyboard Viewer)
  [ ] Trackpad: multitouch gestures (pinch, rotate, swipe)
  [ ] External ports: test each USB-C/TB port with a device
  [ ] MagSafe: charges, LED shows amber → green
  [ ] Lid sensor: sleeps on close, wakes on open
  [ ] Touch ID: can enroll and recognize fingerprint
  [ ] External display: test HDMI and USB-C video output
```

## Manual Checklist

Things the script cannot test programmatically. The report prints these at the end as a reminder:

| Test | What to Look For |
|---|---|
| **Backlight bleed** | In a dark room, display a black screen — look for light leaking in from edges |
| **True Tone** | Toggle True Tone in Display settings — screen should shift warm/cool |
| **ProMotion** | Scroll in Safari — should feel buttery smooth at 120Hz vs 60Hz |
| **Keyboard** | Open Keyboard Viewer, press every key — all should highlight |
| **Trackpad gestures** | Test pinch-to-zoom, rotate, three-finger swipe, four-finger Mission Control |
| **USB-C / Thunderbolt ports** | Plug a device into each of the 3 ports — all should work |
| **MagSafe** | Connect charger — LED should show amber (charging) then green (full) |
| **Lid sensor** | Close lid — should sleep immediately. Open — should wake |
| **Touch ID** | Enroll a fingerprint in System Settings — should recognize on subsequent attempts |
| **External display** | Test HDMI port and at least one USB-C port with an external monitor |

## ANE Model Generation

The Neural Engine stress test works best with a proper CoreML model. To generate one:

```bash
# On a Mac with Python 3:
pip3 install coremltools numpy
cd models/
python3 generate_model.py
```

This produces:
- `ane_stress_model.mlpackage` — the source model
- `ane_stress_model.b64` — base64-encoded compiled model for embedding

The script also attempts to generate the model at runtime if `python3` and `coremltools` are available on the target Mac. If neither pre-built nor runtime generation works, the ANE test falls back to an `MLMultiArray` compute loop (which may not actually exercise the Neural Engine).

## Project Structure

```
mac-check/
  mac-check.sh              Main diagnostic script (single file, self-contained)
  models/
    generate_model.py        Python script to generate CoreML model for ANE stress
  README.md                  This file
```

At runtime, the script creates a temporary working directory:

```
/tmp/mac-check-XXXX/
  gpu_stress.swift           Extracted Swift source for GPU test
  gpu_stress                 Compiled GPU stress binary
  ane_stress.swift           Extracted Swift source for ANE test
  ane_stress                 Compiled ANE stress binary
  ane_stress_model.mlmodelc/ Compiled CoreML model (if generated)
  gpu_output.txt             GPU stress results
  ane_output.txt             ANE stress results
  monitor.log                powermetrics thermal/power data
  report.txt                 Report (also copied to Desktop)
  pixel_test.html            Dead pixel test page (interactive mode)
```

This directory is cleaned up automatically on exit. The final report is copied to `~/Desktop/` before cleanup.

## Known Limitations

- **GPU and ANE stress tests require Xcode Command Line Tools.** Without them, only CPU stress runs. The script will offer to install them.
- **Detailed SSD SMART data requires `smartmontools`.** Without it, you only get the basic "Verified" / "Not Verified" status from `diskutil`.
- **Thermal monitoring requires sudo.** Without it, the stress test still runs but you won't see power draw or detailed thermal pressure data.
- **ANE scheduling is not guaranteed.** CoreML decides at runtime whether to use the Neural Engine, GPU, or CPU for inference. The model architecture (convolutions on image-like tensors) is designed to strongly favor ANE scheduling, but there's no API to force it.
- **Battery `MaxCapacity` is broken on Apple Silicon.** The script uses `AppleRawMaxCapacity` instead. If you see other tools reporting 100% health on a clearly degraded battery, they're likely reading the wrong field.
- **No memory error detection.** Apple Silicon doesn't expose ECC/memory error counters through public APIs.
- **Keyboard test is manual.** There's no reliable way to programmatically verify every key without a helper app with raw HID access.

## Safety

The script is **read-only and non-destructive**:

- No files are written outside of `/tmp/` (plus the Desktop report copy)
- No system settings are changed
- No network requests are made
- All background processes (stress workers, powermetrics) are tracked by PID and killed on exit via `trap cleanup EXIT`
- macOS thermal management will throttle or shut down the system before hardware damage can occur during stress testing
- The `powermetrics` tool is only used with `--samplers` flags for reading data — never for configuration
- The script operates entirely offline

## License

MIT
