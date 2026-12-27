#!/usr/bin/env bash
# Health check for the YOLO -> CAN system. Checks every layer from the bottom up:
#   services -> USB-CAN adapter -> can0 -> CAN traffic -> camera -> USB events -> model -> log -> system
# Usage:  sudo yolo-diag            (installed by install.sh)
#         sudo ./diagnose.sh
set -u

if [[ -t 1 ]]; then G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; B=$'\e[1m'; N=$'\e[0m'; else G= Y= R= B= N=; fi
PROBLEMS=()
ok()   { echo "  ${G}[ OK ]${N} $*"; }
warn() { echo "  ${Y}[WARN]${N} $*"; PROBLEMS+=("WARN: $*"); }
fail() { echo "  ${R}[FAIL]${N} $*"; PROBLEMS+=("FAIL: $*"); }
info() { echo "         $*"; }
hdr()  { echo; echo "${B}== $* ==${N}"; }
have() { command -v "$1" >/dev/null 2>&1; }

[[ $EUID -eq 0 ]] || echo "${Y}Tip: run with sudo for full results (dmesg, candump).${N}"

YOLO_UNIT=/etc/systemd/system/yolo-can.service
CAN_UNIT=/etc/systemd/system/can0.service
APP_DIR=$(grep -oP '^WorkingDirectory=\K.*' "$YOLO_UNIT" 2>/dev/null)
CAM_CFG=$(grep -oP '^Environment=CAMERA_DEVICE=\K.*' "$YOLO_UNIT" 2>/dev/null)
CAM_W=$(grep -oP '^Environment=CAM_WIDTH=\K.*' "$YOLO_UNIT" 2>/dev/null); CAM_W=${CAM_W:-640}
CAM_H=$(grep -oP '^Environment=CAM_HEIGHT=\K.*' "$YOLO_UNIT" 2>/dev/null); CAM_H=${CAM_H:-480}
IFACE=$(grep -oP '^Environment=CAN_CHANNEL=\K.*' "$YOLO_UNIT" 2>/dev/null); IFACE=${IFACE:-can0}
CAN_TTY=$(grep -oE '/dev/serial/by-id/[^ ]+' "$CAN_UNIT" 2>/dev/null | head -n1)

echo "${B}YOLO -> CAN health check   $(date '+%F %T')${N}"
echo "App dir: ${APP_DIR:-?}   Camera: ${CAM_CFG:-?} ${CAM_W}x${CAM_H}   CAN: $IFACE via ${CAN_TTY:-?}"

# ---------------------------------------------------------------- 1. services
hdr "1. Services"
for s in jetson-perf can0 yolo-can; do
    en=$(systemctl is-enabled "$s" 2>/dev/null); ac=$(systemctl is-active "$s" 2>/dev/null)
    rs=$(systemctl show -p NRestarts --value "$s" 2>/dev/null)
    line="$s: enabled=$en active=$ac restarts=${rs:-0}"
    if [[ "$en" != "enabled" ]]; then fail "$line  -> will NOT start at boot (sudo systemctl enable $s)"
    elif [[ "$ac" != "active" ]]; then fail "$line  -> not running (journalctl -u $s -n 30)"
    elif [[ "${rs:-0}" -gt 5 ]]; then warn "$line  -> restarted many times since boot, see sections below"
    else ok "$line"; fi
done

# ---------------------------------------------------------------- 2. USB-CAN adapter
hdr "2. USB-CAN adapter (USB level)"
if [[ -z "$CAN_TTY" ]]; then
    fail "no adapter path in $CAN_UNIT - run install.sh again"
elif [[ -e "$CAN_TTY" ]]; then
    ok "adapter present: $CAN_TTY -> $(readlink -f "$CAN_TTY")"
else
    fail "adapter NOT detected by Linux: $CAN_TTY"
    info "-> cable loose, adapter in a bad USB port/hub, or not enough USB power."
    info "-> plug it DIRECTLY into the Jetson, then watch: sudo dmesg -w"
    others=$(ls /dev/serial/by-id/ 2>/dev/null)
    [[ -n "$others" ]] && info "serial devices that ARE present: $others  (different adapter? run install.sh again)"
fi
if have lsusb; then
    lsusb | grep -iE 'ftdi|future tech|lawicel|can|serial' | sed 's/^/         lsusb: /'
fi

# ---------------------------------------------------------------- 3. can0 interface
hdr "3. CAN interface ($IFACE)"
CAN_UP=0
if ip link show "$IFACE" >/dev/null 2>&1; then
    if ip link show "$IFACE" | grep -q '<[^>]*\bUP\b'; then
        ok "$IFACE exists and is UP"; CAN_UP=1
    else
        fail "$IFACE exists but is DOWN (sudo systemctl restart can0)"
    fi
    ip -s link show "$IFACE" | sed -n '/RX:/,$p' | sed 's/^/        /'
else
    fail "$IFACE does not exist -> nothing can be sent. Cause is section 2 (adapter) or: journalctl -u can0 -n 30"
fi

# ---------------------------------------------------------------- 4. CAN traffic
hdr "4. CAN traffic (3 s sample)"
if [[ $CAN_UP -eq 1 ]] && have candump; then
    dump=$(timeout 3 candump "$IFACE" 2>/dev/null)
    n_all=$(printf '%s\n' "$dump" | grep -c "$IFACE" || true)
    n_hb=$(printf '%s\n' "$dump" | grep -cE "$IFACE +1A1 " || true)
    n_obj=$(printf '%s\n' "$dump" | grep -cE "$IFACE +1A2 " || true)
    n_other=$(( n_all - $(printf '%s\n' "$dump" | grep -cE "$IFACE +1A[123] " || true) ))
    if [[ $n_hb -gt 0 ]]; then
        ok "detector is sending: ~$(( n_hb / 3 )) frames/s (0x1A1), $n_obj object messages (0x1A2) in 3 s"
    else
        fail "no 0x1A1 heartbeat on $IFACE -> detector not sending (see sections 5-8)"
    fi
    [[ $n_other -gt 0 ]] && info "$n_other frames from other nodes seen (bus is alive)"
elif [[ $CAN_UP -eq 1 ]]; then
    warn "candump not installed (sudo apt install can-utils)"
else
    info "skipped (no $IFACE)"
fi

# ---------------------------------------------------------------- 5. camera
hdr "5. Camera"
vids=$(ls /dev/video* 2>/dev/null | tr '\n' ' ')
if [[ -z "$vids" ]]; then
    fail "no /dev/video* at all -> camera not detected by Linux (cable / USB port / power)"
else
    ok "video devices: $vids"
    ls /dev/v4l/by-id/ 2>/dev/null | sed 's/^/         by-id: /'
fi
if [[ -n "$CAM_CFG" && "$CAM_CFG" != "auto" && ! -e "$CAM_CFG" ]]; then
    fail "service is fixed to $CAM_CFG which does NOT exist (camera replaced?) -> set CAMERA_DEVICE=auto: run install.sh again"
fi
TEST_DEV="$CAM_CFG"
if [[ -z "$TEST_DEV" || "$TEST_DEV" == "auto" || ! -e "$TEST_DEV" ]]; then
    TEST_DEV=$(ls /dev/v4l/by-id/*-video-index0 2>/dev/null | head -n1); TEST_DEV=${TEST_DEV:-/dev/video0}
fi
if [[ -e "$TEST_DEV" ]] && have v4l2-ctl; then
    name=$(v4l2-ctl -d "$TEST_DEV" --info 2>/dev/null | grep -oP 'Card type\s*:\s*\K.*')
    info "testing $TEST_DEV ($name)"
    fmts=$(v4l2-ctl -d "$TEST_DEV" --list-formats-ext 2>/dev/null | awk -v want="${CAM_W}x${CAM_H}" '
        /\[[0-9]+\]: / { match($0, /\x27[^\x27]+\x27/); f=substr($0, RSTART+1, RLENGTH-2) }
        /Size:/ { cur=$NF }
        /Interval:/ && cur==want { if (match($0, /\([0-9.]+ fps\)/)) fps[f]=fps[f] " " substr($0, RSTART+1, RLENGTH-6) }
        END { for (k in fps) print k ":" fps[k] }')
    if [[ -n "$fmts" ]]; then
        ok "camera supports ${CAM_W}x${CAM_H} in: $(echo $fmts)  (fps)"
    else
        fail "camera does NOT support ${CAM_W}x${CAM_H}. It supports:"
        v4l2-ctl -d "$TEST_DEV" --list-formats-ext 2>/dev/null | grep -E "\]:|Size" | sed 's/^/         /' | head -20
        info "-> change CAM_WIDTH / CAM_HEIGHT in $YOLO_UNIT to one of these"
    fi
elif ! have v4l2-ctl; then
    warn "v4l2-ctl not installed (sudo apt install v4l-utils) - cannot check camera formats"
fi

# ---------------------------------------------------------------- 6. USB events
hdr "6. USB events since boot (power / cable problems show up here)"
if [[ $EUID -eq 0 ]]; then
    ev=$(dmesg 2>/dev/null | grep -iE 'usb.*disconnect|over-current|overcurrent|cannot enable|device descriptor read|ftdi|ttyUSB|uvcvideo' | tail -n 12)
    n_disc=$(dmesg 2>/dev/null | grep -ciE 'usb.*disconnect' || true)
    n_oc=$(dmesg 2>/dev/null | grep -ciE 'over-?current' || true)
    [[ -n "$ev" ]] && printf '%s\n' "$ev" | sed 's/^/         /'
    if [[ $n_oc -gt 0 ]]; then fail "$n_oc over-current events -> USB power too weak: use a POWERED USB hub"
    elif [[ $n_disc -gt 2 ]]; then warn "$n_disc USB disconnects since boot -> loose cable/connector or weak power"
    else ok "no suspicious USB events ($n_disc disconnects)"; fi
else
    info "skipped (needs sudo)"
fi

# ---------------------------------------------------------------- 7. model files
hdr "7. Model files"
CFG="$APP_DIR/config_infer_primary_yoloV8.txt"
if [[ -f "$CFG" ]]; then
    for key in onnx-file model-engine-file custom-lib-path labelfile-path; do
        val=$(grep -oP "^$key=\K.*" "$CFG" | head -n1)
        [[ -z "$val" ]] && continue
        p="$val"; [[ "$p" != /* ]] && p="$APP_DIR/$p"
        if [[ -e "$p" ]]; then ok "$key = $val"
        elif [[ "$key" == "model-engine-file" ]]; then warn "$key = $val missing -> will be rebuilt at start (takes minutes)"
        else fail "$key = $val missing"; fi
    done
else
    fail "config not found: $CFG"
fi

# ---------------------------------------------------------------- 8. detector log
hdr "8. Detector log (last lines of this boot)"
journalctl -u yolo-can -b --no-pager -n 12 -o cat 2>/dev/null | sed 's/^/         /'
last_status=$(journalctl -u yolo-can -b --no-pager -o cat 2>/dev/null | grep '\[STATUS\]' | tail -n1)
[[ -n "$last_status" ]] && info "latest: $last_status"

# ---------------------------------------------------------------- 9. system
hdr "9. System"
have nvpmodel && info "power mode: $(nvpmodel -q 2>/dev/null | head -n1)"
for z in /sys/class/thermal/thermal_zone*; do
    t=$(cat "$z/temp" 2>/dev/null) || continue; n=$(cat "$z/type" 2>/dev/null)
    [[ -z "$t" ]] && continue
    c=$(( t / 1000 ))
    if [[ $c -ge 85 ]]; then fail "temperature $n = ${c}C (throttling!)"
    elif [[ $c -ge 70 ]]; then warn "temperature $n = ${c}C"; fi
done
info "max temperature: $(cat /sys/class/thermal/thermal_zone*/temp 2>/dev/null | sort -n | tail -n1 | awk '{print int($1/1000)}')C"
free=$(df -h / | awk 'NR==2 {print $4 " free (" $5 " used)"}'); info "disk: $free"
info "clock: $(date '+%F %T')  (year 2000 = clock not set, harmless but confusing in logs)"

# ---------------------------------------------------------------- summary
hdr "SUMMARY"
if [[ ${#PROBLEMS[@]} -eq 0 ]]; then
    echo "  ${G}Everything looks fine.${N}"
else
    echo "  Fix the FIRST problem first - later ones are often caused by it:"
    for p in "${PROBLEMS[@]}"; do
        case "$p" in FAIL*) echo "  ${R}$p${N}";; *) echo "  ${Y}$p${N}";; esac
    done
fi
echo
