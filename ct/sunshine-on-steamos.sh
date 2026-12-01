#!/usr/bin/env bash
# ==============================================================================
# SteamOS Streaming LXC for Proxmox VE
# ==============================================================================
# Creates a native Arch Linux gaming LXC running Steam Gaming Mode through
# Gamescope on a virtual (dummy) display, streamed with a natively installed
# Sunshine to Moonlight clients such as the Apple TV.
#
# This is NOT an official Valve SteamOS installation. It is an Arch Linux LXC
# running Steam in a SteamOS-compatible Gamescope Gaming Mode session.
#
# Style: follows community-scripts/ProxmoxVE conventions in a single,
# self-contained file (the container installer is embedded as a heredoc).
# It is intentionally standalone and not directly mergeable upstream in this
# single-file form.
#
# Usage:
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/netwarex/sunshine-on-steamos/main/ct/sunshine-on-steamos.sh)"
#   sunshine-on-steamos.sh              # interactive installation
#   sunshine-on-steamos.sh repair CTID  # repair an existing installation
#   sunshine-on-steamos.sh update CTID  # run the in-container updater
#   sunshine-on-steamos.sh diagnose CTID
#
# Developer mode (community-scripts style):
#   dev_mode="trace,keep,logs,pause" ./sunshine-on-steamos.sh
#     trace  Enable set -x
#     keep   Keep a failed container
#     logs   Preserve detailed logs
#     pause  Pause before running the container installer
#
# Copyright (c) 2026 SteamOS Streaming LXC contributors
# License: MIT
# ==============================================================================

set -Eeuo pipefail
shopt -s inherit_errexit

# ==============================================================================
# Application metadata
# ==============================================================================
APP="SteamOS Streaming"
# shellcheck disable=SC2034  # NSAPP kept for community-scripts convention
NSAPP="steamos-streaming"
INSTALLER_VERSION="1.0.1"

# Pinned Sunshine release (stable channel). Do not resolve "latest" here.
SUNSHINE_VERSION="2026.516.143833"
SUNSHINE_URL="https://github.com/LizardByte/Sunshine/releases/download/v${SUNSHINE_VERSION}/sunshine.AppImage"
SUNSHINE_SHA256="d0ee0a9cfb66f27869b559455f84622d21615047ccf3443c9a2f572ca971c7a2"

# Pinned Heroic release (INSTALL_HEROIC option). Update version + checksum
# together.
HEROIC_VERSION="2.22.1"
HEROIC_URL="https://github.com/Heroic-Games-Launcher/HeroicGamesLauncher/releases/download/v${HEROIC_VERSION}/Heroic-${HEROIC_VERSION}-linux-x86_64.AppImage"
HEROIC_SHA256="e91e3171c8cb8a57acfcfc7f665e8c74c5a80cf088d5ea61a2af5e6bcc537762"

# User-tunable defaults (community-scripts style var_ variables).
var_hostname="${var_hostname:-steamos-stream}"
var_cpu="${var_cpu:-4}"
var_ram="${var_ram:-8192}"
var_swap="${var_swap:-512}"
var_disk="${var_disk:-64}"
var_bridge="${var_bridge:-vmbr0}"
var_net="${var_net:-dhcp}"
var_gateway="${var_gateway:-}"
var_vlan="${var_vlan:-}"
var_mtu="${var_mtu:-}"
var_dns="${var_dns:-}"
var_tags="${var_tags:-gaming;steam;sunshine}"
# shellcheck disable=SC2034  # documented user setting; privileged is the only supported mode in v1
var_unprivileged="${var_unprivileged:-0}"
var_width="${var_width:-1920}"
var_height="${var_height:-1080}"
var_fps="${var_fps:-60}"
var_games_mount="${var_games_mount:-}"
var_keyboard="${var_keyboard:-us}"
var_local_input="${var_local_input:-yes}"
var_ssh="${var_ssh:-no}"
var_release_channel="${var_release_channel:-stable}"
# wayland (sway headless) is the default: the Xorg-dummy path relies on
# gamescope's software-WSI present path, which segfaults on newer
# gamescope/mesa combinations (observed: gamescope 3.16.25 + mesa 26.1.6 on
# Strix Halo, SEGV seconds after the Steam UI attaches). xorg stays available
# as a legacy fallback via this setting or `set-display-server xorg`.
var_display_server="${var_display_server:-wayland}"
# Desktop Mode: KDE Plasma session switchable from the Moonlight app grid
# (Steam Deck style). Installed by default; opt out in advanced mode.
var_desktop_mode="${var_desktop_mode:-yes}"
# GPU selector: bind ALL AMD GPUs into the container (whole /dev/dri) with
# stable udev names (render-egpu/render-igpu by PCI ID - node numbers shift
# when a GPU is attached/detached/reset) and install the in-container
# `set-gpu egpu|igpu|auto` switcher. Offered in advanced mode on multi-GPU
# hosts; auto prefers the eGPU/dGPU when present.
var_multi_gpu="${var_multi_gpu:-no}"
# Decky Loader + the NonSteamLaunchers Decky plugin (Epic/GOG/... launchers
# inside Gaming Mode). Third-party software resolved at install time (Decky:
# latest stable release, NSL: repo main - neither project ships pinnable
# checksummed artifacts). Offered in advanced mode.
var_decky="${var_decky:-no}"
# Heroic Games Launcher (native Linux Epic/GOG client via Legendary): plain
# game files, no EGL directory ACL checks - the reliable installer for
# exFAT/NTFS game disks. Pinned AppImage, extracted like Sunshine.
var_heroic="${var_heroic:-no}"
# Sunshine UDP video packet size (bytes; empty = Sunshine default). Set it
# below your path MTU minus overhead when clients connect through a
# VPN/tunnel (formula per Sunshine docs: max UDP payload - 16, e.g. 1376).
# Server-side support needs Sunshine >= 2026.7xx (inert on the pinned stable).
var_packetsize="${var_packetsize:-}"

LOG_FILE="/var/log/steamos-streaming-installer.log"
CURRENT_PHASE="Initializing"
CTID=""
CT_CREATED=0
HN=""
CORE_COUNT=""
RAM_SIZE=""
SWAP_SIZE=""
DISK_SIZE=""
BRIDGE=""
NET=""
GATE=""
VLAN=""
MTU=""
DNS=""
GPU_RENDER_NODE=""
GPU_PCI_ADDRESS=""
GPU_NAME=""
MULTI_GPU="no"
MULTI_GPU_IGPU_NODE=""
MULTI_GPU_IGPU_ID=""
MULTI_GPU_EGPU_NODE=""
MULTI_GPU_EGPU_ID=""
CPU_PINNING=""
PCORE_LIST=""
PCORE_COUNT=0
STREAM_WIDTH=""
STREAM_HEIGHT=""
STREAM_FPS=""
GAMES_MOUNT=""
KEYBOARD_LAYOUT="us"
LOCAL_INPUT="yes"
ENABLE_SSH="no"
INSTALL_DESKTOP="yes"
PASSWORD_MODE="none"
DECK_PASSWORD=""
CT_STORAGE=""
TEMPLATE_STORAGE=""
TEMPLATE=""
TEMPLATE_PATH=""
CT_IP=""
RELEASE_CHANNEL="stable"

# Developer flags parsed from dev_mode="trace,keep,logs,pause"
DEV_TRACE=0
DEV_KEEP=0
DEV_LOGS=0
DEV_PAUSE=0

# ==============================================================================
# Colors, icons and message output (community-scripts style)
# ==============================================================================
color() {
  YW=$'\033[33m'
  YWB=$'\033[93m'
  # shellcheck disable=SC2034  # BL kept for community-scripts color-set convention
  BL=$'\033[36m'
  RD=$'\033[01;31m'
  BGN=$'\033[4;92m'
  GN=$'\033[1;92m'
  DGN=$'\033[32m'
  CL=$'\033[m'
  BOLD=$'\033[1m'
  TAB="  "
  CM="${TAB}✔️${TAB}"
  CROSS="${TAB}✖️${TAB}"
  INFO="${TAB}💡${TAB}"
  HOURGLASS="${TAB}⏳${TAB}"
}

log_msg() {
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
  echo "[$ts] $1" >>"$LOG_FILE" 2>/dev/null || true
}

msg_info() {
  local msg="$1"
  echo -ne "\r\033[2K${HOURGLASS}${YW}${msg}${CL}"
  log_msg "[INFO] ${msg}"
  if [[ "$DEV_PAUSE" -eq 1 ]]; then
    echo -en "\n${YWB}[PAUSE]${CL} Press Enter to continue..." >&2
    read -r
  fi
}

msg_ok() {
  local msg="$1"
  echo -e "\r\033[2K${CM}${GN}${msg}${CL}"
  log_msg "[OK] ${msg}"
}

msg_warn() {
  local msg="$1"
  echo -e "\r\033[2K${INFO}${YWB}${msg}${CL}" >&2
  log_msg "[WARN] ${msg}"
}

msg_error() {
  local msg="$1"
  echo -e "\r\033[2K${CROSS}${RD}${msg}${CL}" >&2
  log_msg "[ERROR] ${msg}"
}

header_info() {
  clear 2>/dev/null || true
  cat <<'HEADER_EOF'
   _____ __                     ____  _____    _____ __                            _
  / ___// /____  ____ _____ ___/ __ \/ ___/   / ___// /_________  ____ _____ ___  (_)___  ____ _
  \__ \/ __/ _ \/ __ `/ __ `__ \ / / \__ \    \__ \/ __/ ___/ _ \/ __ `/ __ `__ \/ / __ \/ __ `/
 ___/ / /_/  __/ /_/ / / / / / / /_/ /__/ /  ___/ / /_/ /  /  __/ /_/ / / / / / / / / / / /_/ /
/____/\__/\___/\__,_/_/ /_/ /_/\____/____/  /____/\__/_/   \___/\__,_/_/ /_/ /_/_/_/ /_/\__, /
                                        LXC for Proxmox VE                             /____/
HEADER_EOF
  echo -e "${DGN}  Steam Gaming Mode + Gamescope + Sunshine -> Moonlight on Apple TV${CL}"
  echo -e "${DGN}  Installer v${INSTALLER_VERSION} | SteamOS-compatible, not official Valve SteamOS${CL}\n"
}

# ==============================================================================
# Developer mode, error trapping and cleanup
# ==============================================================================
parse_dev_mode() {
  local mode
  IFS=',' read -ra modes <<<"${dev_mode:-}"
  for mode in "${modes[@]:-}"; do
    case "$mode" in
    trace) DEV_TRACE=1 ;;
    keep) DEV_KEEP=1 ;;
    logs) DEV_LOGS=1 ;;
    pause) DEV_PAUSE=1 ;;
    "") ;;
    *) msg_warn "Unknown dev_mode flag: '$mode' (ignored)" ;;
    esac
  done
  if [[ "$DEV_TRACE" -eq 1 ]]; then
    set -x
  fi
}

error_handler() {
  local exit_code=$?
  local line_number="${1:-unknown}"
  local command="${2:-unknown}"
  trap - ERR
  set +x
  echo "" >&2
  msg_error "Container installation failed"
  echo -e "${RD}  Phase:   ${CL}${CURRENT_PHASE}" >&2
  echo -e "${RD}  Line:    ${CL}${line_number}" >&2
  echo -e "${RD}  Exit:    ${CL}${exit_code}" >&2
  echo -e "${RD}  Command: ${CL}${command}" >&2
  echo -e "${RD}  Log:     ${CL}${LOG_FILE}" >&2
  if [[ -n "$CTID" ]]; then
    echo -e "${RD}  CT ID:   ${CL}${CTID}" >&2
  fi
  log_msg "[FATAL] phase='${CURRENT_PHASE}' line=${line_number} exit=${exit_code} cmd='${command}'"
  if [[ -s "$LOG_FILE" ]]; then
    echo -e "${YW}  Last log lines:${CL}" >&2
    tail -n 8 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' >&2 || true
  fi
  cleanup_failed
  exit "$exit_code"
}

cleanup_failed() {
  [[ "${CLEANUP_DONE:-0}" -eq 1 ]] && return 0
  CLEANUP_DONE=1
  if [[ "$CT_CREATED" -eq 1 && -n "$CTID" ]]; then
    if [[ "$DEV_KEEP" -eq 1 ]]; then
      msg_warn "dev_mode=keep set: keeping failed container ${CTID} for inspection"
    else
      msg_info "Cleaning up failed container ${CTID}"
      pct stop "$CTID" >/dev/null 2>&1 || true
      pct destroy "$CTID" >/dev/null 2>&1 || true
      msg_ok "Removed failed container ${CTID}"
    fi
  fi
  if [[ "$DEV_LOGS" -eq 1 ]]; then
    msg_warn "Detailed log preserved: ${LOG_FILE}"
  fi
}

catch_errors() {
  trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
  trap 'msg_warn "Installation interrupted by user"; cleanup_failed; exit 130' INT
  trap 'msg_warn "Installation terminated"; cleanup_failed; exit 143' TERM
  # Explicit "msg_error + exit 1" paths bypass the ERR trap; catch them here so
  # a failed run still cleans up its own container (never a pre-existing one).
  trap 'rc=$?; if [[ "$rc" -ne 0 ]]; then cleanup_failed; fi; exit "$rc"' EXIT
}

# Run a command quietly, appending all output to the log file.
silent() {
  log_msg "[CMD] $*"
  "$@" >>"$LOG_FILE" 2>&1
}

# ==============================================================================
# Host validation
# ==============================================================================
validate_host() {
  CURRENT_PHASE="Validating Proxmox host"
  if [[ "$(id -u)" -ne 0 ]]; then
    msg_error "Please run this script as root."
    exit 1
  fi
  if ! command -v pveversion >/dev/null 2>&1; then
    msg_error "This script must run on a Proxmox VE host (pveversion not found)."
    exit 1
  fi
  local pve_ver
  pve_ver="$(pveversion | grep -oE 'pve-manager/[0-9]+' | cut -d/ -f2 || true)"
  if [[ -z "$pve_ver" ]]; then
    pve_ver="$(pveversion | grep -oE '/[0-9]+\.' | head -n1 | tr -d '/.' || true)"
  fi
  if [[ "$pve_ver" != "8" && "$pve_ver" != "9" ]]; then
    msg_error "Unsupported Proxmox VE version (detected: ${pve_ver:-unknown}). Supported: 8.x and 9.x"
    exit 1
  fi
  if [[ "$(uname -m)" != "x86_64" ]]; then
    msg_error "This script requires an x86_64 (amd64) Proxmox host."
    exit 1
  fi
  local cmd
  for cmd in pct pveam pvesm pvesh whiptail curl awk sed grep; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      msg_error "Required command not found on host: $cmd"
      exit 1
    fi
  done
  if [[ ! -t 0 || ! -t 1 ]]; then
    msg_error "This installer is interactive and must run on a terminal."
    exit 1
  fi
  mkdir -p "$(dirname "$LOG_FILE")"
  : >>"$LOG_FILE"
  msg_ok "Proxmox VE ${pve_ver}.x host validated"
}

# ==============================================================================
# Host GPU detection
# ==============================================================================
# Populates GPU_CHOICES ("node|pci|driver|name" per line) and, when exactly one
# supported AMD node exists, auto-selects it.
detect_gpu() {
  CURRENT_PHASE="Detecting host GPU"
  local node sysdev pci driver vendor name
  GPU_CHOICES=""
  shopt -s nullglob
  local nodes=(/dev/dri/renderD*)
  shopt -u nullglob
  if [[ "${#nodes[@]}" -eq 0 ]]; then
    msg_error "No /dev/dri/renderD* render nodes found on the host."
    msg_error "Ensure the amdgpu driver is loaded and a supported AMD GPU is present."
    exit 1
  fi
  echo -e "\n${BOLD}Detected graphics devices:${CL}"
  local idx=0
  for node in "${nodes[@]}"; do
    sysdev="/sys/class/drm/$(basename "$node")/device"
    pci="$(basename "$(readlink -f "$sysdev")" 2>/dev/null || echo unknown)"
    driver="$(basename "$(readlink -f "$sysdev/driver")" 2>/dev/null || echo unknown)"
    vendor="$(cat "$sysdev/vendor" 2>/dev/null || echo unknown)"
    name=""
    if command -v lspci >/dev/null 2>&1 && [[ "$pci" != "unknown" ]]; then
      name="$(lspci -s "$pci" 2>/dev/null | head -n1 | sed 's/^[^ ]* //; s/^[^:]*: //' || true)"
      # The name is stored in a bash-sourced state file; drop shell metachars.
      name="${name//[\"\`\$\\]/}"
    fi
    [[ -z "$name" ]] && name="Unknown GPU (vendor ${vendor})"
    idx=$((idx + 1))
    echo -e "${TAB}${idx}. ${node}"
    echo -e "${TAB}   ${name}"
    echo -e "${TAB}   Driver: ${driver}"
    echo -e "${TAB}   PCI: ${pci}"
    if [[ "$vendor" == "0x1002" && "$driver" == "amdgpu" ]]; then
      GPU_CHOICES+="${node}|${pci}|${driver}|${name}"$'\n'
    else
      echo -e "${TAB}   ${YWB}(not supported in this release: AMD amdgpu only)${CL}"
    fi
  done
  echo ""
  GPU_CHOICES="$(printf '%s' "$GPU_CHOICES" | sed '/^$/d' || true)"
  if [[ -z "$GPU_CHOICES" ]]; then
    msg_error "No supported AMD (amdgpu) render node found."
    msg_error "This release supports AMD integrated or discrete GPUs only."
    exit 1
  fi
  local count
  count="$(printf '%s\n' "$GPU_CHOICES" | wc -l)"
  if [[ "$count" -eq 1 ]]; then
    IFS='|' read -r GPU_RENDER_NODE GPU_PCI_ADDRESS _ GPU_NAME <<<"$GPU_CHOICES"
    msg_ok "Auto-selected GPU: ${GPU_NAME} (${GPU_RENDER_NODE})"
  elif [[ "$var_multi_gpu" == "yes" ]]; then
    # Unattended multi-GPU install: no pick dialog; the selector maps every
    # AMD GPU and the recorded default is the dGPU/eGPU (matches `set-gpu auto`).
    MULTI_GPU="yes"
    classify_gpus
    select_default_gpu_for_multi
  else
    select_gpu_dialog
  fi
}

select_gpu_dialog() {
  local menu_args=() line node pci driver name
  while IFS='|' read -r node pci driver name; do
    menu_args+=("$node" "${name} [${pci}]")
  done <<<"$GPU_CHOICES"
  local choice
  choice="$(whiptail --backtitle "SteamOS Streaming LXC" --title "GPU SELECTION" \
    --menu "Multiple AMD render nodes detected.\nSelect the GPU to pass to the container:" 18 70 6 \
    "${menu_args[@]}" 3>&1 1>&2 2>&3)" || {
    msg_error "GPU selection cancelled."
    exit 1
  }
  GPU_RENDER_NODE="$choice"
  while IFS='|' read -r node pci driver name; do
    if [[ "$node" == "$GPU_RENDER_NODE" ]]; then
      GPU_PCI_ADDRESS="$pci"
      GPU_NAME="$name"
    fi
  done <<<"$GPU_CHOICES"
  msg_ok "Selected GPU: ${GPU_NAME} (${GPU_RENDER_NODE})"
}

# ==============================================================================
# Multi-GPU selector (advanced): stable names + whole /dev/dri passthrough
# ==============================================================================
# Classify the host's AMD GPUs into iGPU/eGPU roles for the stable udev names.
# Heuristic: the integrated GPU reports the smallest dedicated VRAM (APUs
# carve a small UMA block, typically 512M, vs a discrete card's full VRAM).
classify_gpus() {
  MULTI_GPU_IGPU_NODE="" MULTI_GPU_IGPU_ID=""
  MULTI_GPU_EGPU_NODE="" MULTI_GPU_EGPU_ID=""
  local node sysdev vram vid did id min_vram="" max_vram=""
  shopt -s nullglob
  for node in /dev/dri/renderD*; do
    sysdev="/sys/class/drm/$(basename "$node")/device"
    [[ "$(cat "$sysdev/vendor" 2>/dev/null)" == "0x1002" ]] || continue
    vid="$(cat "$sysdev/vendor" 2>/dev/null)" || continue
    did="$(cat "$sysdev/device" 2>/dev/null)" || continue
    vram="$(cat "$sysdev/mem_info_vram_total" 2>/dev/null || echo 0)"
    id="${vid#0x}:${did#0x}"
    if [[ -z "$min_vram" || "$vram" -lt "$min_vram" ]]; then
      min_vram="$vram" MULTI_GPU_IGPU_NODE="$node" MULTI_GPU_IGPU_ID="$id"
    fi
    if [[ -z "$max_vram" || "$vram" -gt "$max_vram" ]]; then
      max_vram="$vram" MULTI_GPU_EGPU_NODE="$node" MULTI_GPU_EGPU_ID="$id"
    fi
  done
  shopt -u nullglob
  # A single AMD GPU fills both roles; keep only the iGPU one.
  if [[ "$MULTI_GPU_IGPU_NODE" == "$MULTI_GPU_EGPU_NODE" ]]; then
    MULTI_GPU_EGPU_NODE="" MULTI_GPU_EGPU_ID=""
  fi
  if [[ -n "$MULTI_GPU_EGPU_ID" && "$MULTI_GPU_IGPU_ID" == "$MULTI_GPU_EGPU_ID" ]]; then
    msg_warn "Two identical AMD GPUs detected; the stable names cannot tell them apart (both match ${MULTI_GPU_EGPU_ID})."
  fi
  log_msg "GPU classification: igpu=${MULTI_GPU_IGPU_NODE:-none} (${MULTI_GPU_IGPU_ID:-}) egpu=${MULTI_GPU_EGPU_NODE:-none} (${MULTI_GPU_EGPU_ID:-})"
}

# Record the dGPU/eGPU as the default GPU_RENDER_NODE (what `set-gpu auto`
# prefers); the iGPU is the fallback when no discrete GPU is present.
select_default_gpu_for_multi() {
  local node="${MULTI_GPU_EGPU_NODE:-$MULTI_GPU_IGPU_NODE}"
  local n pci name
  GPU_RENDER_NODE="$node"
  # GPU_CHOICES is only populated by detect_gpu (empty on repair); it merely
  # supplies the human-readable name/PCI address for the summary.
  while IFS='|' read -r n pci _ name; do
    if [[ "$n" == "$node" ]]; then
      GPU_PCI_ADDRESS="$pci"
      GPU_NAME="$name"
    fi
  done <<<"$GPU_CHOICES"
  msg_ok "GPU selector default: ${GPU_NAME:-unknown} (${GPU_RENDER_NODE})"
}

# Host-side plumbing for the selector: udev rules pinning role names to PCI
# IDs (node numbers are not stable across attach/detach/reset) and, for the
# discrete GPU, a rule forbidding runtime PM - an externally attached card
# (OcuLink/USB4 dock) that enters BACO/D3cold can fail to retrain its link
# (runtime_status=error, dead until a secondary bus reset).
write_multi_gpu_host_rules() {
  local rules=/etc/udev/rules.d/60-dri-stable.rules
  local pmrules=/etc/udev/rules.d/61-egpu-no-runtime-pm.rules
  local ivid="${MULTI_GPU_IGPU_ID%%:*}" idid="${MULTI_GPU_IGPU_ID##*:}"
  local evid="${MULTI_GPU_EGPU_ID%%:*}" edid="${MULTI_GPU_EGPU_ID##*:}"
  {
    echo '# Generated by SteamOS Streaming LXC - stable /dev/dri names by PCI device ID.'
    echo '# MODE 0666: the gaming CT binds the whole /dev/dri and its deck user opens'
    echo '# the nodes directly.'
    if [[ -n "$MULTI_GPU_IGPU_ID" ]]; then
      printf 'SUBSYSTEM=="drm", KERNEL=="renderD*", ATTRS{vendor}=="0x%s", ATTRS{device}=="0x%s", SYMLINK+="dri/render-igpu", MODE="0666"\n' "$ivid" "$idid"
      printf 'SUBSYSTEM=="drm", KERNEL=="card*",    ATTRS{vendor}=="0x%s", ATTRS{device}=="0x%s", SYMLINK+="dri/card-igpu", MODE="0666"\n' "$ivid" "$idid"
    fi
    if [[ -n "$MULTI_GPU_EGPU_ID" ]]; then
      printf 'SUBSYSTEM=="drm", KERNEL=="renderD*", ATTRS{vendor}=="0x%s", ATTRS{device}=="0x%s", SYMLINK+="dri/render-egpu", MODE="0666"\n' "$evid" "$edid"
      printf 'SUBSYSTEM=="drm", KERNEL=="card*",    ATTRS{vendor}=="0x%s", ATTRS{device}=="0x%s", SYMLINK+="dri/card-egpu", MODE="0666"\n' "$evid" "$edid"
    fi
  } >"$rules"
  if [[ -n "$MULTI_GPU_EGPU_ID" ]]; then
    {
      echo '# Generated by SteamOS Streaming LXC - keep the discrete/external GPU out of'
      echo '# runtime suspend (BACO/D3cold wedges externally attached cards).'
      printf 'ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x%s", ATTR{device}=="0x%s", ATTR{power/control}="on"\n' "$evid" "$edid"
    } >"$pmrules"
    # Apply to the already-present card too (the rule only fires on add).
    local pdev
    for pdev in /sys/bus/pci/devices/*; do
      if [[ "$(cat "$pdev/vendor" 2>/dev/null)" == "0x$evid" && "$(cat "$pdev/device" 2>/dev/null)" == "0x$edid" && -w "$pdev/power/control" ]]; then
        echo on >"$pdev/power/control" 2>/dev/null || true
      fi
    done
  fi
  udevadm control --reload 2>/dev/null || true
  udevadm trigger -s drm 2>/dev/null || true
  msg_ok "Stable GPU names installed (/dev/dri/render-igpu, render-egpu)"
}

# ==============================================================================
# Heterogeneous CPU detection (performance vs efficiency cores)
# ==============================================================================
# On hybrid CPUs (e.g. AMD Strix Point: Zen 5 + Zen 5c) the performance cores
# report a distinctly higher cpuinfo_max_freq. Populates PCORE_LIST (cpuset
# string) and PCORE_COUNT; both stay empty on homogeneous CPUs.
detect_pcores() {
  local c f n max=0
  local -A freqs=()
  PCORE_LIST=""
  PCORE_COUNT=0
  shopt -s nullglob
  for c in /sys/devices/system/cpu/cpu[0-9]*; do
    f="$(cat "$c/cpufreq/cpuinfo_max_freq" 2>/dev/null || echo 0)"
    freqs["${c##*cpu}"]="$f"
    [[ "$f" -gt "$max" ]] && max="$f"
  done
  shopt -u nullglob
  [[ "$max" -eq 0 ]] && return 0
  local distinct
  distinct="$(printf '%s\n' "${freqs[@]}" | sort -u | wc -l)"
  [[ "$distinct" -lt 2 ]] && return 0
  for n in $(printf '%s\n' "${!freqs[@]}" | sort -n); do
    if [[ "${freqs[$n]}" -eq "$max" ]]; then
      PCORE_LIST+="${PCORE_LIST:+,}${n}"
      PCORE_COUNT=$((PCORE_COUNT + 1))
    fi
  done
}

# ==============================================================================
# Host kernel modules for virtual input
# ==============================================================================
ensure_host_modules() {
  CURRENT_PHASE="Preparing host input modules"
  msg_info "Loading uinput and uhid kernel modules"
  modprobe uinput 2>>"$LOG_FILE" || true
  modprobe uhid 2>>"$LOG_FILE" || true
  if [[ ! -e /dev/uinput ]]; then
    msg_error "/dev/uinput is not available on the host after modprobe uinput."
    exit 1
  fi
  if [[ ! -e /dev/uhid ]]; then
    msg_error "/dev/uhid is not available on the host after modprobe uhid."
    exit 1
  fi
  cat >/etc/modules-load.d/steamos-streaming.conf <<'MODULES_EOF'
uinput
uhid
MODULES_EOF
  msg_ok "Host input modules ready (uinput, uhid persisted via modules-load.d)"
}

# ==============================================================================
# Storage selection
# ==============================================================================
# select_storage <content-type> <label> -> echoes chosen storage id
select_storage() {
  local content="$1" label="$2"
  local -a stores=()
  local line storage
  while read -r line; do
    storage="$(echo "$line" | awk '{print $1}')"
    [[ "$storage" == "Name" || -z "$storage" ]] && continue
    stores+=("$storage")
  done < <(pvesm status -content "$content" 2>/dev/null | awk 'NR>1 && $3 == "active" {print $1}')
  if [[ "${#stores[@]}" -eq 0 ]]; then
    msg_error "No active storage with content type '${content}' found."
    exit 1
  fi
  if [[ "${#stores[@]}" -eq 1 ]]; then
    echo "${stores[0]}"
    return 0
  fi
  local menu_args=()
  for storage in "${stores[@]}"; do
    menu_args+=("$storage" "storage")
  done
  whiptail --backtitle "SteamOS Streaming LXC" --title "STORAGE" \
    --menu "Select storage for ${label}:" 16 60 6 \
    "${menu_args[@]}" 3>&1 1>&2 2>&3 || {
    msg_error "Storage selection cancelled." >&2
    exit 1
  }
}

# ==============================================================================
# Arch Linux template selection and download
# ==============================================================================
fetch_template() {
  CURRENT_PHASE="Selecting Arch Linux template"
  msg_info "Updating Proxmox template catalog (pveam update)"
  if ! silent pveam update; then
    msg_warn "pveam update failed; continuing with cached catalog"
  fi
  TEMPLATE="$(pveam available -section system 2>/dev/null |
    awk '{print $2}' |
    grep -E '^archlinux-.*_amd64\.tar\.(zst|xz|gz)$' |
    sort -V | tail -n1 || true)"
  if [[ -z "$TEMPLATE" ]]; then
    msg_error "No Arch Linux amd64 template found in the pveam catalog."
    exit 1
  fi
  if [[ "$DEV_TRACE" -eq 1 || "$DEV_LOGS" -eq 1 ]]; then
    msg_warn "Selected template: ${TEMPLATE}"
  fi
  log_msg "Selected Arch template: ${TEMPLATE}"
  TEMPLATE_STORAGE="$(select_storage vztmpl "the container template")"
  CURRENT_PHASE="Downloading Arch Linux template"
  if ! pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -q "$TEMPLATE"; then
    msg_info "Downloading ${TEMPLATE} to ${TEMPLATE_STORAGE}"
    silent pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
  fi
  TEMPLATE_PATH="$(pvesm path "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" 2>/dev/null || true)"
  if [[ -z "$TEMPLATE_PATH" || ! -f "$TEMPLATE_PATH" ]]; then
    msg_error "Template file not found after download: ${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}"
    exit 1
  fi
  local tpl_size
  tpl_size="$(stat -c%s "$TEMPLATE_PATH" 2>/dev/null || echo 0)"
  if [[ "$tpl_size" -lt 31457280 ]]; then
    msg_error "Template looks invalid or truncated (${tpl_size} bytes): ${TEMPLATE_PATH}"
    exit 1
  fi
  msg_ok "Arch Linux template ready: ${TEMPLATE}"
}

# ==============================================================================
# Installation mode and settings
# ==============================================================================
show_privilege_warning() {
  whiptail --backtitle "SteamOS Streaming LXC" --title "PRIVILEGED CONTAINER NOTICE" \
    --msgbox "This installation uses a privileged LXC and exposes selected host GPU and input devices to the container.\n\nTreat the container as trusted and do not expose its management interfaces directly to the internet." 12 70
}

apply_default_settings() {
  CTID="$(pvesh get /cluster/nextid 2>/dev/null || echo 100)"
  HN="$var_hostname"
  CORE_COUNT="$var_cpu"
  RAM_SIZE="$var_ram"
  SWAP_SIZE="$var_swap"
  DISK_SIZE="$var_disk"
  BRIDGE="$var_bridge"
  NET="$var_net"
  GATE="$var_gateway"
  VLAN="$var_vlan"
  MTU="$var_mtu"
  DNS="$var_dns"
  STREAM_WIDTH="$var_width"
  STREAM_HEIGHT="$var_height"
  STREAM_FPS="$var_fps"
  GAMES_MOUNT="$var_games_mount"
  KEYBOARD_LAYOUT="$var_keyboard"
  LOCAL_INPUT="$var_local_input"
  ENABLE_SSH="$var_ssh"
  RELEASE_CHANNEL="$var_release_channel"
  INSTALL_DESKTOP="$var_desktop_mode"
  INSTALL_DECKY="$var_decky"
  INSTALL_HEROIC="$var_heroic"
  SUNSHINE_PACKETSIZE="$var_packetsize"
  DISPLAY_SERVER="$var_display_server"
  # detect_gpu may have enabled the selector already (var_multi_gpu=yes).
  [[ "$MULTI_GPU" == "yes" ]] || MULTI_GPU="$var_multi_gpu"
  PASSWORD_MODE="none"
}

echo_default_settings() {
  echo -e "${DGN}Using CT ID: ${BGN}${CTID}${CL}"
  echo -e "${DGN}Using Hostname: ${BGN}${HN}${CL}"
  echo -e "${DGN}Using CPU Cores: ${BGN}${CORE_COUNT}${CL}"
  if [[ -n "$CPU_PINNING" ]]; then
    echo -e "${DGN}Using CPU Pinning: ${BGN}performance cores ${CPU_PINNING}${CL}"
  fi
  echo -e "${DGN}Using RAM: ${BGN}${RAM_SIZE} MiB${CL}"
  echo -e "${DGN}Using Swap: ${BGN}${SWAP_SIZE} MiB${CL}"
  echo -e "${DGN}Using Root Disk: ${BGN}${DISK_SIZE} GiB${CL}"
  echo -e "${DGN}Using Bridge: ${BGN}${BRIDGE}${CL}"
  echo -e "${DGN}Using Network: ${BGN}${NET}${CL}"
  echo -e "${DGN}Using GPU: ${BGN}${GPU_NAME} (${GPU_RENDER_NODE})${CL}"
  if [[ "$MULTI_GPU" == "yes" ]]; then
    echo -e "${DGN}Using GPU Selector: ${BGN}yes (all AMD GPUs mapped; set-gpu switches)${CL}"
  fi
  echo -e "${DGN}Using Streaming Mode: ${BGN}${STREAM_WIDTH}x${STREAM_HEIGHT} @ ${STREAM_FPS} Hz${CL}"
  echo -e "${DGN}Using Display Server: ${BGN}${DISPLAY_SERVER}${CL}"
  echo -e "${DGN}Desktop Mode (KDE Plasma): ${BGN}${INSTALL_DESKTOP}${CL}"
  echo -e "${DGN}Decky Loader + NonSteamLaunchers: ${BGN}${INSTALL_DECKY}${CL}"
  echo -e "${DGN}Heroic Games Launcher: ${BGN}${INSTALL_HEROIC}${CL}"
  if [[ -n "$SUNSHINE_PACKETSIZE" ]]; then
    echo -e "${DGN}Sunshine packet size: ${BGN}${SUNSHINE_PACKETSIZE}${CL}"
  fi
  echo -e "${DGN}Container Type: ${BGN}Privileged${CL}"
  echo -e "${DGN}Start at Boot: ${BGN}Yes${CL}"
  echo -e "${DGN}Tags: ${BGN}${var_tags}${CL}"
}

select_install_mode() {
  CURRENT_PHASE="Selecting installation mode"
  local mode
  mode="$(whiptail --backtitle "SteamOS Streaming LXC" --title "SETTINGS" \
    --menu "Choose installation mode:" 12 60 2 \
    "default" "Use recommended defaults" \
    "advanced" "Configure all settings" 3>&1 1>&2 2>&3)" || {
    msg_error "Installation cancelled."
    exit 1
  }
  apply_default_settings
  if [[ "$mode" == "advanced" ]]; then
    collect_advanced_settings
  fi
  echo_default_settings
  if ! whiptail --backtitle "SteamOS Streaming LXC" --title "CONFIRM" \
    --yesno "Create SteamOS Streaming LXC ${CTID} (${HN}) with these settings?" 10 60; then
    msg_error "Installation cancelled."
    exit 1
  fi
}

ask_box() { # ask_box <title> <prompt> <default>
  whiptail --backtitle "SteamOS Streaming LXC" --title "$1" \
    --inputbox "$2" 10 62 "$3" 3>&1 1>&2 2>&3
}

collect_advanced_settings() {
  CURRENT_PHASE="Collecting advanced settings"
  local val
  val="$(ask_box "CT ID" "Container ID:" "$CTID")" || exit 1
  CTID="$val"
  if pct status "$CTID" >/dev/null 2>&1; then
    msg_error "CT ID ${CTID} is already in use. Choose another ID or run 'repair ${CTID}'."
    exit 1
  fi
  val="$(ask_box "HOSTNAME" "Container hostname:" "$HN")" || exit 1
  HN="${val,,}"
  val="$(ask_box "DISK" "Root disk size in GiB:" "$DISK_SIZE")" || exit 1
  DISK_SIZE="$val"
  val="$(ask_box "CPU" "Number of CPU cores:" "$CORE_COUNT")" || exit 1
  CORE_COUNT="$val"
  detect_pcores
  if [[ "$PCORE_COUNT" -gt 0 ]]; then
    if whiptail --backtitle "SteamOS Streaming LXC" --title "CPU PINNING" \
      --yesno "Hybrid CPU detected: ${PCORE_COUNT} performance threads (cpus ${PCORE_LIST}).\n\nPin the container to the performance cores? (Recommended for gaming; sets cores=${PCORE_COUNT} and a fixed cpuset, so the efficiency cores are never used.)" 13 70; then
      CPU_PINNING="$PCORE_LIST"
      CORE_COUNT="$PCORE_COUNT"
    fi
  fi
  val="$(ask_box "RAM" "RAM in MiB:" "$RAM_SIZE")" || exit 1
  RAM_SIZE="$val"
  val="$(ask_box "SWAP" "Swap in MiB:" "$SWAP_SIZE")" || exit 1
  SWAP_SIZE="$val"
  val="$(ask_box "BRIDGE" "Network bridge:" "$BRIDGE")" || exit 1
  BRIDGE="$val"
  val="$(ask_box "VLAN" "VLAN tag (empty for none):" "$VLAN")" || exit 1
  VLAN="$val"
  val="$(ask_box "NETWORK" "IP address (dhcp or CIDR, e.g. 192.168.8.120/24):" "$NET")" || exit 1
  NET="${val,,}"
  if [[ "$NET" != "dhcp" ]]; then
    val="$(ask_box "GATEWAY" "Default gateway:" "$GATE")" || exit 1
    GATE="$val"
  fi
  val="$(ask_box "DNS" "DNS server (empty for host settings):" "$DNS")" || exit 1
  DNS="$val"
  val="$(ask_box "MTU" "Interface MTU (empty for bridge default):" "$MTU")" || exit 1
  MTU="$val"
  val="$(ask_box "SUNSHINE PACKET SIZE" "Sunshine UDP video packet size in bytes (empty for default; lower it below a VPN/tunnel path MTU, e.g. 1376; needs Sunshine >= 2026.7xx):" "$SUNSHINE_PACKETSIZE")" || exit 1
  SUNSHINE_PACKETSIZE="$val"
  if [[ "$(printf '%s\n' "$GPU_CHOICES" | wc -l)" -gt 1 ]]; then
    if whiptail --backtitle "SteamOS Streaming LXC" --title "GPU SELECTOR" \
      --yesno "Multiple AMD GPUs detected.\n\nInstall the GPU selector? All AMD GPUs are mapped into the container (stable names by PCI ID) and 'set-gpu egpu|igpu|auto' switches the streaming stack between them at runtime; auto prefers the discrete/external GPU.\n\nChoosing No passes a single fixed GPU instead." 15 74; then
      MULTI_GPU="yes"
      classify_gpus
      select_default_gpu_for_multi
    else
      MULTI_GPU="no"
      select_gpu_dialog
    fi
  fi
  local res
  res="$(whiptail --backtitle "SteamOS Streaming LXC" --title "STREAMING RESOLUTION" \
    --menu "Select the virtual display resolution:" 12 60 3 \
    "1920x1080" "Full HD (recommended, validated)" \
    "2560x1440" "QHD (advanced)" \
    "3840x2160" "4K (advanced, not guaranteed)" 3>&1 1>&2 2>&3)" || exit 1
  STREAM_WIDTH="${res%x*}"
  STREAM_HEIGHT="${res#*x}"
  STREAM_FPS="60"
  DISPLAY_SERVER="$(whiptail --backtitle "SteamOS Streaming LXC" --title "DISPLAY SERVER" \
    --menu "Virtual display server:" 13 74 2 \
    "wayland" "sway headless + zero-copy capture (recommended)" \
    "xorg" "Xorg dummy (legacy; gamescope crashes on newer mesa)" 3>&1 1>&2 2>&3)" || exit 1
  val="$(ask_box "GAME LIBRARY" "Optional host path to mount as /games (empty for container storage):" "$GAMES_MOUNT")" || exit 1
  GAMES_MOUNT="$val"
  val="$(ask_box "KEYBOARD" "Keyboard layout for streamed input (XKB code, e.g. us, hu, de):" "$KEYBOARD_LAYOUT")" || exit 1
  KEYBOARD_LAYOUT="${val:-us}"
  if whiptail --backtitle "SteamOS Streaming LXC" --title "DESKTOP MODE" \
    --yesno "Install Desktop Mode (KDE Plasma, ~1.5 GiB)?\n\nAdds a Steam Deck style desktop switchable from the Moonlight app grid ('2. Desktop' / 'Return to Gaming Mode' icon)." 12 70; then
    INSTALL_DESKTOP="yes"
  else
    INSTALL_DESKTOP="no"
  fi
  if whiptail --backtitle "SteamOS Streaming LXC" --title "DECKY LOADER" \
    --yesno "Install Decky Loader with the NonSteamLaunchers plugin?\n\nDecky adds a plugin dock to Gaming Mode; NonSteamLaunchers installs Epic, GOG, Battle.net etc. under Proton and adds them to Steam.\n\nThird-party software, fetched at install time (Decky: latest stable, NSL: repo main - upstream ships no pinnable artifacts)." 15 74; then
    INSTALL_DECKY="yes"
  else
    INSTALL_DECKY="no"
  fi
  if whiptail --backtitle "SteamOS Streaming LXC" --title "HEROIC LAUNCHER" \
    --yesno "Install Heroic Games Launcher (~400 MiB)?\n\nNative Linux Epic/GOG client (Legendary): installs games as plain files with no launcher ACL checks - the reliable choice for exFAT/NTFS game disks. Pinned, checksum-verified release. Per-game 'Add to Steam' puts titles in Gaming Mode." 14 74; then
    INSTALL_HEROIC="yes"
  else
    INSTALL_HEROIC="no"
  fi
  if [[ -n "$GAMES_MOUNT" ]]; then
    whiptail --backtitle "SteamOS Streaming LXC" --title "GAME LIBRARY WARNING" \
      --msgbox "Bind-mounted host storage (${GAMES_MOUNT} -> /games) is normally NOT included in the container's root-disk backup or snapshots.\n\nBack it up separately." 11 70
  fi
  if whiptail --backtitle "SteamOS Streaming LXC" --title "LOCAL CONTROLLERS" \
    --yesno "Expose host /dev/input devices to the container for locally attached controllers?\n\n(Not required for Apple TV streaming; controllers pair with the Apple TV.)" 11 70; then
    LOCAL_INPUT="yes"
  else
    LOCAL_INPUT="no"
  fi
  if whiptail --backtitle "SteamOS Streaming LXC" --title "SSH" --defaultno \
    --yesno "Enable the SSH server inside the container?\n\n(Disabled by default; use 'pct enter ${CTID}' instead.)" 10 70; then
    ENABLE_SSH="yes"
  else
    ENABLE_SSH="no"
  fi
  PASSWORD_MODE="$(whiptail --backtitle "SteamOS Streaming LXC" --title "DECK USER PASSWORD" \
    --menu "Password for the 'deck' user:" 12 70 3 \
    "none" "No password login; use 'pct enter' (recommended)" \
    "prompt" "Set a password now" \
    "random" "Generate a one-time random password" 3>&1 1>&2 2>&3)" || exit 1
  if [[ "$PASSWORD_MODE" == "prompt" ]]; then
    DECK_PASSWORD="$(whiptail --backtitle "SteamOS Streaming LXC" --title "DECK PASSWORD" \
      --passwordbox "Enter password for user 'deck':" 10 60 3>&1 1>&2 2>&3)" || exit 1
  fi
}

check_duplicate_hostname() {
  local conf
  for conf in /etc/pve/lxc/*.conf; do
    [[ -e "$conf" ]] || continue
    if grep -q "^hostname: ${HN}$" "$conf" 2>/dev/null; then
      msg_warn "Hostname '${HN}' is already used by $(basename "$conf" .conf)."
      if ! whiptail --backtitle "SteamOS Streaming LXC" --title "DUPLICATE HOSTNAME" --defaultno \
        --yesno "Hostname '${HN}' already exists on this node.\nContinue anyway?" 10 60; then
        msg_error "Installation cancelled."
        exit 1
      fi
    fi
  done
}

# ==============================================================================
# Container creation
# ==============================================================================
create_container() {
  CURRENT_PHASE="Creating container"
  if pct status "$CTID" >/dev/null 2>&1; then
    msg_error "CT ID ${CTID} already exists. Refusing to overwrite an existing container."
    msg_error "Use 'sunshine-on-steamos.sh repair ${CTID}' to repair an existing installation."
    exit 1
  fi
  check_duplicate_hostname
  CT_STORAGE="$(select_storage rootdir "the container root disk")"
  local net0="name=eth0,bridge=${BRIDGE}"
  if [[ "$NET" == "dhcp" ]]; then
    net0+=",ip=dhcp"
  else
    net0+=",ip=${NET}"
    [[ -n "$GATE" ]] && net0+=",gw=${GATE}"
  fi
  [[ -n "$VLAN" ]] && net0+=",tag=${VLAN}"
  [[ -n "$MTU" ]] && net0+=",mtu=${MTU}"
  msg_info "Creating privileged Arch Linux LXC ${CTID} (${HN})"
  local -a create_args=(
    "$CTID" "$TEMPLATE_PATH"
    --hostname "$HN"
    --cores "$CORE_COUNT"
    --memory "$RAM_SIZE"
    --swap "$SWAP_SIZE"
    --rootfs "${CT_STORAGE}:${DISK_SIZE}"
    --net0 "$net0"
    --unprivileged 0
    # fuse: the in-container game-library shim (steamos-games-mount) mounts
    # /games through fuse_xattrs on exFAT/NTFS disks.
    --features "keyctl=1,nesting=1,fuse=1"
    --onboot 1
    --ostype archlinux
    --arch amd64
    --tags "$var_tags"
    # Containers share the host kernel clock (UTC) but carry their own
    # timezone; the Arch template defaults to UTC, which makes Steam's
    # clock wrong. Inherit the Proxmox host's timezone.
    --timezone host
  )
  [[ -n "$DNS" ]] && create_args+=(--nameserver "$DNS")
  silent pct create "${create_args[@]}"
  CT_CREATED=1
  msg_ok "Created LXC ${CTID} on ${CT_STORAGE}"
}

# ==============================================================================
# Device access configuration
# ==============================================================================
# Adds device mappings and raw LXC entries idempotently (no duplicate lines
# when repair or update operations run again).
add_conf_line() { # add_conf_line <ctid> <line>
  local conf="/etc/pve/lxc/${1}.conf"
  if ! grep -qxF "$2" "$conf" 2>/dev/null; then
    echo "$2" >>"$conf"
  fi
}

configure_devices() {
  CURRENT_PHASE="Configuring GPU and input device access"
  local conf="/etc/pve/lxc/${CTID}.conf"
  if [[ "$MULTI_GPU" == "yes" ]]; then
    msg_info "Mapping all GPUs (/dev/dri), /dev/uinput and /dev/uhid into CT ${CTID}"
    write_multi_gpu_host_rules
    # Whole-directory bind: stable udev symlinks and nodes re-created after a
    # GPU reset/replug appear inside the container without a restart. A
    # leftover dev0 GPU entry from a single-GPU install would shadow it.
    if grep -q '^dev0:' "$conf" 2>/dev/null; then
      pct set "$CTID" --delete dev0 >>"$LOG_FILE" 2>&1
    fi
    add_conf_line "$CTID" "lxc.cgroup2.devices.allow: c 226:* rwm"
    add_conf_line "$CTID" "lxc.mount.entry: /dev/dri dev/dri none bind,optional,create=dir"
  else
    msg_info "Mapping ${GPU_RENDER_NODE}, /dev/uinput and /dev/uhid into CT ${CTID}"
    # Drop selector leftovers when repairing back to a single fixed GPU.
    sed -i '\|^lxc.mount.entry: /dev/dri dev/dri |d' "$conf" 2>/dev/null || true
    pct set "$CTID" -dev0 "${GPU_RENDER_NODE},mode=0666" >>"$LOG_FILE" 2>&1
  fi
  {
    pct set "$CTID" -dev1 "/dev/uinput,mode=0660"
    pct set "$CTID" -dev2 "/dev/uhid,mode=0660"
  } >>"$LOG_FILE" 2>&1
  # Pin to performance cores on hybrid CPUs: the raw cpuset line comes after
  # the PVE-generated one in the LXC config, so it takes precedence.
  if [[ -n "$CPU_PINNING" ]]; then
    add_conf_line "$CTID" "lxc.cgroup2.cpuset.cpus: ${CPU_PINNING}"
  fi
  # PVE's default capability drop list includes sys_nice, but gamescope,
  # sway and Sunshine use CAP_SYS_NICE for high-priority GPU queues (Steam
  # Deck parity) so a game at 100% GPU cannot starve compositing/capture.
  # An empty lxc.cap.drop clears the default list; the next line re-drops
  # the remaining defaults.
  add_conf_line "$CTID" "lxc.cap.drop:"
  add_conf_line "$CTID" "lxc.cap.drop: sys_time sys_module sys_rawio"
  # tty devices for the Xorg dummy server virtual terminal
  add_conf_line "$CTID" "lxc.cgroup2.devices.allow: c 4:* rwm"
  # Host /dev/input is always bound: Sunshine's virtual keyboard/mouse/gamepads
  # are created through /dev/uinput and materialize as host input devices.
  add_conf_line "$CTID" "lxc.cgroup2.devices.allow: c 13:* rwm"
  add_conf_line "$CTID" "lxc.mount.entry: /dev/input dev/input none bind,optional,create=dir"
  # The container runs its own udevd (kernel uevents do reach a privileged
  # container). A host /run/udev bind is empty on Proxmox and would shadow the
  # container's own udev database, leaving Xorg without any input devices.
  sed -i '\|^lxc.mount.entry: /run/udev|d' "/etc/pve/lxc/${CTID}.conf"
  [[ "$LOCAL_INPUT" == "yes" ]] && log_msg "Local controller passthrough requested (host /dev/input bound)"
  # Repair of pre-1.5 containers: ensure the fuse feature is present.
  pct set "$CTID" --features "keyctl=1,nesting=1,fuse=1" >>"$LOG_FILE" 2>&1 || true
  # The games disk is delivered to a hidden path; the container's
  # steamos-games-mount.service serves /games from it - a plain bind on
  # POSIX filesystems, fuse_xattrs (xattr sidecars + faked chmod) on
  # exFAT/NTFS, where Wine cannot persist ACLs (user.wine.sd xattr) and
  # Epic-style directory checks fail (DP-07).
  local raw_mp=/var/lib/steamos-streaming/.games-raw
  if [[ -n "$GAMES_MOUNT" ]]; then
    mkdir -p "$GAMES_MOUNT"
    if ! grep -q "^mp0:" "$conf" 2>/dev/null; then
      pct set "$CTID" -mp0 "${GAMES_MOUNT},mp=${raw_mp}" >>"$LOG_FILE" 2>&1
    fi
    msg_warn "Game library ${GAMES_MOUNT} -> /games is NOT part of the container root-disk backup."
  fi
  # Migrate pre-1.5 installs whose mp0 (installer-created host-dir bind)
  # pointed directly at /games.
  local old_vol
  old_vol="$(sed -n "s|^mp0: \([^,]*\),mp=/games$|\1|p" "$conf" 2>/dev/null)"
  if [[ -n "$old_vol" ]]; then
    pct set "$CTID" -mp0 "${old_vol},mp=${raw_mp}" >>"$LOG_FILE" 2>&1
    log_msg "Migrated mp0 ${old_vol} to the hidden raw path (${raw_mp})"
  fi
  msg_ok "Device access configured"
}

# After the container installer has run, tighten /dev/uinput and /dev/uhid to
# group-writable using the container's actual 'input' group GID. Device
# mappings are not hot-pluggable, so the container is restarted here; that
# restart also verifies the stack comes up on its own after a (re)boot.
tighten_input_devices() {
  CURRENT_PHASE="Tightening input device permissions"
  local input_gid
  input_gid="$(pct exec "$CTID" -- getent group input 2>/dev/null | cut -d: -f3 || true)"
  msg_info "Restarting container ${CTID} to apply final device permissions"
  silent pct stop "$CTID"
  if [[ -n "$input_gid" ]]; then
    pct set "$CTID" -dev1 "/dev/uinput,gid=${input_gid},mode=0660" >>"$LOG_FILE" 2>&1
    pct set "$CTID" -dev2 "/dev/uhid,gid=${input_gid},mode=0660" >>"$LOG_FILE" 2>&1
    log_msg "Input devices restricted to container 'input' group (gid ${input_gid})"
  else
    msg_warn "Could not resolve container 'input' group; keeping default device modes"
  fi
  silent pct start "$CTID"
  msg_ok "Restarted container ${CTID} with final device permissions"
}

# ==============================================================================
# Container startup and network readiness
# ==============================================================================
start_container() {
  CURRENT_PHASE="Starting container"
  msg_info "Starting LXC ${CTID}"
  silent pct start "$CTID"
  msg_ok "Started LXC ${CTID}"
}

wait_for_network() {
  CURRENT_PHASE="Waiting for container network"
  msg_info "Waiting for container network (DHCP/route)"
  local ip=""
  for _ in $(seq 1 60); do
    ip="$(pct exec "$CTID" -- sh -c "ip -4 -o addr show dev eth0 2>/dev/null | awk '{print \$4}' | cut -d/ -f1" 2>/dev/null | head -n1 || true)"
    if [[ -n "$ip" ]]; then
      if pct exec "$CTID" -- sh -c "ip route show default 2>/dev/null | grep -q default" 2>/dev/null; then
        break
      fi
    fi
    sleep 2
  done
  if [[ -z "$ip" ]]; then
    msg_error "Container did not obtain an IPv4 address on eth0 within 120 seconds."
    exit 1
  fi
  CT_IP="$ip"
  msg_ok "Container network ready (${CT_IP})"
}

# ==============================================================================
# Installation state file
# ==============================================================================
push_state_file() {
  CURRENT_PHASE="Recording installation state"
  local tmp_state="/tmp/steamos-streaming-release.$$"
  # All values are double-quoted: the file is sourced by bash inside the
  # container, and free-text fields (e.g. GPU names with parentheses) would
  # otherwise be a shell syntax error.
  cat >"$tmp_state" <<STATE_EOF
INSTALLER_VERSION="${INSTALLER_VERSION}"
INSTALL_DATE="$(date +%Y-%m-%d)"
ARCH_TEMPLATE="${TEMPLATE}"
SUNSHINE_VERSION="${SUNSHINE_VERSION}"
SUNSHINE_URL="${SUNSHINE_URL}"
SUNSHINE_SHA256="${SUNSHINE_SHA256}"
RELEASE_CHANNEL="${RELEASE_CHANNEL}"
GAMESCOPE_VERSION="pending"
MESA_VERSION="pending"
GPU_RENDER_NODE="${GPU_RENDER_NODE}"
GPU_PCI_ADDRESS="${GPU_PCI_ADDRESS}"
GPU_NAME="${GPU_NAME}"
MULTI_GPU="${MULTI_GPU}"
STREAM_WIDTH="${STREAM_WIDTH}"
STREAM_HEIGHT="${STREAM_HEIGHT}"
STREAM_FPS="${STREAM_FPS}"
CAPTURE_BACKEND="x11"
ENCODER="vaapi"
SUNSHINE_PACKETSIZE="${SUNSHINE_PACKETSIZE}"
NET_CONFIG="${NET}"
NET_GATEWAY="${GATE}"
NET_DNS="${DNS}"
ENABLE_SSH="${ENABLE_SSH}"
GAMES_MOUNT_ENABLED="$([[ -n "$GAMES_MOUNT" ]] && echo yes || echo no)"
KEYBOARD_LAYOUT="${KEYBOARD_LAYOUT}"
INSTALL_DESKTOP="${INSTALL_DESKTOP}"
INSTALL_DECKY="${INSTALL_DECKY}"
INSTALL_HEROIC="${INSTALL_HEROIC}"
HEROIC_VERSION="${HEROIC_VERSION}"
HEROIC_URL="${HEROIC_URL}"
HEROIC_SHA256="${HEROIC_SHA256}"
DISPLAY_SERVER="${DISPLAY_SERVER}"
HOST_INPUT_GID="$(getent group input 2>/dev/null | cut -d: -f3 || true)"
STATE_EOF
  pct push "$CTID" "$tmp_state" /etc/steamos-streaming-release --perms 0644 >>"$LOG_FILE" 2>&1
  rm -f "$tmp_state"
  msg_ok "Installation state recorded in /etc/steamos-streaming-release"
}

# ==============================================================================
# Container installer delivery
# ==============================================================================
run_container_installer() { # run_container_installer <mode: install|repair>
  local mode="$1"
  CURRENT_PHASE="Installing container payload (${mode})"
  local tmp_installer="/tmp/steamos-streaming-install.sh"
  write_container_installer "$tmp_installer"
  if [[ "$DEV_PAUSE" -eq 1 ]]; then
    echo -en "\n${YWB}[PAUSE]${CL} Installer written to ${tmp_installer}. Press Enter to run it in CT ${CTID}..." >&2
    read -r
  fi
  pct push "$CTID" "$tmp_installer" /root/steamos-streaming-install.sh --perms 0755 >>"$LOG_FILE" 2>&1
  echo -e "${INFO}${YW}Running the container installer inside CT ${CTID}. This installs Steam, Gamescope,"
  echo -e "Mesa, PipeWire and Sunshine and can take 5-15 minutes on first run.${CL}\n"
  if [[ "$DEV_TRACE" -eq 1 ]]; then
    pct exec "$CTID" -- bash /root/steamos-streaming-install.sh "$mode" 2>&1 | tee -a "$LOG_FILE"
  else
    pct exec "$CTID" -- bash /root/steamos-streaming-install.sh "$mode" 2>&1 | tee -a "$LOG_FILE" |
      grep -E "^(\[STEAMOS\]|\[ERROR\]|\[WARN\])" || true
  fi
  # The installer writes a status flag; treat a missing flag as failure even if
  # the pipe above masked the exit code.
  if ! pct exec "$CTID" -- test -f /var/log/steamos-streaming/.install-ok 2>/dev/null; then
    msg_error "Container installer did not complete successfully."
    # Preserve the container-side log on the host before any cleanup removes
    # the container, and show the tail directly.
    {
      echo "----- container /var/log/steamos-streaming/install.log (last 60 lines) -----"
      pct exec "$CTID" -- tail -n 60 /var/log/steamos-streaming/install.log 2>&1 || true
      echo "----- end container install.log -----"
    } >>"$LOG_FILE"
    echo -e "${YW}  Last container installer log lines:${CL}" >&2
    pct exec "$CTID" -- tail -n 15 /var/log/steamos-streaming/install.log 2>/dev/null | sed 's/^/    /' >&2 || true
    msg_error "Full output (host, survives cleanup): ${LOG_FILE}"
    msg_error "To keep a failed container for inspection, rerun with: dev_mode=keep"
    exit 1
  fi
  pct exec "$CTID" -- rm -f /root/steamos-streaming-install.sh >>"$LOG_FILE" 2>&1 || true
  rm -f "$tmp_installer"
  msg_ok "Container payload installed (${mode})"
}

# ==============================================================================
# Health check
# ==============================================================================
run_health_check() {
  CURRENT_PHASE="Running health check"
  msg_info "Waiting for streaming services to settle"
  sleep 20
  local rc=1
  for _ in 1 2 3 4 5 6; do
    if pct exec "$CTID" -- /usr/local/sbin/steamos-streaming-diagnose >/dev/null 2>&1; then
      rc=0
      break
    fi
    sleep 20
  done
  if [[ "$rc" -eq 0 ]]; then
    # A diagnose pass is a point-in-time sample; a crash-looping gamescope can
    # still be "active" at that instant. Watch the session over a settle
    # window and fail if it accrues automatic restarts.
    msg_info "Verifying session stability (30s watch)"
    local n0 n1
    n0="$(pct exec "$CTID" -- systemctl show -p NRestarts --value steamos-session.service 2>/dev/null || echo 0)"
    sleep 30
    n1="$(pct exec "$CTID" -- systemctl show -p NRestarts --value steamos-session.service 2>/dev/null || echo 0)"
    if ! pct exec "$CTID" -- systemctl is-active --quiet steamos-session.service ||
      [[ "${n1:-0}" -gt "${n0:-0}" ]]; then
      msg_error "steamos-session is not stable (restarts ${n0:-0} -> ${n1:-0}); the session is crash-looping."
      msg_error "Check: pct exec ${CTID} -- journalctl -u steamos-session -n 100"
      exit 1
    fi
    msg_ok "Health check passed (session stable)"
  else
    msg_warn "Health check reported failures. Details:"
    pct exec "$CTID" -- /usr/local/sbin/steamos-streaming-diagnose 2>&1 | sed 's/^/  /' || true
    msg_error "Installation is incomplete. Fix the reported items, then run:"
    msg_error "  sunshine-on-steamos.sh repair ${CTID}"
    exit 1
  fi
}

refresh_ct_ip() {
  local ip
  ip="$(pct exec "$CTID" -- sh -c "ip -4 -o addr show dev eth0 2>/dev/null | awk '{print \$4}' | cut -d/ -f1" 2>/dev/null | head -n1 || true)"
  [[ -n "$ip" ]] && CT_IP="$ip"
}

# ==============================================================================
# Summary
# ==============================================================================
print_summary() {
  CURRENT_PHASE="Summary"
  refresh_ct_ip
  echo ""
  echo -e "${GN}${BOLD}SteamOS Streaming LXC installed successfully${CL}"
  echo ""
  echo -e "${TAB}Container ID:       ${BGN}${CTID}${CL}"
  echo -e "${TAB}Hostname:           ${BGN}${HN}${CL}"
  echo -e "${TAB}IP address:         ${BGN}${CT_IP:-unknown}${CL}"
  echo -e "${TAB}GPU:                ${BGN}${GPU_NAME}${CL}"
  echo -e "${TAB}Render node:        ${BGN}${GPU_RENDER_NODE}${CL}"
  if [[ "$MULTI_GPU" == "yes" ]]; then
    echo -e "${TAB}GPU selector:       ${BGN}pct exec ${CTID} -- set-gpu egpu|igpu|auto|status${CL}"
  fi
  echo -e "${TAB}Streaming mode:     ${BGN}${STREAM_WIDTH} x ${STREAM_HEIGHT} at ${STREAM_FPS} Hz${CL}"
  echo -e "${TAB}Display server:     ${BGN}${DISPLAY_SERVER:-wayland}${CL}"
  if [[ "${INSTALL_DECKY:-no}" == "yes" ]]; then
    echo -e "${TAB}Decky Loader:       ${BGN}installed (NonSteamLaunchers plugin; dock in Gaming Mode Quick Access)${CL}"
  fi
  if [[ "${INSTALL_HEROIC:-no}" == "yes" ]]; then
    echo -e "${TAB}Heroic:             ${BGN}installed (log in via Desktop Mode; per-game 'Add to Steam')${CL}"
  fi
  echo -e "${TAB}Encoder:            ${BGN}VA-API${CL}"
  echo -e "${TAB}Sunshine web UI:    ${BGN}https://${CT_IP:-CONTAINER_IP}:47990${CL}"
  echo -e "${TAB}Steam user:         ${BGN}deck${CL}"
  if [[ "$PASSWORD_MODE" == "random" && -n "$DECK_PASSWORD" ]]; then
    echo -e "${TAB}deck password:      ${BGN}${DECK_PASSWORD}${CL} ${YWB}(shown once, not stored)${CL}"
  fi
  echo ""
  echo -e "${BOLD}Apple TV setup${CL}"
  echo -e "${TAB}1. Install Moonlight on Apple TV."
  echo -e "${TAB}2. Pair the game controller with Apple TV."
  echo -e "${TAB}3. Open Moonlight."
  echo -e "${TAB}4. Add the host manually using ${CT_IP:-CONTAINER_IP} if it is not discovered."
  echo -e "${TAB}5. Select the host."
  echo -e "${TAB}6. Moonlight will display a pairing PIN."
  echo -e "${TAB}7. Open https://${CT_IP:-CONTAINER_IP}:47990."
  echo -e "${TAB}8. Sign into Sunshine (create credentials on first visit)."
  echo -e "${TAB}9. Enter the Moonlight PIN."
  echo -e "${TAB}10. Launch Steam Gaming Mode."
  echo ""
  echo -e "${BOLD}Recommended initial Moonlight settings${CL}"
  echo -e "${TAB}Resolution: 1920 x 1080 | Frame rate: 60 FPS | Codec: Automatic"
  echo -e "${TAB}HDR: Off | Bitrate: 20-40 Mbps"
  echo ""
  echo -e "${BOLD}Maintenance${CL}"
  echo -e "${TAB}Diagnostics: ${YW}pct exec ${CTID} -- steamos-streaming-diagnose${CL}"
  echo -e "${TAB}Update:      ${YW}pct exec ${CTID} -- steamos-streaming-update${CL}"
  echo -e "${TAB}Configure:   ${YW}pct exec ${CTID} -- steamos-streaming-config${CL}"
  echo -e "${TAB}Logs:        ${YW}pct exec ${CTID} -- steamos-streaming-logs --all${CL}"
  echo ""
  echo -e "${YWB}Keep Sunshine and Steam Remote Play on a trusted local network or access them"
  echo -e "through a VPN. Do not directly forward the Sunshine web interface to the internet.${CL}"
  echo ""
  echo -e "${INFO}${YW}Steam sign-in happens through Moonlight on first connection. Steam Remote Play"
  echo -e "(Steam Link on Apple TV) can be enabled in Steam settings after signing in.${CL}"
  echo ""
}

# ==============================================================================
# deck user password application (host side, after container install)
# ==============================================================================
apply_deck_password() {
  case "$PASSWORD_MODE" in
  prompt)
    if [[ -n "$DECK_PASSWORD" ]]; then
      printf 'deck:%s\n' "$DECK_PASSWORD" | pct exec "$CTID" -- chpasswd 2>>"$LOG_FILE" ||
        msg_warn "Failed to set deck password; login stays disabled (use pct enter ${CTID})"
      DECK_PASSWORD=""
    fi
    ;;
  random)
    DECK_PASSWORD="$(head -c 32 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 16 || true)"
    if [[ -n "$DECK_PASSWORD" ]]; then
      printf 'deck:%s\n' "$DECK_PASSWORD" | pct exec "$CTID" -- chpasswd 2>>"$LOG_FILE" ||
        msg_warn "Failed to set deck password; login stays disabled (use pct enter ${CTID})"
    fi
    ;;
  none | *) ;;
  esac
}

# ==============================================================================
# Repair mode
# ==============================================================================
verify_steamos_ct() { # verify_steamos_ct <ctid>
  local ctid="$1"
  if ! pct status "$ctid" >/dev/null 2>&1; then
    msg_error "Container ${ctid} does not exist on this node."
    exit 1
  fi
  if [[ "$(pct status "$ctid" 2>/dev/null)" != *running* ]]; then
    msg_info "Starting container ${ctid}"
    silent pct start "$ctid"
    sleep 5
    msg_ok "Started container ${ctid}"
  fi
  if ! pct exec "$ctid" -- test -f /etc/steamos-streaming-release 2>/dev/null; then
    msg_error "No SteamOS Streaming installation found in CT ${ctid}"
    msg_error "(missing /etc/steamos-streaming-release). Refusing to modify it."
    exit 1
  fi
}

load_ct_release_value() { # load_ct_release_value <ctid> <key>
  pct exec "$1" -- sh -c "grep '^${2}=' /etc/steamos-streaming-release 2>/dev/null | cut -d= -f2-" 2>/dev/null |
    sed 's/^"//; s/"$//' || true
}

repair_mode() {
  CTID="$1"
  CURRENT_PHASE="Repair"
  header_info
  msg_info "Repairing SteamOS Streaming LXC ${CTID}"
  verify_steamos_ct "$CTID"
  HN="$(pct config "$CTID" | awk '/^hostname:/ {print $2}')"
  msg_ok "Verified SteamOS Streaming installation in CT ${CTID} (${HN})"

  # Reload previous streaming settings from the container state file.
  STREAM_WIDTH="$(load_ct_release_value "$CTID" STREAM_WIDTH)"
  STREAM_HEIGHT="$(load_ct_release_value "$CTID" STREAM_HEIGHT)"
  STREAM_FPS="$(load_ct_release_value "$CTID" STREAM_FPS)"
  ENABLE_SSH="$(load_ct_release_value "$CTID" ENABLE_SSH)"
  GPU_RENDER_NODE="$(load_ct_release_value "$CTID" GPU_RENDER_NODE)"
  MULTI_GPU="$(load_ct_release_value "$CTID" MULTI_GPU)"
  STREAM_WIDTH="${STREAM_WIDTH:-1920}"
  STREAM_HEIGHT="${STREAM_HEIGHT:-1080}"
  STREAM_FPS="${STREAM_FPS:-60}"
  ENABLE_SSH="${ENABLE_SSH:-no}"
  MULTI_GPU="${MULTI_GPU:-no}"
  # var_multi_gpu=yes upgrades an existing single-GPU install to the selector.
  [[ "$var_multi_gpu" == "yes" ]] && MULTI_GPU="yes"
  INSTALL_DECKY="$(load_ct_release_value "$CTID" INSTALL_DECKY)"
  INSTALL_DECKY="${INSTALL_DECKY:-no}"
  # var_decky=yes adds Decky + NonSteamLaunchers to an existing install.
  [[ "$var_decky" == "yes" ]] && INSTALL_DECKY="yes"
  INSTALL_HEROIC="$(load_ct_release_value "$CTID" INSTALL_HEROIC)"
  INSTALL_HEROIC="${INSTALL_HEROIC:-no}"
  # var_heroic=yes adds Heroic to an existing install.
  [[ "$var_heroic" == "yes" ]] && INSTALL_HEROIC="yes"
  SUNSHINE_PACKETSIZE="$(load_ct_release_value "$CTID" SUNSHINE_PACKETSIZE)"
  # var_packetsize overrides (set or clear) on repair.
  [[ -n "$var_packetsize" ]] && SUNSHINE_PACKETSIZE="$var_packetsize"

  ensure_host_modules
  if [[ "$MULTI_GPU" == "yes" ]]; then
    classify_gpus
    if [[ -z "$MULTI_GPU_IGPU_NODE" && -z "$MULTI_GPU_EGPU_NODE" ]]; then
      msg_error "GPU selector is enabled but no AMD render node was found on the host."
      exit 1
    fi
    select_default_gpu_for_multi
    GPU_NAME="${GPU_NAME:-$(load_ct_release_value "$CTID" GPU_NAME)}"
    GPU_PCI_ADDRESS="${GPU_PCI_ADDRESS:-$(load_ct_release_value "$CTID" GPU_PCI_ADDRESS)}"
  elif [[ -z "$GPU_RENDER_NODE" || ! -e "$GPU_RENDER_NODE" ]]; then
    msg_warn "Recorded render node '${GPU_RENDER_NODE:-none}' is missing; re-detecting GPU"
    detect_gpu
  else
    GPU_PCI_ADDRESS="$(load_ct_release_value "$CTID" GPU_PCI_ADDRESS)"
    GPU_NAME="$(load_ct_release_value "$CTID" GPU_NAME)"
    msg_ok "Using recorded GPU render node ${GPU_RENDER_NODE}"
  fi
  LOCAL_INPUT="yes"
  GAMES_MOUNT=""
  msg_info "Stopping streaming services in CT ${CTID}"
  pct exec "$CTID" -- systemctl stop steamos-streaming.target sunshine.service \
    steamos-session.service steamos-audio.service steamos-xorg.service >>"$LOG_FILE" 2>&1 || true
  msg_ok "Stopped streaming services"
  # Device mappings are not hot-pluggable: apply them while the CT is stopped.
  msg_info "Stopping container ${CTID} to recreate device mappings"
  silent pct stop "$CTID"
  msg_ok "Stopped container ${CTID}"
  configure_devices
  start_container
  wait_for_network
  # Keep the recorded render node in sync if the GPU was re-detected.
  pct exec "$CTID" -- sed -i \
    -e "s|^GPU_RENDER_NODE=.*|GPU_RENDER_NODE=\"${GPU_RENDER_NODE}\"|" \
    -e "s|^GPU_PCI_ADDRESS=.*|GPU_PCI_ADDRESS=\"${GPU_PCI_ADDRESS}\"|" \
    /etc/steamos-streaming-release >>"$LOG_FILE" 2>&1 || true
  # MULTI_GPU / INSTALL_DECKY are absent from older release files; add or update.
  pct exec "$CTID" -- bash -c "grep -q '^MULTI_GPU=' /etc/steamos-streaming-release &&
    sed -i 's|^MULTI_GPU=.*|MULTI_GPU=\"${MULTI_GPU}\"|' /etc/steamos-streaming-release ||
    echo 'MULTI_GPU=\"${MULTI_GPU}\"' >>/etc/steamos-streaming-release" >>"$LOG_FILE" 2>&1 || true
  pct exec "$CTID" -- bash -c "grep -q '^INSTALL_DECKY=' /etc/steamos-streaming-release &&
    sed -i 's|^INSTALL_DECKY=.*|INSTALL_DECKY=\"${INSTALL_DECKY}\"|' /etc/steamos-streaming-release ||
    echo 'INSTALL_DECKY=\"${INSTALL_DECKY}\"' >>/etc/steamos-streaming-release" >>"$LOG_FILE" 2>&1 || true
  local hkey hval
  # INSTALLER_VERSION included: the release file should reflect the installer
  # that last (re)generated the container, not the one that first created it.
  for hkey in INSTALL_HEROIC HEROIC_VERSION HEROIC_URL HEROIC_SHA256 SUNSHINE_PACKETSIZE INSTALLER_VERSION; do
    hval="${!hkey}"
    pct exec "$CTID" -- bash -c "grep -q '^${hkey}=' /etc/steamos-streaming-release &&
      sed -i 's|^${hkey}=.*|${hkey}=\"${hval}\"|' /etc/steamos-streaming-release ||
      echo '${hkey}=\"${hval}\"' >>/etc/steamos-streaming-release" >>"$LOG_FILE" 2>&1 || true
  done
  run_container_installer repair
  tighten_input_devices
  wait_for_network
  run_health_check
  refresh_ct_ip
  echo ""
  msg_ok "Repair of CT ${CTID} completed"
  echo -e "${TAB}Sunshine web UI: ${BGN}https://${CT_IP:-CONTAINER_IP}:47990${CL}"
  echo -e "${TAB}Diagnostics:     ${YW}pct exec ${CTID} -- steamos-streaming-diagnose${CL}"
}

# ==============================================================================
# Container installer delivery (community-scripts style layout)
# ==============================================================================
# The container-side installer lives in install/sunshine-on-steamos-install.sh.
# Running from a repository checkout uses that file directly; otherwise it is
# fetched from INSTALL_SOURCE_URL. The same payload handles first installation
# and repair ("install"/"repair").
INSTALL_SCRIPT_NAME="sunshine-on-steamos-install.sh"
# For published releases: the raw URL of install/${INSTALL_SCRIPT_NAME}
# (overridable from the environment for forks and testing).
INSTALL_SOURCE_URL="${INSTALL_SOURCE_URL:-https://raw.githubusercontent.com/netwarex/sunshine-on-steamos/main/install/sunshine-on-steamos-install.sh}"

write_container_installer() { # write_container_installer <output-path>
  local script_dir candidate
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  for candidate in \
    "${script_dir}/../install/${INSTALL_SCRIPT_NAME}" \
    "${script_dir}/install/${INSTALL_SCRIPT_NAME}"; do
    if [[ -r "$candidate" ]]; then
      cp "$candidate" "$1"
      chmod 0755 "$1"
      log_msg "Container installer taken from ${candidate}"
      return 0
    fi
  done
  msg_info "Downloading container installer"
  if curl -fsSL "$INSTALL_SOURCE_URL" -o "$1" && head -n1 "$1" | grep -q "bash"; then
    chmod 0755 "$1"
    msg_ok "Container installer downloaded"
    return 0
  fi
  msg_error "Could not obtain the container installer."
  msg_error "Run from a repository checkout (ct/ + install/), or set INSTALL_SOURCE_URL."
  exit 1
}

# ==============================================================================
# Usage and dispatch
# ==============================================================================
usage() {
  cat <<USAGE_EOF
${APP} LXC installer v${INSTALLER_VERSION}

Usage:
  $(basename "$0")                 Interactive installation
  $(basename "$0") repair CTID     Repair an existing installation (preserves user data)
  $(basename "$0") update CTID     Run the in-container updater
  $(basename "$0") diagnose CTID   Run the in-container health check
  $(basename "$0") --help          Show this help
  $(basename "$0") --version       Show the installer version

Developer mode: dev_mode="trace,keep,logs,pause" $(basename "$0")
USAGE_EOF
}

install_flow() {
  header_info
  validate_host
  if ! whiptail --backtitle "SteamOS Streaming LXC" --title "SteamOS Streaming LXC" \
    --yesno "This will create a new SteamOS Streaming LXC (Arch Linux, Steam Gaming Mode, Gamescope, Sunshine).\n\nProceed?" 11 70; then
    msg_error "Installation cancelled."
    exit 1
  fi
  show_privilege_warning
  detect_gpu
  select_install_mode
  ensure_host_modules
  fetch_template
  create_container
  configure_devices
  start_container
  wait_for_network
  push_state_file
  run_container_installer install
  apply_deck_password
  tighten_input_devices
  wait_for_network
  run_health_check
  print_summary
}

main() {
  color
  parse_dev_mode
  catch_errors
  case "${1:-install}" in
  install) install_flow ;;
  repair)
    if [[ -z "${2:-}" ]]; then
      usage
      exit 2
    fi
    validate_host
    repair_mode "$2"
    ;;
  update)
    if [[ -z "${2:-}" ]]; then
      usage
      exit 2
    fi
    validate_host
    verify_steamos_ct "$2"
    if [[ -n "${3:-}" ]]; then
      pct exec "$2" -- /usr/local/sbin/steamos-streaming-update "$3"
    else
      pct exec "$2" -- /usr/local/sbin/steamos-streaming-update
    fi
    ;;
  diagnose)
    if [[ -z "${2:-}" ]]; then
      usage
      exit 2
    fi
    validate_host
    verify_steamos_ct "$2"
    if [[ -n "${3:-}" ]]; then
      pct exec "$2" -- /usr/local/sbin/steamos-streaming-diagnose "$3"
    else
      pct exec "$2" -- /usr/local/sbin/steamos-streaming-diagnose
    fi
    ;;
  -h | --help | help)
    color
    usage
    ;;
  -v | --version | version) echo "${APP} LXC installer v${INSTALLER_VERSION}" ;;
  *)
    usage
    exit 2
    ;;
  esac
}

main "$@"
