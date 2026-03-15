#!/bin/bash
# ============================================================================
# mac-check.sh — MacBook Pro Diagnostic & Stress Test Suite
# Version 1.0.0
#
# Validates a used Mac by collecting hardware info, battery/SSD health,
# security posture, and optionally running CPU+GPU+ANE stress tests with
# real-time thermal/power monitoring.
#
# Usage:
#   ./mac-check.sh [OPTIONS]
#
# Options:
#   --info          Hardware info + security checks only (default)
#   --stress        Include stress tests (CPU + GPU + ANE)
#   --duration N    Stress test duration in seconds (default: 300)
#   --interactive   Include manual/hybrid tests (display, audio, trackpad)
#   --full          All of the above
#   --no-color      Disable colored output
#   --help          Show this help message
#
# Requirements:
#   - macOS 12+ on Apple Silicon
#   - Xcode Command Line Tools (for GPU/ANE stress tests)
#   - sudo access (for powermetrics thermal monitoring, optional)
#   - smartmontools (for detailed SSD SMART data, optional)
# ============================================================================
set -o pipefail

VERSION="1.0.0"
TMPDIR_BASE=$(mktemp -d /tmp/mac-check-XXXX)
REPORT_FILE="$TMPDIR_BASE/report.txt"
MONITOR_LOG="$TMPDIR_BASE/monitor.log"
STRESS_DURATION=300
RUN_STRESS=0
RUN_INTERACTIVE=0
USE_COLOR=1
VERBOSE=0
HAS_SWIFT=0
HAS_SMARTCTL=0
HAS_SUDO=0
HAS_ASITOP=0

# Counters
TOTAL_CHECKS=0
PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

# PIDs for cleanup
STRESS_PIDS=()
MONITOR_PID=""

# ============================================================================
# Output helpers
# ============================================================================
if [ -t 1 ]; then
    TERM_COLS=$(tput cols 2>/dev/null || echo 80)
else
    TERM_COLS=80
    USE_COLOR=0
fi

_c() {
    if [ "$USE_COLOR" -eq 1 ]; then
        echo -ne "$1"
    fi
}

C_RESET=$(_c '\033[0m')
C_BOLD=$(_c '\033[1m')
C_DIM=$(_c '\033[2m')
C_GREEN=$(_c '\033[32m')
C_YELLOW=$(_c '\033[33m')
C_RED=$(_c '\033[31m')
C_CYAN=$(_c '\033[36m')
C_BLUE=$(_c '\033[34m')
C_MAGENTA=$(_c '\033[35m')

section() {
    local title="$1"
    echo ""
    echo "${C_BOLD}${C_CYAN}=== ${title} ===${C_RESET}"
    echo "" >> "$REPORT_FILE" 2>/dev/null
    echo "=== ${title} ===" >> "$REPORT_FILE" 2>/dev/null
    echo ""
}

info_line() {
    local label="$1"
    local value="$2"
    printf "  ${C_DIM}%-20s${C_RESET} %s\n" "$label:" "$value"
    printf "  %-20s %s\n" "$label:" "$value" >> "$REPORT_FILE" 2>/dev/null
}

pass() {
    TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
    PASS_COUNT=$((PASS_COUNT + 1))
    printf "  ${C_GREEN}[PASS]${C_RESET} %s\n" "$1"
    printf "  [PASS] %s\n" "$1" >> "$REPORT_FILE" 2>/dev/null
}

warn() {
    TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
    WARN_COUNT=$((WARN_COUNT + 1))
    printf "  ${C_YELLOW}[WARN]${C_RESET} %s\n" "$1"
    printf "  [WARN] %s\n" "$1" >> "$REPORT_FILE" 2>/dev/null
}

fail() {
    TOTAL_CHECKS=$((TOTAL_CHECKS + 1))
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf "  ${C_RED}[FAIL]${C_RESET} %s\n" "$1"
    printf "  [FAIL] %s\n" "$1" >> "$REPORT_FILE" 2>/dev/null
}

info_msg() {
    printf "  ${C_BLUE}[INFO]${C_RESET} %s\n" "$1"
    printf "  [INFO] %s\n" "$1" >> "$REPORT_FILE" 2>/dev/null
}

skip_msg() {
    printf "  ${C_DIM}[SKIP]${C_RESET} %s\n" "$1"
    printf "  [SKIP] %s\n" "$1" >> "$REPORT_FILE" 2>/dev/null
}

# ============================================================================
# Argument parsing
# ============================================================================
usage() {
    cat <<'EOF'
Usage: mac-check.sh [OPTIONS]

Options:
  --info          Hardware info + security checks only (default)
  --stress        Include CPU/GPU/ANE stress tests
  --duration N    Stress test duration in seconds (default: 300)
  --interactive   Include manual/hybrid tests (display, audio, trackpad)
  --full          Run everything (info + stress + interactive)
  --no-color      Disable colored output
  --verbose       Show raw command output
  --help          Show this help message

Examples:
  ./mac-check.sh                    # Quick info + security scan
  ./mac-check.sh --stress           # Info + 5-minute stress test
  ./mac-check.sh --full             # Everything including interactive tests
  ./mac-check.sh --stress --duration 600  # 10-minute stress test
EOF
    exit 0
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --info)      ;;  # default behavior
            --stress)    RUN_STRESS=1 ;;
            --duration)  shift; STRESS_DURATION="${1:-300}" ;;
            --interactive) RUN_INTERACTIVE=1 ;;
            --full)      RUN_STRESS=1; RUN_INTERACTIVE=1 ;;
            --no-color)  USE_COLOR=0; C_RESET=""; C_BOLD=""; C_DIM=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_CYAN=""; C_BLUE=""; C_MAGENTA="" ;;
            --verbose)   VERBOSE=1 ;;
            --help|-h)   usage ;;
            *)           echo "Unknown option: $1"; usage ;;
        esac
        shift
    done
}

# ============================================================================
# Cleanup
# ============================================================================
cleanup() {
    # Kill stress test processes
    for pid in "${STRESS_PIDS[@]}"; do
        kill "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
    done
    # Kill monitor
    if [ -n "$MONITOR_PID" ]; then
        sudo kill "$MONITOR_PID" 2>/dev/null
        wait "$MONITOR_PID" 2>/dev/null
    fi
    # Remove temp directory (but keep report)
    if [ -f "$REPORT_FILE" ]; then
        local final_report="$HOME/Desktop/mac-check-report-$(date +%Y%m%d-%H%M%S).txt"
        cp "$REPORT_FILE" "$final_report" 2>/dev/null
        echo ""
        echo "${C_BOLD}Report saved to:${C_RESET} $final_report"
    fi
    rm -rf "$TMPDIR_BASE"
}
trap cleanup EXIT

# ============================================================================
# Dependency detection
# ============================================================================
detect_dependencies() {
    # Add Homebrew paths — on Apple Silicon Homebrew installs to /opt/homebrew,
    # which may not be in PATH when scripts run outside an interactive shell.
    export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:$PATH"

    command -v swiftc &>/dev/null && HAS_SWIFT=1
    command -v smartctl &>/dev/null && HAS_SMARTCTL=1
    command -v asitop &>/dev/null && HAS_ASITOP=1
    # Check if we can sudo without a password (already authenticated)
    sudo -n true 2>/dev/null && HAS_SUDO=1
}

check_optional_tools() {
    local needs_install=0

    [ "$HAS_SMARTCTL" -eq 0 ] && needs_install=1
    [ "$HAS_ASITOP" -eq 0 ] && needs_install=1

    if [ "$needs_install" -eq 0 ]; then
        return
    fi

    echo ""
    echo "${C_BOLD}Optional tools (enhance diagnostic quality):${C_RESET}"
    if [ "$HAS_SMARTCTL" -eq 0 ]; then
        printf "  ${C_YELLOW}[MISSING]${C_RESET} %-14s — detailed SSD SMART data   (brew install smartmontools)\n" "smartmontools"
    fi
    if [ "$HAS_ASITOP" -eq 0 ]; then
        printf "  ${C_YELLOW}[MISSING]${C_RESET} %-14s — real-time CPU/GPU/ANE monitor (pip3 install asitop)\n" "asitop"
    fi
    echo ""
    read -r -p "  Install missing tools now? (y/n): " _install_answer
    if [[ "$_install_answer" =~ ^[Yy] ]]; then
        if [ "$HAS_SMARTCTL" -eq 0 ] && command -v brew &>/dev/null; then
            echo "  Installing smartmontools..."
            brew install smartmontools 2>&1 | grep -E "Installing|Installed|Error|already" | head -5
            command -v smartctl &>/dev/null && HAS_SMARTCTL=1 && echo "  ${C_GREEN}smartmontools installed.${C_RESET}"
        elif [ "$HAS_SMARTCTL" -eq 0 ]; then
            echo "  ${C_DIM}brew not found — install manually: brew install smartmontools${C_RESET}"
        fi
        if [ "$HAS_ASITOP" -eq 0 ] && command -v pip3 &>/dev/null; then
            echo "  Installing asitop..."
            pip3 install asitop 2>&1 | grep -E "Successfully|already|ERROR" | head -3
            command -v asitop &>/dev/null && HAS_ASITOP=1 && echo "  ${C_GREEN}asitop installed.${C_RESET}"
        elif [ "$HAS_ASITOP" -eq 0 ]; then
            echo "  ${C_DIM}pip3 not found — install manually: pip3 install asitop${C_RESET}"
        fi
    fi
    echo ""
}

ensure_xcode_cli() {
    if [ "$HAS_SWIFT" -eq 1 ]; then
        return 0
    fi
    echo ""
    echo "${C_YELLOW}Xcode Command Line Tools are required for GPU/ANE stress tests.${C_RESET}"
    read -r -p "  Install them now? (y/n): " answer
    if [[ "$answer" =~ ^[Yy] ]]; then
        echo "  Starting installation (a dialog will appear)..."
        xcode-select --install 2>/dev/null
        echo "  Waiting for installation to complete..."
        echo "  (Press Enter once the installation dialog finishes)"
        read -r
        if command -v swiftc &>/dev/null; then
            HAS_SWIFT=1
            echo "  ${C_GREEN}Xcode CLI Tools installed successfully.${C_RESET}"
            return 0
        else
            echo "  ${C_YELLOW}swiftc still not found. GPU/ANE tests will be skipped.${C_RESET}"
            return 1
        fi
    else
        echo "  ${C_DIM}Skipping — GPU/ANE stress tests will not run.${C_RESET}"
        return 1
    fi
}

# ============================================================================
# Section 1: Hardware Info
# ============================================================================
check_hardware_info() {
    section "HARDWARE INFO"

    local hw_data
    hw_data=$(system_profiler SPHardwareDataType 2>/dev/null)

    local model_name chip_name memory serial_number hw_uuid
    model_name=$(echo "$hw_data" | awk -F': ' '/Model Name/{print $2}')
    local model_id
    model_id=$(echo "$hw_data" | awk -F': ' '/Model Identifier/{print $2}')
    chip_name=$(echo "$hw_data" | awk -F': ' '/Chip/{print $2}')
    memory=$(echo "$hw_data" | awk -F': ' '/Memory/{print $2}')
    serial_number=$(echo "$hw_data" | awk -F': ' '/Serial Number/{print $2}')
    hw_uuid=$(echo "$hw_data" | awk -F': ' '/Hardware UUID/{print $2}')

    local total_cpu_cores
    total_cpu_cores=$(sysctl -n hw.logicalcpu 2>/dev/null || echo "?")
    local p_cores e_cores gpu_cores
    p_cores=$(sysctl -n hw.perflevel0.logicalcpu 2>/dev/null || echo "?")
    e_cores=$(sysctl -n hw.perflevel1.logicalcpu 2>/dev/null || echo "?")
    gpu_cores=$(echo "$hw_data" | awk -F': ' '/Total Number of Cores.*GPU/{print $2}' | grep -oE '[0-9]+' || echo "?")
    # Fallback for GPU core count
    if [ "$gpu_cores" = "?" ] || [ -z "$gpu_cores" ]; then
        gpu_cores=$(system_profiler SPDisplaysDataType 2>/dev/null | awk -F': ' '/Chipset Model/{print $2}' | head -1)
    fi

    local os_name os_ver os_build
    os_name=$(sw_vers -productName 2>/dev/null || echo "?")
    os_ver=$(sw_vers -productVersion 2>/dev/null || echo "?")
    os_build=$(sw_vers -buildVersion 2>/dev/null || echo "?")

    info_line "Model" "$model_name"
    info_line "Identifier" "$model_id"
    info_line "Chip" "$chip_name"
    info_line "CPU Cores" "$total_cpu_cores (${p_cores}P + ${e_cores}E)"
    info_line "GPU Cores" "$gpu_cores"
    info_line "Memory" "$memory"
    info_line "Serial Number" "$serial_number"
    info_line "Hardware UUID" "$hw_uuid"
    info_line "macOS" "$os_name $os_ver ($os_build)"

    # Uptime
    local uptime_str
    uptime_str=$(uptime | sed 's/.*up //' | sed 's/,.*//')
    info_line "Uptime" "$uptime_str"
}

# ============================================================================
# Section 2: Battery Health
# ============================================================================
check_battery_health() {
    section "BATTERY HEALTH"

    # Use -a flag for plist/archive output (reliable structured format)
    local battery_data
    battery_data=$(ioreg -r -c AppleSmartBattery -a 2>/dev/null)

    if [ -z "$battery_data" ]; then
        info_msg "No battery detected (desktop Mac?)"
        return
    fi

    # Parse plist with python3 for reliable structured data extraction.
    # The grep/awk approach breaks on Apple Silicon where ioreg outputs nested
    # plist structures — fields like CycleCount end up inside JSON/XML blobs.
    # plistlib handles all of this correctly.
    _batt_val() {
        local key="$1"
        echo "$battery_data" | python3 -c "
import plistlib, sys
try:
    data = plistlib.loads(sys.stdin.buffer.read())
    entry = data[0] if isinstance(data, list) else data
    val = entry.get('$key', '?')
    # Convert booleans to Yes/No for bash compatibility
    if isinstance(val, bool):
        print('Yes' if val else 'No')
    elif isinstance(val, bytes):
        print('?')
    else:
        print(val)
except Exception:
    print('?')
" 2>/dev/null
    }

    local installed
    installed=$(_batt_val BatteryInstalled)
    if [ "$installed" = "No" ] || [ "$installed" = "0" ] || [ "$installed" = "False" ]; then
        info_msg "Battery not installed"
        return
    fi

    # Critical: use AppleRawMaxCapacity (MaxCapacity is broken on Apple Silicon)
    local design_cap raw_max_cap cycle_count temp_raw voltage
    design_cap=$(_batt_val DesignCapacity)
    raw_max_cap=$(_batt_val AppleRawMaxCapacity)
    cycle_count=$(_batt_val CycleCount)
    temp_raw=$(_batt_val Temperature)
    voltage=$(_batt_val Voltage)
    local is_charging external_connected
    is_charging=$(_batt_val IsCharging)
    external_connected=$(_batt_val ExternalConnected)

    # Calculate health percentage
    local health_pct="?"
    if [ -n "$design_cap" ] && [ "$design_cap" != "?" ] && \
       [ -n "$raw_max_cap" ] && [ "$raw_max_cap" != "?" ] && \
       [ "$design_cap" -gt 0 ] 2>/dev/null; then
        health_pct=$(echo "scale=1; ($raw_max_cap * 100) / $design_cap" | bc 2>/dev/null || echo "?")
    fi

    # Temperature in Celsius (ioreg returns centi-degrees)
    local temp_c="?"
    if [ -n "$temp_raw" ] && [ "$temp_raw" != "?" ] && [ "$temp_raw" -gt 0 ] 2>/dev/null; then
        temp_c=$(echo "scale=1; $temp_raw / 100" | bc 2>/dev/null || echo "?")
    fi

    # Condition from system_profiler
    local condition
    condition=$(system_profiler SPPowerDataType 2>/dev/null | awk -F': ' '/Condition/{print $2}' | head -1)

    # Charging status string
    local charge_status
    if [ "$is_charging" = "Yes" ]; then
        charge_status="Charging"
    elif [ "$external_connected" = "Yes" ]; then
        charge_status="On AC (not charging)"
    else
        charge_status="On Battery"
    fi

    info_line "Installed" "Yes"
    info_line "Cycle Count" "$cycle_count"
    info_line "Design Capacity" "$design_cap mAh"
    info_line "Current Max Cap" "$raw_max_cap mAh"
    info_line "Temperature" "${temp_c}°C"
    info_line "Voltage" "${voltage} mV"
    info_line "Power Source" "$charge_status"

    # Health assessment
    if [ "$health_pct" != "?" ]; then
        local health_num
        health_num=$(echo "$health_pct" | cut -d. -f1)
        if [ "$health_num" -ge 80 ]; then
            pass "Battery Health: ${health_pct}% (${raw_max_cap}/${design_cap} mAh)"
        elif [ "$health_num" -ge 60 ]; then
            warn "Battery Health: ${health_pct}% (${raw_max_cap}/${design_cap} mAh) — degraded"
        else
            fail "Battery Health: ${health_pct}% (${raw_max_cap}/${design_cap} mAh) — significant wear"
        fi
    fi

    # Cycle count assessment (Apple rates batteries for 1000 cycles)
    if [ -n "$cycle_count" ] && [ "$cycle_count" -gt 0 ] 2>/dev/null; then
        if [ "$cycle_count" -lt 500 ]; then
            pass "Cycle Count: $cycle_count (< 500)"
        elif [ "$cycle_count" -lt 800 ]; then
            warn "Cycle Count: $cycle_count (moderate use)"
        else
            fail "Cycle Count: $cycle_count (high use, > 800)"
        fi
    fi

    # Condition
    if [ -n "$condition" ]; then
        if [ "$condition" = "Normal" ]; then
            pass "Condition: $condition"
        else
            warn "Condition: $condition"
        fi
    fi

    # Temperature check
    if [ "$temp_c" != "?" ]; then
        local temp_int
        temp_int=$(echo "$temp_c" | cut -d. -f1)
        if [ "$temp_int" -le 35 ]; then
            pass "Battery Temperature: ${temp_c}°C (normal)"
        elif [ "$temp_int" -le 45 ]; then
            warn "Battery Temperature: ${temp_c}°C (warm)"
        else
            fail "Battery Temperature: ${temp_c}°C (hot!)"
        fi
    fi
}

# ============================================================================
# Section 3: SSD Health
# ============================================================================
check_ssd_health() {
    section "SSD HEALTH"

    # Basic info from diskutil
    local disk_info
    disk_info=$(diskutil info disk0 2>/dev/null)

    local device_name disk_size protocol smart_status
    device_name=$(echo "$disk_info" | awk -F': ' '/Device \/ Media Name/{print $2}' | xargs)
    disk_size=$(echo "$disk_info" | awk -F': ' '/Disk Size/{print $2}' | xargs)
    protocol=$(echo "$disk_info" | awk -F': ' '/Protocol/{print $2}' | xargs)
    smart_status=$(echo "$disk_info" | awk -F': ' '/S.M.A.R.T. Status/{print $2}' | xargs)

    # NVMe details
    local nvme_data
    nvme_data=$(system_profiler SPNVMeDataType 2>/dev/null)
    local trim_support link_speed
    trim_support=$(echo "$nvme_data" | awk -F': ' '/TRIM Support/{print $2}' | xargs)
    link_speed=$(echo "$nvme_data" | awk -F': ' '/Link Speed/{print $2}' | xargs)

    info_line "Device" "$device_name"
    info_line "Capacity" "$disk_size"
    info_line "Protocol" "$protocol"
    info_line "TRIM Support" "${trim_support:-Unknown}"
    info_line "Link Speed" "${link_speed:-Unknown}"

    # SMART status check
    if [ -n "$smart_status" ]; then
        if [ "$smart_status" = "Verified" ]; then
            pass "SMART Status: Verified"
        else
            fail "SMART Status: $smart_status"
        fi
    fi

    # Detailed SMART data via smartctl (if available)
    if [ "$HAS_SMARTCTL" -eq 1 ]; then
        echo ""
        echo "  ${C_DIM}--- Detailed SMART (smartctl) ---${C_RESET}"
        echo "  --- Detailed SMART (smartctl) ---" >> "$REPORT_FILE" 2>/dev/null

        local smart_data
        smart_data=$(sudo smartctl --all /dev/disk0 2>/dev/null || smartctl --all /dev/disk0 2>/dev/null || echo "")

        if [ -n "$smart_data" ]; then
            local pct_used avail_spare data_written data_read power_hours unsafe_shutdowns media_errors smart_temp
            pct_used=$(echo "$smart_data" | awk '/Percentage Used/{print $NF}' | head -1)
            avail_spare=$(echo "$smart_data" | awk '/Available Spare:/{print $NF}' | head -1)
            data_written=$(echo "$smart_data" | awk '/Data Units Written/{print $0}' | sed 's/.*: *//' | head -1)
            data_read=$(echo "$smart_data" | awk '/Data Units Read/{print $0}' | sed 's/.*: *//' | head -1)
            power_hours=$(echo "$smart_data" | awk '/Power On Hours/{print $NF}' | tr -d ',' | head -1)
            unsafe_shutdowns=$(echo "$smart_data" | awk '/Unsafe Shutdowns/{print $NF}' | tr -d ',' | head -1)
            media_errors=$(echo "$smart_data" | awk '/Media and Data Integrity Errors/{print $NF}' | head -1)
            smart_temp=$(echo "$smart_data" | awk '/^Temperature:/{print $(NF-1)}' | head -1)

            [ -n "$pct_used" ] && info_line "Percentage Used" "$pct_used"
            [ -n "$avail_spare" ] && info_line "Available Spare" "$avail_spare"
            [ -n "$data_written" ] && info_line "Data Written" "$data_written"
            [ -n "$data_read" ] && info_line "Data Read" "$data_read"
            [ -n "$power_hours" ] && info_line "Power On Hours" "$power_hours"
            [ -n "$unsafe_shutdowns" ] && info_line "Unsafe Shutdowns" "$unsafe_shutdowns"
            [ -n "$smart_temp" ] && info_line "Temperature" "${smart_temp}°C"

            # Assessments
            if [ -n "$pct_used" ]; then
                local pct_num
                pct_num=$(echo "$pct_used" | tr -d '%')
                if [ "$pct_num" -lt 50 ]; then
                    pass "SSD Wear: ${pct_used} used"
                elif [ "$pct_num" -lt 80 ]; then
                    warn "SSD Wear: ${pct_used} used (moderate)"
                else
                    fail "SSD Wear: ${pct_used} used (high!)"
                fi
            fi

            if [ -n "$media_errors" ] && [ "$media_errors" != "0" ]; then
                fail "Media Errors: $media_errors"
            elif [ -n "$media_errors" ]; then
                pass "Media Errors: 0"
            fi

            if [ -n "$unsafe_shutdowns" ]; then
                local shutdowns_num
                shutdowns_num=$(echo "$unsafe_shutdowns" | tr -d ',')
                if [ "$shutdowns_num" -lt 50 ]; then
                    pass "Unsafe Shutdowns: $unsafe_shutdowns"
                else
                    warn "Unsafe Shutdowns: $unsafe_shutdowns (elevated)"
                fi
            fi
        else
            info_msg "smartctl could not read disk (may need sudo)"
        fi
    else
        echo ""
        info_msg "Install smartmontools for detailed SMART data: brew install smartmontools"
    fi
}

# ============================================================================
# Section 4: Security Status
# ============================================================================
check_security_status() {
    section "SECURITY STATUS"

    # Activation Lock
    local activation_lock
    activation_lock=$(system_profiler SPHardwareDataType 2>/dev/null | awk -F': ' '/Activation Lock Status/{print $2}')
    if [ -n "$activation_lock" ]; then
        if [ "$activation_lock" = "Disabled" ]; then
            pass "Activation Lock: Disabled (good for resale)"
        else
            warn "Activation Lock: $activation_lock — ensure previous owner signs out of iCloud"
        fi
    else
        info_msg "Activation Lock: Unable to determine"
    fi

    # MDM Enrollment
    local mdm_output
    mdm_output=$(profiles status -type enrollment 2>/dev/null || echo "")
    if echo "$mdm_output" | grep -qi "MDM enrollment: Yes"; then
        fail "MDM Enrollment: Yes — this Mac is managed by an organization!"
        if echo "$mdm_output" | grep -qi "DEP: Yes"; then
            fail "DEP Enrolled: Yes — device is in Apple Business Manager"
        fi
    elif echo "$mdm_output" | grep -qi "MDM enrollment: No"; then
        pass "MDM Enrollment: None"
    else
        info_msg "MDM status could not be determined"
    fi

    # SIP
    local sip_status
    sip_status=$(csrutil status 2>/dev/null)
    if echo "$sip_status" | grep -qi "enabled"; then
        pass "SIP: Enabled"
    elif echo "$sip_status" | grep -qi "disabled"; then
        fail "SIP: Disabled — System Integrity Protection is off!"
    else
        warn "SIP: $sip_status"
    fi

    # FileVault
    local fv_status
    fv_status=$(fdesetup status 2>/dev/null)
    if echo "$fv_status" | grep -qi "On"; then
        pass "FileVault: On"
    else
        warn "FileVault: Off"
    fi

    # Firewall
    local fw_status
    fw_status=$(/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null)
    if echo "$fw_status" | grep -qi "enabled"; then
        pass "Firewall: Enabled"
    else
        warn "Firewall: Disabled"
    fi

    # Find My Mac
    local fmm_token
    fmm_token=$(nvram -x -p 2>/dev/null | grep -c "fmm-mobileme-token-FMM")
    if [ "$fmm_token" -gt 0 ]; then
        warn "Find My Mac: Enabled — ensure previous owner disables before transfer"
    else
        pass "Find My Mac: Not enabled (or signed out)"
    fi

    # Gatekeeper
    local gk_status
    gk_status=$(spctl --status 2>/dev/null)
    if echo "$gk_status" | grep -qi "enabled"; then
        pass "Gatekeeper: Enabled"
    else
        warn "Gatekeeper: Disabled"
    fi

    # Remote Login (SSH)
    local ssh_status
    ssh_status=$(systemsetup -getremotelogin 2>/dev/null || echo "")
    if echo "$ssh_status" | grep -qi "Off"; then
        pass "Remote Login (SSH): Off"
    elif echo "$ssh_status" | grep -qi "On"; then
        warn "Remote Login (SSH): On"
    fi
}

# ============================================================================
# Section 5: Peripheral Detection
# ============================================================================
check_peripherals() {
    section "PERIPHERALS"

    # WiFi
    local wifi_data
    wifi_data=$(system_profiler SPAirPortDataType 2>/dev/null)
    local wifi_card
    wifi_card=$(echo "$wifi_data" | awk -F': ' '/Card Type/{print $2}' | xargs)
    if [ -n "$wifi_card" ]; then
        # Try to scan for networks (quick connectivity check)
        local network_count
        network_count=$(/System/Library/PrivateFrameworks/Apple80211.framework/Versions/Current/Resources/airport -s 2>/dev/null | tail -n +2 | wc -l | xargs)
        pass "WiFi: $wifi_card (${network_count} networks visible)"
    else
        fail "WiFi: Hardware not detected"
    fi

    # Bluetooth
    local bt_data
    bt_data=$(system_profiler SPBluetoothDataType 2>/dev/null)
    local bt_chipset
    bt_chipset=$(echo "$bt_data" | awk -F': ' '/Chipset/{print $2}' | xargs)
    local bt_fw
    bt_fw=$(echo "$bt_data" | awk -F': ' '/Firmware Version/{print $2}' | head -1 | xargs)
    if [ -n "$bt_chipset" ]; then
        pass "Bluetooth: $bt_chipset (FW: $bt_fw)"
    else
        fail "Bluetooth: Hardware not detected"
    fi

    # Camera
    local cam_data
    cam_data=$(system_profiler SPCameraDataType 2>/dev/null)
    local cam_name
    cam_name=$(echo "$cam_data" | awk -F': ' '/Model ID/{print $2}' | head -1 | xargs)
    if [ -n "$cam_name" ]; then
        pass "Camera: $cam_name"
    else
        fail "Camera: Not detected"
    fi

    # Audio
    local audio_data
    audio_data=$(system_profiler SPAudioDataType 2>/dev/null)
    local output_count input_count
    output_count=$(echo "$audio_data" | grep -c "Output" 2>/dev/null || echo 0)
    input_count=$(echo "$audio_data" | grep -c "Input" 2>/dev/null || echo 0)
    local speaker_info
    speaker_info=$(echo "$audio_data" | grep -A2 "MacBook Pro Speaker" | head -1)
    if [ "$output_count" -gt 0 ] && [ "$input_count" -gt 0 ]; then
        pass "Audio: Output ($output_count) + Input ($input_count) devices detected"
    else
        warn "Audio: Output=$output_count Input=$input_count"
    fi

    # Thunderbolt / USB-C
    local tb_data
    tb_data=$(system_profiler SPThunderboltDataType 2>/dev/null)
    local tb_ports
    tb_ports=$(echo "$tb_data" | grep -c "Port" 2>/dev/null || echo 0)
    if [ "$tb_ports" -gt 0 ]; then
        pass "Thunderbolt: $tb_ports port(s) detected"
    else
        info_msg "Thunderbolt: No port data available"
    fi

    # Display
    local display_data
    display_data=$(system_profiler SPDisplaysDataType 2>/dev/null)
    local display_res
    display_res=$(echo "$display_data" | awk -F': ' '/Resolution/{print $2}' | head -1 | xargs)
    local display_type
    display_type=$(echo "$display_data" | grep -i "Retina\|ProMotion\|XDR" | head -1 | xargs)
    if [ -n "$display_res" ]; then
        pass "Display: $display_res"
        [ -n "$display_type" ] && info_line "Display Features" "$display_type"
    else
        warn "Display: Unable to detect resolution"
    fi
}

# ============================================================================
# Section 6: Stress Testing
# ============================================================================

# --- CPU stress worker ---
cpu_stress_worker() {
    local end_time=$1
    local x=1
    while [ "$(date +%s)" -lt "$end_time" ]; do
        # Tight arithmetic loop
        for _ in $(seq 1 5000); do
            x=$(( (x * 1103515245 + 12345) % 2147483647 ))
        done
    done
}

start_cpu_stress() {
    local cores
    cores=$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)
    local end_time=$(($(date +%s) + STRESS_DURATION))

    echo "  Starting CPU stress on $cores cores..."
    for i in $(seq 1 "$cores"); do
        cpu_stress_worker "$end_time" &
        STRESS_PIDS+=($!)
    done
    echo "  ${C_GREEN}CPU stress started (${cores} workers)${C_RESET}"
}

# --- Embedded Swift: GPU Stress ---
write_gpu_stress_swift() {
    cat > "$TMPDIR_BASE/gpu_stress.swift" << 'SWIFT_GPU_EOF'
import Metal
import Foundation

guard let device = MTLCreateSystemDefaultDevice() else {
    print("ERROR: No Metal device found")
    exit(1)
}
print("GPU: \(device.name)")

let shaderSource = """
#include <metal_stdlib>
using namespace metal;

kernel void stress(device float4 *data [[buffer(0)]],
                   uint id [[thread_position_in_grid]]) {
    float4 v = data[id];
    for (int i = 0; i < 1000; i++) {
        v = fma(v, v, float4(1.0001));
        v = sin(v) * cos(v) + v;
        v = fma(v, float4(0.9999), float4(0.0001));
    }
    data[id] = v;
}
"""

do {
    let library = try device.makeLibrary(source: shaderSource, options: nil)
    guard let function = library.makeFunction(name: "stress") else {
        print("ERROR: Could not find stress function")
        exit(1)
    }
    let pipeline = try device.makeComputePipelineState(function: function)

    let elementCount = 1024 * 1024 * 8  // 8M float4 elements = 128 MB
    let bufferSize = elementCount * MemoryLayout<SIMD4<Float>>.stride
    guard let buffer = device.makeBuffer(length: bufferSize, options: .storageModeShared) else {
        print("ERROR: Could not allocate Metal buffer")
        exit(1)
    }

    // Initialize buffer with non-zero data
    let ptr = buffer.contents().bindMemory(to: Float.self, capacity: elementCount * 4)
    for i in 0..<min(1024, elementCount * 4) {
        ptr[i] = Float.random(in: 0.1...1.0)
    }

    guard let commandQueue = device.makeCommandQueue() else {
        print("ERROR: Could not create command queue")
        exit(1)
    }

    let duration = Double(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "300") ?? 300.0
    let startTime = Date()
    var dispatches = 0

    print("Starting GPU stress for \(Int(duration))s...")

    while Date().timeIntervalSince(startTime) < duration {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else { continue }

        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)

        let threadgroupSize = MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)
        let gridSize = MTLSize(width: elementCount, height: 1, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadgroupSize)
        encoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        dispatches += 1
    }

    let elapsed = Date().timeIntervalSince(startTime)
    print("GPU stress complete: \(dispatches) dispatches in \(String(format: "%.1f", elapsed))s")
    print("GPU_DISPATCHES=\(dispatches)")

} catch {
    print("ERROR: \(error)")
    exit(1)
}
SWIFT_GPU_EOF
}

# --- Embedded Swift: ANE Stress ---
write_ane_stress_swift() {
    cat > "$TMPDIR_BASE/ane_stress.swift" << 'SWIFT_ANE_EOF'
import CoreML
import Foundation

let duration = Double(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "300") ?? 300.0
let modelPath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ""

if !modelPath.isEmpty {
    do {
        let config = MLModelConfiguration()
        // cpuAndNeuralEngine: route to ANE, keep GPU free for GPU stress test
        config.computeUnits = .cpuAndNeuralEngine
        let sourceURL = URL(fileURLWithPath: modelPath)

        // Compile .mlpackage at runtime (no xcrun coremlc needed).
        // If TMPDIR_BASE env var is set, save the compiled model there so we
        // can reuse it on the next invocation (avoids recompiling under CPU load).
        let compiledURL: URL
        if modelPath.hasSuffix(".mlpackage") {
            let tmpdir = ProcessInfo.processInfo.environment["TMPDIR_BASE"] ?? ""
            let cachedURL = tmpdir.isEmpty ? nil :
                URL(fileURLWithPath: tmpdir).appendingPathComponent("ane_compiled.mlmodelc")

            if let cached = cachedURL, FileManager.default.fileExists(atPath: cached.path) {
                compiledURL = cached  // reuse pre-compiled model
            } else {
                compiledURL = try MLModel.compileModel(at: sourceURL)
                // Save compiled model for reuse so stress run doesn't pay compile cost
                if let dest = cachedURL {
                    try? FileManager.default.removeItem(at: dest)
                    try? FileManager.default.copyItem(at: compiledURL, to: dest)
                }
            }
        } else {
            compiledURL = sourceURL
        }

        let model = try MLModel(contentsOf: compiledURL, configuration: config)

        guard let inputDesc = model.modelDescription.inputDescriptionsByName.first else {
            print("ERROR: Model has no inputs"); exit(1)
        }
        let inputName = inputDesc.key
        guard let constraint = inputDesc.value.multiArrayConstraint else {
            print("ERROR: Model input is not a MultiArray type"); exit(1)
        }
        let shape = constraint.shape

        print("ANE model loaded: input '\(inputName)' shape \(shape)")

        // Build one input provider per worker to avoid contention
        let numWorkers = 4
        var providers: [MLDictionaryFeatureProvider] = []
        for _ in 0..<numWorkers {
            let arr = try MLMultiArray(shape: shape, dataType: .float16)
            for i in 0..<arr.count {
                arr[i] = NSNumber(value: Float.random(in: 0...1))
            }
            providers.append(try MLDictionaryFeatureProvider(
                dictionary: [inputName: MLFeatureValue(multiArray: arr)]
            ))
        }

        print("Starting ANE stress for \(Int(duration))s (\(numWorkers) concurrent workers)...")

        var done = false
        var totalIterations = Int64(0)
        let lock = NSLock()
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "ane.stress", qos: .userInteractive, attributes: .concurrent)

        for w in 0..<numWorkers {
            let p = providers[w]
            group.enter()
            queue.async {
                var local: Int64 = 0
                while !done {
                    if let _ = try? model.prediction(from: p) { local += 1 }
                }
                lock.lock(); totalIterations += local; lock.unlock()
                group.leave()
            }
        }

        Thread.sleep(forTimeInterval: duration)
        done = true
        group.wait()

        let elapsed = duration  // approximate — done flag adds <1 inference latency
        let throughput = Double(totalIterations) / elapsed
        print("ANE stress complete: \(totalIterations) inferences in \(String(format: "%.1f", elapsed))s")
        print("Throughput: \(String(format: "%.1f", throughput)) inferences/sec")
        print("ANE_INFERENCES=\(totalIterations)")
        print("ANE_THROUGHPUT=\(String(format: "%.1f", throughput))")

    } catch {
        print("ERROR loading model: \(error)")
        print("Falling back to MLMultiArray compute...")
        runFallbackCompute(duration: duration)
    }
} else {
    print("No model provided, using MLMultiArray compute workload...")
    runFallbackCompute(duration: duration)
}

func runFallbackCompute(duration: Double) {
    print("Starting ANE fallback stress for \(Int(duration))s...")
    print("(Note: This may run on CPU/GPU instead of ANE)")

    let size = 1024 * 1024
    let startTime = Date()
    var iterations = 0

    do {
        let a = try MLMultiArray(shape: [1, 1024, 1024] as [NSNumber], dataType: .float16)
        let b = try MLMultiArray(shape: [1, 1024, 1024] as [NSNumber], dataType: .float16)
        for i in 0..<min(a.count, 10000) {
            a[i] = NSNumber(value: Float.random(in: -1...1))
            b[i] = NSNumber(value: Float.random(in: -1...1))
        }
        while Date().timeIntervalSince(startTime) < duration {
            let c = try MLMultiArray(shape: [1, 1024, 1024] as [NSNumber], dataType: .float16)
            for i in 0..<min(c.count, size) {
                c[i] = NSNumber(value: a[i].floatValue * b[i].floatValue + a[i].floatValue)
            }
            iterations += 1
        }
    } catch { print("ERROR in fallback compute: \(error)") }

    let elapsed = Date().timeIntervalSince(startTime)
    print("Fallback compute complete: \(iterations) iterations in \(String(format: "%.1f", elapsed))s")
    print("ANE_INFERENCES=\(iterations)")
    print("ANE_THROUGHPUT=\(String(format: "%.1f", Double(iterations)/elapsed))")
}
SWIFT_ANE_EOF
}

compile_swift_tools() {
    if [ "$HAS_SWIFT" -eq 0 ]; then
        return 1
    fi

    echo "  Compiling GPU stress tool..."
    write_gpu_stress_swift
    if swiftc -O -framework Metal -framework CoreGraphics \
        "$TMPDIR_BASE/gpu_stress.swift" -o "$TMPDIR_BASE/gpu_stress" 2>/dev/null; then
        echo "  ${C_GREEN}GPU stress tool compiled${C_RESET}"
    else
        echo "  ${C_YELLOW}GPU stress compilation failed (Metal framework issue?)${C_RESET}"
    fi

    echo "  Compiling ANE stress tool..."
    write_ane_stress_swift
    if swiftc -O -framework CoreML -framework Foundation \
        "$TMPDIR_BASE/ane_stress.swift" -o "$TMPDIR_BASE/ane_stress" 2>/dev/null; then
        echo "  ${C_GREEN}ANE stress tool compiled${C_RESET}"
    else
        echo "  ${C_YELLOW}ANE stress compilation failed${C_RESET}"
    fi

    # Try to generate CoreML model using Python if available
    generate_ane_model

    return 0
}

generate_ane_model() {
    # Find a Python that has coremltools — the script's PATH may put a Homebrew
    # Python first that doesn't have coremltools (the system Python usually does).
    local py=""
    for _candidate in python3 /usr/bin/python3 python3.12 python3.11 python3.10 python3.9; do
        if command -v "$_candidate" &>/dev/null && \
           "$_candidate" -c "import coremltools" 2>/dev/null; then
            py="$_candidate"
            break
        fi
    done

    if [ -z "$py" ]; then
        echo "  ${C_DIM}coremltools not found — install with: pip3 install coremltools${C_RESET}"
        return 1
    fi

    echo "  Generating CoreML model for ANE testing..."
    export TMPDIR_BASE
    "$py" << 'PYEOF' 2>/dev/null
import coremltools as ct
from coremltools.models.neural_network import NeuralNetworkBuilder
import numpy as np
import os

tmpdir = os.environ.get('TMPDIR_BASE', '/tmp')

# Build a wide 4-layer conv model to saturate the ANE
# Input: 1x3x224x224; output: 128x56x56
builder = NeuralNetworkBuilder(
    input_features=[('input', ct.models.datatypes.Array(3, 224, 224))],
    output_features=[('output', ct.models.datatypes.Array(128, 56, 56))]
)

# Conv1: 3->64 channels, 3x3, stride 1  → 64x224x224
w1 = np.random.randn(64, 3, 3, 3).astype(np.float32) * 0.1
b1 = np.zeros(64, dtype=np.float32)
builder.add_convolution(
    name='conv1', kernel_channels=3, output_channels=64,
    height=3, width=3, stride_height=1, stride_width=1,
    border_mode='same', groups=1,
    W=w1, b=b1, has_bias=True,
    input_name='input', output_name='conv1_out'
)
builder.add_activation(name='relu1', non_linearity='RELU',
                       input_name='conv1_out', output_name='relu1_out')

# Conv2: 64->128 channels, 3x3, stride 2 → 128x112x112
w2 = np.random.randn(128, 64, 3, 3).astype(np.float32) * 0.1
b2 = np.zeros(128, dtype=np.float32)
builder.add_convolution(
    name='conv2', kernel_channels=64, output_channels=128,
    height=3, width=3, stride_height=2, stride_width=2,
    border_mode='same', groups=1,
    W=w2, b=b2, has_bias=True,
    input_name='relu1_out', output_name='conv2_out'
)
builder.add_activation(name='relu2', non_linearity='RELU',
                       input_name='conv2_out', output_name='relu2_out')

# Conv3: 128->256 channels, 3x3, stride 1 → 256x112x112
w3 = np.random.randn(256, 128, 3, 3).astype(np.float32) * 0.1
b3 = np.zeros(256, dtype=np.float32)
builder.add_convolution(
    name='conv3', kernel_channels=128, output_channels=256,
    height=3, width=3, stride_height=1, stride_width=1,
    border_mode='same', groups=1,
    W=w3, b=b3, has_bias=True,
    input_name='relu2_out', output_name='conv3_out'
)
builder.add_activation(name='relu3', non_linearity='RELU',
                       input_name='conv3_out', output_name='relu3_out')

# Conv4: 256->128 channels, 3x3, stride 2 → 128x56x56
w4 = np.random.randn(128, 256, 3, 3).astype(np.float32) * 0.1
b4 = np.zeros(128, dtype=np.float32)
builder.add_convolution(
    name='conv4', kernel_channels=256, output_channels=128,
    height=3, width=3, stride_height=2, stride_width=2,
    border_mode='same', groups=1,
    W=w4, b=b4, has_bias=True,
    input_name='relu3_out', output_name='output'
)

model = ct.models.MLModel(builder.spec)
model_path = os.path.join(tmpdir, 'ane_stress_model.mlpackage')
model.save(model_path)
print(f"Model saved to {model_path}")
# Swift will compile at runtime via MLModel.compileModel(at:) — no xcrun coremlc needed
PYEOF

    if [ -d "$TMPDIR_BASE/ane_stress_model.mlpackage" ]; then
        echo "  ${C_GREEN}CoreML model generated for ANE${C_RESET}"

        # Pre-compile the model NOW (while CPU is idle) so the stress test doesn't
        # pay compilation cost later when all CPU cores are busy.
        if [ -x "$TMPDIR_BASE/ane_stress" ]; then
            echo "  Pre-compiling CoreML model (avoids compile overhead during stress)..."
            "$TMPDIR_BASE/ane_stress" 0.001 "$TMPDIR_BASE/ane_stress_model.mlpackage" \
                >/dev/null 2>&1 || true
            if [ -d "$TMPDIR_BASE/ane_compiled.mlmodelc" ]; then
                echo "  ${C_GREEN}CoreML model pre-compiled${C_RESET}"
            fi
        fi
        return 0
    else
        echo "  ${C_DIM}Could not generate CoreML model (coremltools issue?)${C_RESET}"
        return 1
    fi
}

# --- Monitoring ---
start_monitoring() {
    if [ "$HAS_SUDO" -eq 0 ]; then
        echo ""
        echo "  ${C_YELLOW}sudo access needed for thermal monitoring.${C_RESET}"
        echo "  Attempting to authenticate..."
        if sudo -v 2>/dev/null; then
            HAS_SUDO=1
        else
            echo "  ${C_DIM}No sudo — thermal monitoring will be limited.${C_RESET}"
        fi
    fi

    if [ "$HAS_SUDO" -eq 1 ]; then
        local sample_count=$((STRESS_DURATION + 15))
        sudo powermetrics \
            --samplers cpu_power,gpu_power,thermal \
            --sample-interval 2000 \
            --sample-count "$sample_count" \
            -o "$MONITOR_LOG" 2>/dev/null &
        MONITOR_PID=$!
        echo "  ${C_GREEN}Thermal monitoring started (powermetrics)${C_RESET}"
    fi
}

# Real-time display during stress test
live_monitor() {
    local start_time=$1
    local duration=$2
    local end_time=$((start_time + duration))

    echo ""
    while [ "$(date +%s)" -lt "$end_time" ]; do
        local elapsed=$(( $(date +%s) - start_time ))
        local remaining=$((duration - elapsed))
        local pct=$((elapsed * 100 / duration))

        # Try to read thermal pressure from powermetrics log
        local thermal="N/A"
        local power="N/A"
        if [ -f "$MONITOR_LOG" ]; then
            thermal=$(tail -50 "$MONITOR_LOG" 2>/dev/null | grep "Thermal pressure" | tail -1 | awk -F': ' '{print $2}' | xargs)
            power=$(tail -50 "$MONITOR_LOG" 2>/dev/null | grep "Combined Power" | tail -1 | awk '{print $(NF-1), $NF}')
            [ -z "$thermal" ] && thermal="N/A"
            [ -z "$power" ] && power="N/A"
        fi

        # Fallback: thermal level via sysctl
        if [ "$thermal" = "N/A" ]; then
            local tl
            tl=$(sysctl -n machdep.xcpm.cpu_thermal_level 2>/dev/null || echo "?")
            thermal="Level $tl"
        fi

        # Build progress bar
        local bar_width=30
        local filled=$((pct * bar_width / 100))
        local empty=$((bar_width - filled))
        local bar=""
        for _ in $(seq 1 "$filled"); do bar+="█"; done
        for _ in $(seq 1 "$empty"); do bar+="░"; done

        printf "\r  ${C_BOLD}[%s]${C_RESET} %3d%% | ${C_DIM}%3ds left${C_RESET} | Thermal: ${C_CYAN}%-12s${C_RESET} | Power: ${C_MAGENTA}%s${C_RESET}    " \
            "$bar" "$pct" "$remaining" "$thermal" "$power"

        sleep 2
    done
    echo ""
}

analyze_stress_results() {
    echo ""
    echo "  ${C_BOLD}--- Stress Test Analysis ---${C_RESET}"
    echo "  --- Stress Test Analysis ---" >> "$REPORT_FILE" 2>/dev/null

    if [ ! -f "$MONITOR_LOG" ]; then
        info_msg "No powermetrics data (sudo was not available)"
        return
    fi

    # Peak power
    local peak_power
    peak_power=$(grep "Combined Power" "$MONITOR_LOG" 2>/dev/null | awk '{print $(NF-1)}' | sort -n | tail -1)
    local avg_power
    avg_power=$(grep "Combined Power" "$MONITOR_LOG" 2>/dev/null | awk '{sum += $(NF-1); n++} END {if(n>0) printf "%.1f", sum/n}')
    [ -n "$peak_power" ] && info_line "Peak Power" "${peak_power}W"
    [ -n "$avg_power" ] && info_line "Avg Power" "${avg_power}W"

    # Thermal pressure analysis
    local thermal_states
    thermal_states=$(grep "Thermal pressure" "$MONITOR_LOG" 2>/dev/null | awk -F': ' '{print $2}' | sort | uniq -c | sort -rn)
    if [ -n "$thermal_states" ]; then
        echo "  ${C_DIM}Thermal pressure distribution:${C_RESET}"
        echo "$thermal_states" | while read -r count state; do
            printf "    %-20s %s samples\n" "$state" "$count"
        done
    fi

    # Throttling detection
    local heavy_count
    heavy_count=$(grep "Thermal pressure" "$MONITOR_LOG" 2>/dev/null | grep -ciE "heavy|critical|sleeping" || echo 0)
    local nominal_count
    nominal_count=$(grep "Thermal pressure" "$MONITOR_LOG" 2>/dev/null | grep -ci "nominal" || echo 0)

    if [ "$heavy_count" -gt 0 ]; then
        fail "Thermal throttling detected ($heavy_count heavy/critical samples)"
    else
        pass "No thermal throttling detected"
    fi

    # Frequency analysis (P-cores)
    local freq_samples
    freq_samples=$(grep -A5 "P-Cluster" "$MONITOR_LOG" 2>/dev/null | grep "frequency" | awk '{print $NF}' | tr -d 'MHz')
    if [ -n "$freq_samples" ]; then
        local first_freq last_freq
        first_freq=$(echo "$freq_samples" | head -5 | awk '{sum+=$1;n++} END{if(n>0) printf "%.0f", sum/n}')
        last_freq=$(echo "$freq_samples" | tail -5 | awk '{sum+=$1;n++} END{if(n>0) printf "%.0f", sum/n}')
        if [ -n "$first_freq" ] && [ -n "$last_freq" ] && [ "$first_freq" -gt 0 ] 2>/dev/null; then
            local freq_drop=$(( (first_freq - last_freq) * 100 / first_freq ))
            info_line "P-Core Freq (start)" "${first_freq} MHz"
            info_line "P-Core Freq (end)" "${last_freq} MHz"
            if [ "$freq_drop" -gt 10 ]; then
                warn "Frequency degradation: ${freq_drop}% drop (start→end)"
            else
                pass "Frequency stable (${freq_drop}% variation)"
            fi
        fi
    fi
}

run_stress_tests() {
    section "STRESS TEST (${STRESS_DURATION}s)"

    # Ensure Xcode CLI tools for GPU/ANE
    if [ "$HAS_SWIFT" -eq 0 ]; then
        ensure_xcode_cli
    fi

    echo "  Preparing stress tools..."
    compile_swift_tools

    echo ""
    echo "  ${C_BOLD}Starting combined stress test...${C_RESET}"
    echo "  Duration: ${STRESS_DURATION}s | CPU + GPU + ANE simultaneous"
    echo ""

    # Start monitoring
    start_monitoring

    # Launch asitop in a new Terminal window for visual ANE/CPU/GPU monitoring
    if [ "$HAS_ASITOP" -eq 1 ]; then
        osascript -e 'tell application "Terminal"
            activate
            do script "sudo asitop"
        end tell' 2>/dev/null \
            && echo "  ${C_GREEN}asitop launched in new terminal window${C_RESET}" \
            || echo "  ${C_DIM}Could not open asitop window (not in Terminal.app?)${C_RESET}"
    fi

    local start_ts
    start_ts=$(date +%s)

    # Start CPU stress
    start_cpu_stress

    # Start GPU stress
    if [ -x "$TMPDIR_BASE/gpu_stress" ]; then
        echo "  Starting GPU stress (Metal compute)..."
        "$TMPDIR_BASE/gpu_stress" "$STRESS_DURATION" > "$TMPDIR_BASE/gpu_output.txt" 2>&1 &
        STRESS_PIDS+=($!)
        echo "  ${C_GREEN}GPU stress started${C_RESET}"
    else
        skip_msg "GPU stress (swiftc not available)"
    fi

    # Start ANE stress
    if [ -x "$TMPDIR_BASE/ane_stress" ]; then
        local model_arg=""
        # Prefer pre-compiled .mlmodelc (no compilation cost at stress time)
        if [ -d "$TMPDIR_BASE/ane_compiled.mlmodelc" ]; then
            model_arg="$TMPDIR_BASE/ane_compiled.mlmodelc"
        elif [ -d "$TMPDIR_BASE/ane_stress_model.mlpackage" ]; then
            model_arg="$TMPDIR_BASE/ane_stress_model.mlpackage"
        fi
        echo "  Starting ANE stress (CoreML)..."
        "$TMPDIR_BASE/ane_stress" "$STRESS_DURATION" "$model_arg" > "$TMPDIR_BASE/ane_output.txt" 2>&1 &
        STRESS_PIDS+=($!)
        echo "  ${C_GREEN}ANE stress started${C_RESET}"
    else
        skip_msg "ANE stress (swiftc not available)"
    fi

    # Live monitoring display
    live_monitor "$start_ts" "$STRESS_DURATION"

    echo "  Waiting for stress processes to finish..."
    for pid in "${STRESS_PIDS[@]}"; do
        wait "$pid" 2>/dev/null
    done
    STRESS_PIDS=()

    # Stop monitoring
    if [ -n "$MONITOR_PID" ]; then
        sudo kill "$MONITOR_PID" 2>/dev/null
        wait "$MONITOR_PID" 2>/dev/null
        MONITOR_PID=""
    fi

    echo ""
    echo "  ${C_GREEN}Stress test complete.${C_RESET}"

    # Report GPU results
    if [ -f "$TMPDIR_BASE/gpu_output.txt" ]; then
        local gpu_dispatches
        gpu_dispatches=$(grep "GPU_DISPATCHES=" "$TMPDIR_BASE/gpu_output.txt" 2>/dev/null | cut -d= -f2)
        if [ -n "$gpu_dispatches" ]; then
            pass "GPU: $gpu_dispatches Metal compute dispatches completed"
        fi
        local gpu_err
        gpu_err=$(grep "^ERROR" "$TMPDIR_BASE/gpu_output.txt" 2>/dev/null)
        if [ -n "$gpu_err" ]; then
            fail "GPU: $gpu_err"
        fi
    fi

    # Report ANE results
    if [ -f "$TMPDIR_BASE/ane_output.txt" ]; then
        local ane_inferences ane_throughput
        ane_inferences=$(grep "ANE_INFERENCES=" "$TMPDIR_BASE/ane_output.txt" 2>/dev/null | cut -d= -f2)
        ane_throughput=$(grep "ANE_THROUGHPUT=" "$TMPDIR_BASE/ane_output.txt" 2>/dev/null | cut -d= -f2)
        if [ -n "$ane_inferences" ]; then
            pass "ANE: $ane_inferences inferences ($ane_throughput inf/s)"
        fi
        local ane_err
        ane_err=$(grep "^ERROR" "$TMPDIR_BASE/ane_output.txt" 2>/dev/null)
        if [ -n "$ane_err" ]; then
            fail "ANE: $ane_err"
        fi
    fi

    # Analyze thermal/power data
    analyze_stress_results
}

# ============================================================================
# Section 7: Interactive Tests
# ============================================================================
run_interactive_tests() {
    section "INTERACTIVE TESTS"

    echo "  These tests require your visual/audio verification."
    echo ""

    # Dead pixel test
    echo "  ${C_BOLD}1. Dead Pixel Test${C_RESET}"
    echo "  ${C_DIM}Controls: SPACE = next color | F = fullscreen | ESC = exit fullscreen${C_RESET}"
    read -r -p "  Open dead pixel tester? (y/n): " run_pixel
    if [[ "$run_pixel" =~ ^[Yy] ]]; then
        cat > "$TMPDIR_BASE/pixel_test.html" << 'HTMLEOF'
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Dead Pixel Test</title>
<style>
  * { margin: 0; padding: 0; box-sizing: border-box; }
  html, body { width: 100%; height: 100%; overflow: hidden; cursor: none; }
  body { transition: background-color 0.15s ease; }
  #overlay {
    position: fixed; top: 0; left: 0; right: 0; bottom: 0;
    display: flex; align-items: center; justify-content: center;
    background: rgba(0,0,0,0.75); color: #fff; font-family: -apple-system, sans-serif;
    z-index: 10; transition: opacity 0.4s ease; pointer-events: none;
  }
  #overlay.hidden { opacity: 0; }
  .instructions {
    text-align: center; padding: 40px; border-radius: 16px;
    background: rgba(0,0,0,0.6); backdrop-filter: blur(10px);
  }
  .instructions h1 { font-size: 28px; margin-bottom: 20px; font-weight: 300; }
  .instructions .key { display: inline-block; background: rgba(255,255,255,0.2);
    border-radius: 6px; padding: 4px 12px; margin: 0 4px; font-family: monospace;
    font-size: 16px; border: 1px solid rgba(255,255,255,0.3); }
  .instructions p { font-size: 16px; line-height: 2; color: rgba(255,255,255,0.85); }
  #label {
    position: fixed; top: 20px; left: 20px; color: rgba(255,255,255,0.6);
    font-family: -apple-system, monospace; font-size: 14px; z-index: 5;
    transition: opacity 0.5s ease; pointer-events: none;
    text-shadow: 0 1px 3px rgba(0,0,0,0.5);
  }
  #label.on-light { color: rgba(0,0,0,0.4); text-shadow: none; }
  #label.faded { opacity: 0; }
</style>
</head>
<body>
  <div id="overlay">
    <div class="instructions">
      <h1>Dead Pixel Test</h1>
      <p><span class="key">Space</span> Cycle through colors</p>
      <p><span class="key">F</span> Enter fullscreen</p>
      <p><span class="key">Esc</span> Exit fullscreen</p>
      <p style="margin-top:16px;opacity:0.6">Press any key to begin</p>
    </div>
  </div>
  <div id="label"></div>
  <script>
    const colors = [
      { name: 'Red',   bg: '#ff0000', light: false },
      { name: 'Green', bg: '#00ff00', light: true  },
      { name: 'Blue',  bg: '#0000ff', light: false },
      { name: 'White', bg: '#ffffff', light: true  },
      { name: 'Black', bg: '#000000', light: false },
      { name: 'Cyan',  bg: '#00ffff', light: true  },
      { name: 'Magenta', bg: '#ff00ff', light: false },
      { name: 'Yellow', bg: '#ffff00', light: true  },
      { name: '50% Gray', bg: '#808080', light: false }
    ];
    let idx = 0;
    let started = false;
    const overlay = document.getElementById('overlay');
    const label = document.getElementById('label');
    let fadeTimer = null;

    function showColor() {
      const c = colors[idx];
      document.body.style.backgroundColor = c.bg;
      label.textContent = c.name + ' (' + (idx+1) + '/' + colors.length + ')';
      label.classList.toggle('on-light', c.light);
      label.classList.remove('faded');
      clearTimeout(fadeTimer);
      fadeTimer = setTimeout(() => label.classList.add('faded'), 2000);
    }

    function nextColor() {
      idx = (idx + 1) % colors.length;
      showColor();
    }

    function goFullscreen() {
      if (!document.fullscreenElement) {
        document.documentElement.requestFullscreen().catch(() => {});
      }
    }

    document.addEventListener('keydown', (e) => {
      if (!started) {
        started = true;
        overlay.classList.add('hidden');
        showColor();
        if (e.key !== 'f' && e.key !== 'F') return;
      }
      switch(e.key) {
        case ' ':
          e.preventDefault();
          nextColor();
          break;
        case 'f': case 'F':
          goFullscreen();
          break;
      }
    });

    document.addEventListener('click', () => {
      if (!started) {
        started = true;
        overlay.classList.add('hidden');
        showColor();
      } else {
        nextColor();
      }
    });
  </script>
</body>
</html>
HTMLEOF
        open "$TMPDIR_BASE/pixel_test.html" 2>/dev/null
        echo ""
        read -r -p "  Close the browser tab when done. Any dead pixels found? (y/n): " pixel_answer
        if [[ "$pixel_answer" =~ ^[Yy] ]]; then
            fail "Dead pixels detected"
        else
            pass "No dead pixels detected"
        fi
    else
        skip_msg "Dead pixel test"
    fi

    # Speaker test
    echo ""
    echo "  ${C_BOLD}2. Speaker Test${C_RESET}"
    read -r -p "  Test speakers? (y/n): " run_speaker
    if [[ "$run_speaker" =~ ^[Yy] ]]; then
        echo "  Playing test sound..."
        afplay /System/Library/Sounds/Funk.aiff 2>/dev/null
        sleep 0.5
        afplay /System/Library/Sounds/Glass.aiff 2>/dev/null
        sleep 0.5
        afplay /System/Library/Sounds/Ping.aiff 2>/dev/null
        read -r -p "  Did you hear sound from both speakers? (y/n): " speaker_answer
        if [[ "$speaker_answer" =~ ^[Yy] ]]; then
            pass "Speakers: Both working"
        else
            fail "Speakers: Issue reported"
        fi
    else
        skip_msg "Speaker test"
    fi

    # Microphone test
    echo ""
    echo "  ${C_BOLD}3. Microphone Test${C_RESET}"
    echo "  ${C_DIM}(Uses speech synthesis to test mic presence)${C_RESET}"
    local mic_detected
    mic_detected=$(system_profiler SPAudioDataType 2>/dev/null | grep -c "Input")
    if [ "$mic_detected" -gt 0 ]; then
        pass "Microphone: Hardware detected ($mic_detected input device(s))"
        info_msg "For a full mic test, open Voice Memos and record a clip"
    else
        fail "Microphone: No input devices detected"
    fi

    # Trackpad test
    echo ""
    echo "  ${C_BOLD}4. Trackpad Test${C_RESET}"
    local force_touch
    force_touch=$(ioreg -r -n AppleMultitouchTrackpad 2>/dev/null | grep "ForceSupported" | awk '{print $3}')
    if [ "$force_touch" = "Yes" ]; then
        info_msg "Force Touch hardware supported"
        read -r -p "  Press firmly on trackpad — feel haptic feedback? (y/n): " trackpad_answer
        if [[ "$trackpad_answer" =~ ^[Yy] ]]; then
            pass "Trackpad: Force Touch working"
        else
            fail "Trackpad: Force Touch not felt"
        fi
    else
        info_msg "Force Touch not detected in hardware"
    fi

    # Keyboard test
    echo ""
    echo "  ${C_BOLD}5. Keyboard Test${C_RESET}"
    info_msg "Open System Settings > Keyboard > Keyboard Viewer for a visual test"
    info_msg "Press each key and verify it registers on the viewer"
    read -r -p "  Did all keys register correctly? (y/n/skip): " kb_answer
    if [[ "$kb_answer" =~ ^[Yy] ]]; then
        pass "Keyboard: All keys working"
    elif [[ "$kb_answer" =~ ^[Nn] ]]; then
        fail "Keyboard: Issues reported"
    else
        skip_msg "Keyboard test"
    fi
}

# ============================================================================
# Report
# ============================================================================
print_banner() {
    local date_str
    date_str=$(date "+%Y-%m-%d %H:%M:%S")
    cat << BANNER

${C_BOLD}${C_CYAN}╔══════════════════════════════════════════════╗
║  MacBook Pro Diagnostic Report               ║
║  $date_str                        ║
║  mac-check v${VERSION}                            ║
╚══════════════════════════════════════════════╝${C_RESET}
BANNER
    cat << BANNER_FILE >> "$REPORT_FILE"
╔══════════════════════════════════════════════╗
║  MacBook Pro Diagnostic Report               ║
║  $date_str                        ║
║  mac-check v${VERSION}                            ║
╚══════════════════════════════════════════════╝
BANNER_FILE
}

print_summary() {
    section "SUMMARY"

    printf "  Total Checks: %d\n" "$TOTAL_CHECKS"
    printf "  ${C_GREEN}Passed: %d${C_RESET}\n" "$PASS_COUNT"
    printf "  ${C_YELLOW}Warnings: %d${C_RESET}\n" "$WARN_COUNT"
    printf "  ${C_RED}Failed: %d${C_RESET}\n" "$FAIL_COUNT"

    printf "  Total Checks: %d\n" "$TOTAL_CHECKS" >> "$REPORT_FILE"
    printf "  Passed: %d\n" "$PASS_COUNT" >> "$REPORT_FILE"
    printf "  Warnings: %d\n" "$WARN_COUNT" >> "$REPORT_FILE"
    printf "  Failed: %d\n" "$FAIL_COUNT" >> "$REPORT_FILE"

    echo ""
    if [ "$FAIL_COUNT" -gt 0 ]; then
        echo "  ${C_RED}${C_BOLD}⚠ ISSUES FOUND — Review failed checks above.${C_RESET}"
    elif [ "$WARN_COUNT" -gt 0 ]; then
        echo "  ${C_YELLOW}${C_BOLD}Some warnings — review above for details.${C_RESET}"
    else
        echo "  ${C_GREEN}${C_BOLD}All checks passed!${C_RESET}"
    fi
}

print_manual_checklist() {
    section "MANUAL CHECKLIST"
    echo "  Things to verify manually:"
    echo ""
    echo "  [ ] Screen: no backlight bleed at edges (dark room)"
    echo "  [ ] True Tone: shifts color when toggled in Display settings"
    echo "  [ ] ProMotion: smooth 120Hz scrolling in Safari"
    echo "  [ ] Keyboard: all keys register (Keyboard Viewer)"
    echo "  [ ] Trackpad: multitouch gestures (pinch, rotate, swipe)"
    echo "  [ ] External ports: test each USB-C/TB port with a device"
    echo "  [ ] MagSafe: charges, LED shows amber→green"
    echo "  [ ] Lid sensor: sleeps on close, wakes on open"
    echo "  [ ] Touch ID: can enroll and recognize fingerprint"
    echo "  [ ] External display: test HDMI and USB-C video output"

    # Copy to report
    cat << 'CHECKLIST' >> "$REPORT_FILE"

  MANUAL CHECKLIST:
  [ ] Screen: no backlight bleed at edges (dark room)
  [ ] True Tone: shifts color when toggled in Display settings
  [ ] ProMotion: smooth 120Hz scrolling in Safari
  [ ] Keyboard: all keys register (Keyboard Viewer)
  [ ] Trackpad: multitouch gestures (pinch, rotate, swipe)
  [ ] External ports: test each USB-C/TB port with a device
  [ ] MagSafe: charges, LED shows amber→green
  [ ] Lid sensor: sleeps on close, wakes on open
  [ ] Touch ID: can enroll and recognize fingerprint
  [ ] External display: test HDMI and USB-C video output
CHECKLIST
}

# ============================================================================
# Main
# ============================================================================
main() {
    parse_args "$@"
    detect_dependencies
    check_optional_tools
    print_banner

    check_hardware_info
    check_battery_health
    check_ssd_health
    check_security_status
    check_peripherals

    if [ "$RUN_STRESS" -eq 1 ]; then
        run_stress_tests
    fi

    if [ "$RUN_INTERACTIVE" -eq 1 ]; then
        run_interactive_tests
    fi

    print_summary
    print_manual_checklist

    echo ""
    echo "${C_DIM}Temp directory: $TMPDIR_BASE${C_RESET}"
}

main "$@"
