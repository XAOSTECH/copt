#!/usr/bin/env bash
# ============================================================================
# copt — Capture Operations with auto-restart and container exec support
# ============================================================================
# Main entry point for copt. Handles auto-restart, USB reconnect, container exec mode detection, and preview window integration.
#
# Execution mode (auto-detected):
#
#   exec  — On the host: execs into the running devcontainer (DEFAULT).
#            Uses the container's FFmpeg (NVENC SDK 13.0), CUDA, and all
#            streaming tools. USB device must be in devcontainer.json runArgs.
#
#   local — Inside a devcontainer: runs copt-worker.sh directly.
#
#   host  — Host-only mode (--host flag or no container). Direct hardware
#            access with lower latency. Requires FFmpeg + NVIDIA on host.
#
# Default stream: 4K 30fps HDR10 PQ → YouTube Live HLS
#   Profile : usb-capture-4k30-hdr
#   Device  : resolved by VID:PID 3188:1000 (no /dev/videoX index used)
#
# Setup (one-time, on the HOST):
#   sudo usermod -aG video $USER        # then log out / back in
#   sudo apt install v4l-utils          # v4l2-ctl for device discovery
#   cp copt.sh ~/bin/copt && chmod +x ~/bin/copt
#
# Usage:
#   copt --hls --hls-url https://... -y STREAM_KEY   # HDR stream
#   copt --preview --hls -y STREAM_KEY               # with preview window
#   copt -o ~/capture.mkv                            # record to file
#   copt --dry-run -o /tmp/test.mkv                  # 5s test clip
#   copt --profile usb-capture-1080p30 -y KEY        # 1080p stable
#   copt --host -y STREAM_KEY                        # force host execution
#
# Options:
#   --preview             Launch preview window alongside stream
#   --profile NAME        Override default profile (usb-capture-4k30-hdr)
#   --host                Force host execution (skip container, lower latency)
#   (all other args passed to copt-worker.sh)
#
# Environment overrides:
#   COPT_USB_VID_PID      VID:PID of capture card (default: 3188:1000)
#   COPT_CONTAINER        Force container "runtime:id" (e.g. podman:abc123)
#   COPT_RESTART_DELAY    Seconds between restarts (default: 5)
#   COPT_MAX_RETRIES      Max retries, 0=infinite (default: 0)
#
# SPDX-Licence-Identifier: GPL-3.0-or-later
# ============================================================================

set -euo pipefail

# ── Colours ──────────────────────────────────────────────────────────────────
C_GRN='\033[0;32m' C_YEL='\033[0;33m' C_RED='\033[0;31m' C_CYN='\033[0;36m' C_RST='\033[0m'
ok() { printf "${C_GRN}[OK]${C_RST}  %s\n" "$*"; }
warn() { printf "${C_YEL}[!!]${C_RST}  %s\n" "$*"; }
err() { printf "${C_RED}[ERR]${C_RST} %s\n" "$*"; }
info() { printf "[${C_CYN}INFO${C_RST}] %s\n" "$*"; }
die() {
    err "$@"; exit 1
}

# ── Config ────────────────────────────────────────────────────────────────────
VID_PID="${COPT_USB_VID_PID:-3188:1000}"
RESTART_DELAY="${COPT_RESTART_DELAY:-5}"
MAX_RETRIES="${COPT_MAX_RETRIES:-0}"
DEFAULT_PROFILE="usb-capture-4k30-hdr"
PREVIEW_ENABLED=0
PREVIEW_PID=""
PREVIEW_SOURCE=""
PREVIEW_ENV_ARGS=()
FORCE_HOST_MODE=0
STOP_REQUESTED=0
CHILD_PID=""
CHILD_PGID=""
KILL_STALE_FFMPEG="${COPT_KILL_STALE:-1}"

USB_DISCONNECT_RE='Device.*disconnected|select timed out|Input/output error|No such device|failed to reset|double free'

# ============================================================================
# Helpers
# ============================================================================

# Start preview window if --preview flag was passed
start_preview() {
    local preview_script=""

    # Find copt-preview.sh in the same location as this script
    local script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [[ -f "${script_dir}/copt-preview.sh" ]]; then
        preview_script="${script_dir}/copt-preview.sh"
    elif command -v copt-preview &>/dev/null; then
        preview_script=$(command -v copt-preview)
    else
        warn "copt-preview.sh not found - skipping preview"
        return 1
    fi

    info "Starting preview window..."
    local preview_args=(start)
    if [[ -n "$PREVIEW_SOURCE" ]]; then
        preview_args+=(--source "$PREVIEW_SOURCE")
    else
        preview_args+=(--device "$VIDEO_DEV")
    fi
    "$preview_script" "${preview_args[@]}" &>/dev/null &
    sleep 1

    # Check if preview started successfully
    if "$preview_script" status &>/dev/null; then
        PREVIEW_PID=$(cat /tmp/copt-preview.pid 2>/dev/null || echo "")
        ok "Preview window opened (PID: ${PREVIEW_PID})"
    else
        warn "Preview failed to start (stream will continue)"
    fi
}

# Stop preview window
stop_preview() {
    if [[ -n "$PREVIEW_PID" ]] || [[ -f /tmp/copt-preview.pid ]]; then
        info "Stopping preview window..."
        local script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        if [[ -f "${script_dir}/copt-preview.sh" ]]; then
            "${script_dir}/copt-preview.sh" stop &>/dev/null || true
        elif command -v copt-preview &>/dev/null; then
            copt-preview stop &>/dev/null || true
        fi
    fi
}

# Kill stale ffmpeg/ffplay/alsa processes that hold devices
kill_stale_ffmpeg() {
    [[ "$KILL_STALE_FFMPEG" -eq 1 ]] || return 0

    # Kill any ffmpeg process using the video device
    if pgrep -f "ffmpeg.*${VIDEO_DEV}" &>/dev/null; then
        warn "Found stale ffmpeg using ${VIDEO_DEV} — stopping"
        pkill -TERM -f "ffmpeg.*${VIDEO_DEV}" 2>/dev/null || true
        sleep 0.5
        pkill -9 -f "ffmpeg.*${VIDEO_DEV}" 2>/dev/null || true
    fi

    # Kill any orphaned ffmpeg processes (including root-owned)
    local orphaned_ffmpeg
    orphaned_ffmpeg=$(ps aux | grep -E '[f]fmpeg.*(/dev/video|hw:[0-9]|/tmp/copt)' | awk '{print $2}' || true)
    if [[ -n "$orphaned_ffmpeg" ]]; then
        warn "Found orphaned FFmpeg processes: $orphaned_ffmpeg"
        for pid in $orphaned_ffmpeg; do
            kill -9 "$pid" 2>/dev/null || sudo kill -9 "$pid" 2>/dev/null || true
        done
    fi

    # Kill any ffplay preview windows (may hold audio)
    if pgrep -f "ffplay" &>/dev/null; then
        warn "Killing stale ffplay preview processes"
        pkill -9 -f "ffplay" 2>/dev/null || true
    fi

    # Kill any alsa/pulseaudio processes stuck on audio device
    if pgrep -f "alsa|pulseaudio" &>/dev/null; then
        warn "Clearing stuck audio daemon processes"
        pkill -9 aplay 2>/dev/null || true
        pkill -9 arecord 2>/dev/null || true
        # Restart PulseAudio daemon to release audio device lock
        pkill -9 pulseaudio 2>/dev/null || true
        sleep 0.5
        # Try to restart pulseaudio in user session
        if command -v pulseaudio &>/dev/null; then
            systemctl --user restart pulseaudio 2>/dev/null || true
            pulseaudio --daemonize 2>/dev/null || true
        fi
    fi

    # Give devices time to fully release
    sleep 0.5
}

# Disable systemd services that may interfere with device access
disable_capture_services() {
    local services=(
        "usb-capture-ffmpeg.service"
        "usb-capture-monitor.service"
        "ugreen-ffmpeg.service"
        "ugreen-monitor.service"
    )

    for service in "${services[@]}"; do
        if systemctl is-active --quiet "$service" 2>/dev/null; then
            warn "Stopping and disabling ${service}"
            sudo systemctl stop "$service" 2>/dev/null || true
            sudo systemctl disable "$service" 2>/dev/null || true
        fi
    done
}

# Start HLS upload relay (async uploader for YouTube)
RELAY_PID=""

# Kill stale relay processes from previous runs
kill_stale_relay() {
    if pgrep -f "hls-upload-relay.sh" &>/dev/null; then
        warn "Killing stale HLS relay processes"
        pkill -9 -f "hls-upload-relay.sh" 2>/dev/null || true
        # Wait for processes to actually die
        for i in {1..10}; do
            pgrep -f "hls-upload-relay.sh" &>/dev/null || break
            sleep 0.1
        done
        if pgrep -f "hls-upload-relay.sh" &>/dev/null; then
            err "Failed to kill stale relay processes"
            return 1
        fi
    fi
    # Clear stale upload tracking log
    rm -f /tmp/hls-uploaded.log 2>/dev/null
}

start_relay() {
    local relay_script=""

    # Only start relay if user requested HLS streaming (detected from --hls flag)
    [[ $STREAMING_HINT -eq 0 ]] && return 0

    # Check if --hls was explicitly passed (not --rtmp)
    local has_hls=0
    for _a in "${FILTERED_ARGS[@]+"${FILTERED_ARGS[@]}"}"; do
        [[ "$_a" == "--hls" ]] && has_hls=1 && break
    done
    [[ $has_hls -eq 0 ]] && return 0

    # If YouTube URL is set by parent script, use it
    local youtube_url="${COPT_HLS_URL:-${YT_HLS_URL:-}}"

    if [[ -z "$youtube_url" ]]; then
        warn "YouTube HLS URL not available — relay will not start"
        return 0
    fi

    # Kill any stale relay processes and clear upload log
    kill_stale_relay

    # Find relay script using already-computed SCRIPT_DIR
    if [[ -f "${SCRIPT_DIR}/../scripts/hls-upload-relay.sh" ]]; then
        relay_script="${SCRIPT_DIR}/../scripts/hls-upload-relay.sh"
    elif [[ -f "${SCRIPT_DIR}/hls-upload-relay.sh" ]]; then
        relay_script="${SCRIPT_DIR}/hls-upload-relay.sh"
    else
        warn "HLS relay script not found (looked for ${SCRIPT_DIR}/../scripts/hls-upload-relay.sh) — uploads will be synchronous"
        return 0
    fi

    [[ ! -x "$relay_script" ]] && chmod +x "$relay_script" 2>/dev/null

    # Start relay in background
    mkdir -p /tmp/hls
    info "Starting HLS relay..."
    "$relay_script" --hls-dir /tmp/hls \
        --youtube-url "$youtube_url" \
        --segment-name stream &>/tmp/hls-relay.log &
    RELAY_PID=$!
    ok "Relay started (PID: $RELAY_PID)"
}

# Stop HLS upload relay
stop_relay() {
    local killed_any=0
    if [[ -n "$RELAY_PID" ]] && kill -0 "$RELAY_PID" 2>/dev/null; then
        info "Stopping HLS relay (PID: $RELAY_PID)..."
        kill -TERM "$RELAY_PID" 2>/dev/null || true
        sleep 0.5
        kill -9 "$RELAY_PID" 2>/dev/null || true
        killed_any=1
    fi
    # Kill any orphaned relay processes
    if pgrep -f "hls-upload-relay.sh" &>/dev/null; then
        [[ $killed_any -eq 0 ]] && info "Stopping orphaned HLS relay processes..."
        pkill -9 -f "hls-upload-relay.sh" 2>/dev/null || true
        # Wait for cleanup
        for i in {1..5}; do
            pgrep -f "hls-upload-relay.sh" &>/dev/null || break
            sleep 0.1
        done
    fi
}

# Fast exit handler (Ctrl+C)
on_interrupt() {
    STOP_REQUESTED=1
    info "Interrupt received — shutting down gracefully..."
    stop_preview
    exit 0
}
trap on_interrupt INT TERM
trap 'stop_relay; disable_capture_services; kill_stale_ffmpeg; stop_preview; rm -f "$tmplog"' EXIT

# True when this process is running inside a container
in_container() {
    [[ -f /run/.containerenv ]] || [[ -f /.dockerenv ]]
}

# Find the copt devcontainer by image name; prints "runtime:containerid"
# Image: devcontrol/streaming:latest  (set in .devcontainer/devcontainer.json)
# Override: COPT_CONTAINER=podman:ID
find_container() {
    local cid="" runtime
    for runtime in podman docker; do
        command -v "$runtime" &>/dev/null || continue
        cid=$("$runtime" ps \
            --filter "ancestor=devcontrol/streaming:latest" \
            --filter "status=running" \
            --format "{{.ID}}" 2>/dev/null | head -1) || true
        if [[ -n "$cid" ]]; then
            echo "$runtime:$cid"; return 0
        fi
    done
    return 1
}

# Resolve capture device — stable udev symlink preferred, sysfs fallback
find_video_device() {
    # Prefer stable udev symlink (set up by 99-usb-video-capture.rules)
    # The udev rule already filters by VID:PID, so if it exists, use it.
    if [[ -e /dev/usb-video-capture1 ]]; then
        echo "/dev/usb-video-capture1"; return 0
    fi

    local vid="${1%%:*}" pid="${1##*:}" sys_dev
    for sys_dev in /sys/bus/usb/devices/*/; do
        local v p
        v=$(cat "${sys_dev}idVendor" 2>/dev/null) || continue
        p=$(cat "${sys_dev}idProduct" 2>/dev/null) || continue
        if [[ "${v,,}" == "${vid,,}" && "${p,,}" == "${pid,,}" ]]; then
            local node
            node=$(find "$sys_dev" -maxdepth 6 -name "video[0-9]*" \
                -path "*/video4linux/*" 2>/dev/null \
                | head -1 | xargs -r basename)
            if [[ -n "$node" && -e "/dev/$node" ]]; then
                echo "/dev/$node"; return 0
            fi
        fi
    done
    # v4l2-ctl fallback
    if command -v v4l2-ctl &>/dev/null; then
        local node
        node=$(v4l2-ctl --list-devices 2>/dev/null \
            | awk '/UGREEN|ITE|25173|'"${vid}"'/{f=1} f && /\/dev\/video/{print $1; exit}')
        if [[ -n "$node" && -e "$node" ]]; then
            echo "$node"; return 0
        fi
    fi
    return 1
}

# Poll until device node + lsusb entry reappear
wait_for_device() {
    local dev="$1" timeout="${COPT_USB_RECONNECT_TIMEOUT:-120}" elapsed=0
    warn "Waiting up to ${timeout}s for ${dev} (${VID_PID}) to reappear..."
    while [[ $elapsed -lt $timeout ]]; do
        if [[ -e "$dev" ]] && lsusb 2>/dev/null | grep -qi "$VID_PID"; then
            sleep "${COPT_USB_SETTLE_DELAY:-2}"
            ok "${dev} ready after ${elapsed}s"
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    err "${dev} did not reappear within ${timeout}s"; return 1
}

# ============================================================================
# Main
# ============================================================================
# ── Parse flags early (needed for --host) ───────────────────────────────────
USER_ARGS=("$@")
has_profile=0
FILTERED_ARGS=()
EFFECTIVE_PROFILE="$DEFAULT_PROFILE"

# Parse user args: extract --preview, --host, --profile, and streaming flags
# --profile=VALUE is normalised to --profile VALUE so the worker always gets
# the two-token form and we can extract the effective value unambiguously.
STREAMING_HINT=0
SKIP_RELAY=0
_next_is_profile=0
for _a in "${USER_ARGS[@]+"${USER_ARGS[@]}"}"; do
    if [[ $_next_is_profile -eq 1 ]]; then
        EFFECTIVE_PROFILE="$_a"
        FILTERED_ARGS+=("$_a")
        _next_is_profile=0
    elif [[ "$_a" == "--profile" ]]; then
        has_profile=1
        FILTERED_ARGS+=("$_a")
        _next_is_profile=1
    elif [[ "$_a" == --profile=* ]]; then
        has_profile=1
        EFFECTIVE_PROFILE="${_a#--profile=}"
        FILTERED_ARGS+=(--profile "$EFFECTIVE_PROFILE")
    elif [[ "$_a" == "--skip-relay" || "$_a" == "--no-relay" ]]; then
        SKIP_RELAY=1
    elif [[ "$_a" == "--help" || "$_a" == "-h" ]]; then
        # Pass --help through to worker (which prints full usage and exits) but skip all the relay/USB setup overhead first.
        FILTERED_ARGS+=("$_a")
    elif [[ "$_a" == "--preview" ]]; then
        PREVIEW_ENABLED=1
    elif [[ "$_a" == "--host" ]]; then
        FORCE_HOST_MODE=1
    elif [[ "$_a" == "--hls" || "$_a" == "--rtmp" || "$_a" == "-y" || "$_a" == "--youtube-key" || "$_a" == "--hls-url" || "$_a" == "--rtmp-url" ]]; then
        STREAMING_HINT=1
        FILTERED_ARGS+=("$_a")
    else
        FILTERED_ARGS+=("$_a")
    fi
done

# ------------------------------------------------------------------
# Early exit for --help / -h: don't start relay, don't check USB, just exec the worker with --help and let it print usage + exit.
# ------------------------------------------------------------------
for _a in "${USER_ARGS[@]+"${USER_ARGS[@]}"}"; do
    if [[ "$_a" == "--help" || "$_a" == "-h" ]]; then
        exec bash "$(find /home/jnxlr/PRO/WEB/CST/copt/src /workspaces/CST/copt/src /workspaces/copt/src -name copt-worker.sh 2>/dev/null | head -1)" --help 2>/dev/null \
            || {
                bash -n 2>/dev/null
                echo "(worker not found — run from repo)"; exit 1
            }
    fi
done

echo ""
echo "  copt — USB/Wayland capture with HDR support"
echo "  USB device : ${VID_PID}"
echo "  Profile    : ${EFFECTIVE_PROFILE}"
echo ""

# When preview is enabled for streaming, use stream-based preview (no device grab)
if [[ $PREVIEW_ENABLED -eq 1 && $STREAMING_HINT -eq 1 ]]; then
    PREVIEW_SOURCE="udp://127.0.0.1:11000?pkt_size=1316"
    PREVIEW_ENV_ARGS+=("COPT_PREVIEW_OUTPUT=${PREVIEW_SOURCE}")
    PREVIEW_ENV_ARGS+=("COPT_PREVIEW_FORMAT=mpegts")
fi

# ── Determine execution mode and resolve copt-worker.sh path ────────────────
EXEC_MODE=""
RUNTIME=""
CONTAINER_ID=""
COPT_SCRIPT=""

if in_container; then
    # ── local: already inside the devcontainer — run copt-worker.sh directly ──
    EXEC_MODE=local
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    COPT_SCRIPT="${SCRIPT_DIR}/copt-worker.sh"
    [[ -f "$COPT_SCRIPT" ]] || die "copt-worker.sh not found at: ${COPT_SCRIPT}"
    info "In-container mode — running copt-worker.sh directly"
    ok "copt: ${COPT_SCRIPT}"
else
    # ── On the host — check if forced to host-only mode ───────────────────────
    if [[ $FORCE_HOST_MODE -eq 1 ]]; then
        info "Host-only mode forced (--host flag)"
        SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
        HOST_SCRIPT="${SCRIPT_DIR}/copt-worker.sh"
        if [[ ! -f "$HOST_SCRIPT" ]]; then
            for candidate in \
                ~/PRO/WEB/CST/copt/src/copt-worker.sh \
                /workspaces/CST/copt/src/copt-worker.sh \
                /workspaces/copt/src/copt-worker.sh
            do
                [[ -f "$candidate" ]] && {
                    HOST_SCRIPT="$candidate"; break
                }
            done
        fi
        [[ -f "$HOST_SCRIPT" ]] || die "copt-worker.sh not found. Try without --host flag."
        EXEC_MODE=host
        COPT_SCRIPT="$HOST_SCRIPT"
        # Update SCRIPT_DIR to the real location (may differ from readlink if found via candidate)
        SCRIPT_DIR="$(cd "$(dirname "$COPT_SCRIPT")" && pwd)"
        ok "copt (host-only): ${COPT_SCRIPT}"
        info "Lower latency mode - using host FFmpeg/NVENC directly"
    else
        # ── Default: exec into devcontainer (bleeding-edge FFmpeg/CUDA/NVENC) ──
        # Container exec is preferred when available: the devcontainer holds compiled FFmpeg (NVENC SDK 13.0), CUDA, and all streaming tools.
        # Fallback to host-direct only when no container is running.
        CONTAINER_RAW="${COPT_CONTAINER:-}"
        if [[ -z "$CONTAINER_RAW" ]]; then
            CONTAINER_RAW=$(find_container) || true
        fi

        if [[ -n "$CONTAINER_RAW" ]]; then
            RUNTIME="${CONTAINER_RAW%%:*}"
            CONTAINER_ID="${CONTAINER_RAW##*:}"
            ok "Container: ${CONTAINER_ID} (via ${RUNTIME})"

            EXEC_MODE=exec
            for candidate in /workspaces/CST/copt/src/copt-worker.sh /workspaces/copt/src/copt-worker.sh; do
                if "$RUNTIME" exec "$CONTAINER_ID" test -f "$candidate" 2>/dev/null; then
                    COPT_SCRIPT="$candidate"; break
                fi
            done
            [[ -n "$COPT_SCRIPT" ]] \
                || die "copt-worker.sh not found in container. Expected: /workspaces/CST/copt/src/copt-worker.sh"
            info "Container mode — running inside devcontainer (FFmpeg/NVENC/CUDA)"
            ok "copt (in container): ${COPT_SCRIPT}"
        else
            # Fallback: no container running — run directly on host
            warn "No devcontainer found — falling back to host-direct mode"
            warn "Start the VS Code devcontainer for full NVENC/CUDA support"
            # Resolve via readlink first so an installed symlink (~/bin/copt) points back to the repo
            SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
            HOST_SCRIPT="${SCRIPT_DIR}/copt-worker.sh"
            if [[ ! -f "$HOST_SCRIPT" ]]; then
                for candidate in \
                    ~/PRO/WEB/CST/copt/src/copt-worker.sh \
                    /workspaces/CST/copt/src/copt-worker.sh \
                    /workspaces/copt/src/copt-worker.sh
                do
                    [[ -f "$candidate" ]] && {
                        HOST_SCRIPT="$candidate"; break
                    }
                done
            fi
            [[ -f "$HOST_SCRIPT" ]] || die "copt-worker.sh not found on host and no container running."
            EXEC_MODE=host
            COPT_SCRIPT="$HOST_SCRIPT"
            # Keep SCRIPT_DIR consistent with the resolved script location
            SCRIPT_DIR="$(cd "$(dirname "$COPT_SCRIPT")" && pwd)"
            ok "copt (host fallback): ${COPT_SCRIPT}"
        fi
    fi
fi

# ── USB device ────────────────────────────────────────────────────────────────
info "Looking for USB device ${VID_PID}..."
lsusb 2>/dev/null | grep -qi "$VID_PID" \
    || die "USB device ${VID_PID} not on bus. Is UGREEN 25173 plugged in?"
VIDEO_DEV=$(find_video_device "$VID_PID") \
    || die "No /dev/videoX for ${VID_PID}. Try: v4l2-ctl --list-devices"
ok "Video device: ${VIDEO_DEV}"
[[ -r "$VIDEO_DEV" ]] \
    || die "Cannot read ${VIDEO_DEV}.\n  sudo usermod -aG video \$USER  (then log out/in)"

# ── Build copt arg list ───────────────────────────────────────────────────────
rebuild_args() {
    BASE_ARGS=(--capture-mode usb --usb-device "$VIDEO_DEV" --usb-vid-pid "$VID_PID")
    [[ $has_profile -eq 0 ]] && BASE_ARGS+=(--profile "$DEFAULT_PROFILE")
    COPT_ARGS=("${BASE_ARGS[@]}" "${FILTERED_ARGS[@]+"${FILTERED_ARGS[@]}"}")
}
rebuild_args

# ── Autorestart loop ──────────────────────────────────────────────────────────
retry_count=0
start_time=$(date +%s)
tmplog=$(mktemp /tmp/copt-host-XXXXXX.log)

info "Exec mode: ${EXEC_MODE}  |  autorestart: enabled  |  max: ${MAX_RETRIES:-infinite}"
[[ $PREVIEW_ENABLED -eq 1 ]] && info "Preview: enabled (window will open)"
echo ""

# Load YouTube URL early before starting relay (use existing SCRIPT_DIR)
CFG_ENV_FILE="${SCRIPT_DIR}/../cfg/.env"

# Try to load from cfg/.env first
if [[ -f "$CFG_ENV_FILE" ]]; then
    YT_HLS_URL=$(grep "^YT_HLS_URL=" "$CFG_ENV_FILE" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"' | xargs) || true
    if [[ -n "$YT_HLS_URL" ]]; then
        # Show URL with partial cid masking (first 8 chars + *)
        url_display="${YT_HLS_URL%%=*}=" # base: ?cid=
        cid_part="${YT_HLS_URL#*cid=}"   # everything after cid=
        cid_key="${cid_part%&*}"         # just the cid value
        if [[ ${#cid_key} -gt 8 ]]; then
            url_display="${url_display}${cid_key:0:8}***"
        else
            url_display="${url_display}***"
        fi
        # Add any query parameters after cid
        rest="${YT_HLS_URL#*cid=*&}"
        [[ -n "$rest" ]] && url_display="${url_display}&${rest}" || url_display="${url_display}&..."
        info "Loaded YT_HLS_URL from cfg/.env: ${url_display}"
    else
        warn "CFG_ENV_FILE exists but YT_HLS_URL not found or empty in: $CFG_ENV_FILE"
    fi
else
    warn "CFG_ENV_FILE not found: $CFG_ENV_FILE"
fi

# Also try ~/.env as fallback
if [[ -z "${YT_HLS_URL:-}" ]] && [[ -f "$HOME/.env" ]]; then
    YT_HLS_URL=$(grep "^YT_HLS_URL=" "$HOME/.env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"' | xargs) || true
    if [[ -n "$YT_HLS_URL" ]]; then
        info "Loaded YT_HLS_URL from ~/.env"
    fi
fi

# Start HLS relay if doing async uploads
start_relay || true

# Start preview window if requested
if [[ $PREVIEW_ENABLED -eq 1 ]]; then
    start_preview || warn "Preview unavailable - continuing with stream only"
    echo ""
fi

while true; do
    retry_count=$((retry_count + 1))
    if [[ $MAX_RETRIES -gt 0 && $retry_count -gt $MAX_RETRIES ]]; then
        err "Max retries (${MAX_RETRIES}) reached — giving up."; exit 1
    fi
    [[ $retry_count -eq 1 ]] && ok "Attempt #${retry_count}" \
        || warn "Restart attempt #${retry_count}"
    : >"$tmplog"

    # Ensure no stale ffmpeg holds the device before starting
    kill_stale_ffmpeg

    env_prefix=()
    if [[ ${#PREVIEW_ENV_ARGS[@]} -gt 0 ]]; then
        env_prefix=(env "${PREVIEW_ENV_ARGS[@]}")
    fi
    sudo_prefix=()
    if [[ $EUID -ne 0 ]]; then
        sudo_prefix=(sudo)
    fi

    set +e
    case "$EXEC_MODE" in
        local)
            # Inside container already — run directly
            "${sudo_prefix[@]}" "${env_prefix[@]}" bash "$COPT_SCRIPT" "${COPT_ARGS[@]}" \
                2> >(tee -a "$tmplog" >&2)
            ;;
        host)
            # On host — run directly (USB device natively visible)
            "${sudo_prefix[@]}" "${env_prefix[@]}" bash "$COPT_SCRIPT" "${COPT_ARGS[@]}" \
                2> >(tee -a "$tmplog" >&2)
            ;;
        exec)
            # Exec into container (device must be in devcontainer.json)
            exec_env_args=(
                --env DISPLAY="${DISPLAY:-:0}"
                --env WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}"
                --env XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
                --env COPT_USB_VID_PID="$VID_PID"
            )
            for env_kv in "${PREVIEW_ENV_ARGS[@]}"; do
                exec_env_args+=(--env "$env_kv")
            done
            "$RUNTIME" exec \
                "${exec_env_args[@]}" \
                -it "$CONTAINER_ID" \
                "${sudo_prefix[@]}" "${env_prefix[@]}" bash "$COPT_SCRIPT" "${COPT_ARGS[@]}" \
                2> >(tee -a "$tmplog" >&2)
            ;;
    esac
    exit_code=$?
    set -e

    case $exit_code in
        0)
            ok "copt exited cleanly."
            info "Total runtime: $(($(date +%s) - start_time))s"
            exit 0
            ;;
        1)
            err "copt exited with a configuration error — not restarting."
            err "Check the output above for the root cause."
            exit 1
            ;;
        130 | 143)
            info "Interrupted by user — stopping."
            exit 0
            ;;
        *)
            warn "copt exited with code ${exit_code}"
            ;;
    esac

    # USB disconnect handling — re-resolve device in case index changed
    if grep -qiE "$USB_DISCONNECT_RE" "$tmplog" 2>/dev/null; then
        warn "USB disconnect detected — UGREEN 25173 USB-C instability"
        info "Hardware tip: replace USB-C cable / update BIOS / use USB 3.0 port"
        if wait_for_device "$VIDEO_DEV"; then
            new_dev=$(find_video_device "$VID_PID") || new_dev="$VIDEO_DEV"
            if [[ "$new_dev" != "$VIDEO_DEV" ]]; then
                warn "Device re-enumerated: ${VIDEO_DEV} → ${new_dev}"
                VIDEO_DEV="$new_dev"
                rebuild_args
            fi
        else
            err "Device did not reappear — aborting."; exit 1
        fi
    fi

    info "Waiting ${RESTART_DELAY}s before restart..."
    sleep "$RESTART_DELAY"
    echo ""
done
