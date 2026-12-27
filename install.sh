#!/usr/bin/env bash
# Installs / updates the auto-start services (slcan USB-CAN version, v3).
# Run from the folder that contains yolo_can_service.py and config_infer_primary_yoloV8.txt:
#     sudo CAN_BITRATE=500000 ./install.sh
# Optional overrides:  CAN_TTY=/dev/serial/by-id/...   CAMERA_DEVICE=/dev/video0 (default: auto)
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "Run with sudo:  sudo CAN_BITRATE=500000 ./install.sh"; exit 1; }

APP_DIR="${APP_DIR:-$(cd "$(dirname "$0")" && pwd)}"
RUN_USER="${RUN_USER:-${SUDO_USER:-$USER}}"
CAN_BITRATE="${CAN_BITRATE:-500000}"   # must match the car / receiver bus
CAMERA_DEVICE="${CAMERA_DEVICE:-auto}"

# slcand bitrate codes
case "$CAN_BITRATE" in
    10000) SLCAN_SPEED=0 ;;  20000) SLCAN_SPEED=1 ;;  50000) SLCAN_SPEED=2 ;;
    100000) SLCAN_SPEED=3 ;; 125000) SLCAN_SPEED=4 ;; 250000) SLCAN_SPEED=5 ;;
    500000) SLCAN_SPEED=6 ;; 800000) SLCAN_SPEED=7 ;; 1000000) SLCAN_SPEED=8 ;;
    *) echo "Unsupported CAN_BITRATE for slcan: $CAN_BITRATE"; exit 1 ;;
esac

# Stable path of the USB-CAN serial adapter
if [[ -z "${CAN_TTY:-}" ]]; then
    mapfile -t TTYS < <(ls /dev/serial/by-id/* 2>/dev/null || true)
    mapfile -t CANLIKE < <(printf '%s\n' "${TTYS[@]}" | grep -iE 'can|lawicel' || true)
    if [[ ${#CANLIKE[@]} -eq 1 && -n "${CANLIKE[0]}" ]]; then
        CAN_TTY="${CANLIKE[0]}"
    elif [[ ${#TTYS[@]} -eq 1 ]]; then
        CAN_TTY="${TTYS[0]}"
    elif [[ ${#TTYS[@]} -gt 1 ]]; then
        echo "Several serial devices found, choose one and run again with CAN_TTY=... :"
        printf '  %s\n' "${TTYS[@]}"
        exit 1
    else
        # Adapter not plugged in right now: keep the one from the previous install, if any
        CAN_TTY="$(grep -oE '/dev/serial/by-id/[^ ]+' /etc/systemd/system/can0.service 2>/dev/null | head -n1 || true)"
        if [[ -z "$CAN_TTY" ]]; then
            echo "No USB-CAN adapter found in /dev/serial/by-id/ - plug it in and run again."
            exit 1
        fi
        echo "WARNING: adapter not plugged in now, keeping previous path: $CAN_TTY"
    fi
fi

echo "App dir     : $APP_DIR"
echo "Run as user : $RUN_USER"
echo "Camera      : $CAMERA_DEVICE"
echo "CAN adapter : $CAN_TTY"
echo "CAN bitrate : $CAN_BITRATE (slcand -s$SLCAN_SPEED)"

for f in yolo_can_service.py can0-run.sh can0.service yolo-can.service jetson-perf.service; do
    [[ -f "$APP_DIR/$f" ]] || { echo "$f not found in $APP_DIR"; exit 1; }
done
command -v slcand >/dev/null || { echo "slcand not found - run: sudo apt install can-utils"; exit 1; }

install -m 755 "$APP_DIR/can0-run.sh" /usr/local/sbin/can0-run.sh
[[ -f "$APP_DIR/diagnose.sh" ]] && install -m 755 "$APP_DIR/diagnose.sh" /usr/local/bin/yolo-diag

sed -e "s|__CAN_TTY__|$CAN_TTY|g" \
    -e "s|__SLCAN_SPEED__|$SLCAN_SPEED|g" \
    "$APP_DIR/can0.service" > /etc/systemd/system/can0.service
cp "$APP_DIR/jetson-perf.service" /etc/systemd/system/jetson-perf.service
sed -e "s|__RUN_USER__|$RUN_USER|g" \
    -e "s|__APP_DIR__|$APP_DIR|g" \
    -e "s|__CAMERA_DEVICE__|$CAMERA_DEVICE|g" \
    "$APP_DIR/yolo-can.service" > /etc/systemd/system/yolo-can.service

usermod -aG video,dialout "$RUN_USER"

# Stop any slcand / test program started by hand, so the services can take over
systemctl stop yolo-can.service can0.service 2>/dev/null || true
pkill -f yolo_can_service.py 2>/dev/null || true
pkill slcand 2>/dev/null || true
sleep 1

systemctl daemon-reload
systemctl enable can0.service jetson-perf.service yolo-can.service
systemctl restart can0.service
systemctl start jetson-perf.service
systemctl restart yolo-can.service

echo
echo "Done."
echo "  Health check : sudo yolo-diag"
echo "  CAN log      : journalctl -u can0 -f"
echo "  Detector log : journalctl -u yolo-can -f"
