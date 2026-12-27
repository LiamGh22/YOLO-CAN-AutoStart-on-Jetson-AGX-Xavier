#!/bin/sh
# Brings up a slcan USB-CAN adapter as a SocketCAN interface and supervises it.
# Started by can0.service (as root):   can0-run.sh <tty> <slcan speed code> [iface]
#   - waits as long as needed for the adapter to be plugged in
#   - starts slcand and sets the interface UP
#   - exits as soon as the adapter is unplugged or the interface disappears,
#     so systemd restarts it and it comes back automatically when re-plugged.
TTY="$1"
SPEED="$2"
IFACE="${3:-can0}"

if [ -z "$TTY" ] || [ -z "$SPEED" ]; then
    echo "usage: $0 <tty> <slcan speed code> [iface]"
    exit 2
fi

# 1) wait for the adapter
n=0
while [ ! -e "$TTY" ]; do
    [ $((n % 30)) -eq 0 ] && echo "waiting for USB-CAN adapter $TTY (not plugged in / not detected by USB)"
    n=$((n + 1))
    sleep 1
done
echo "adapter found: $TTY -> $(readlink -f "$TTY")"

modprobe slcan 2>/dev/null

# 2) start slcand in the foreground (as a child we can watch)
slcand -o -c -F -s"$SPEED" "$TTY" "$IFACE" &
PID=$!

stop_slcand() {
    kill "$PID" 2>/dev/null
    wait "$PID" 2>/dev/null
}
trap 'stop_slcand; exit 0' TERM INT

# 3) wait for the interface, then set it up
i=0
while ! ip link show "$IFACE" >/dev/null 2>&1; do
    i=$((i + 1))
    if ! kill -0 "$PID" 2>/dev/null; then echo "slcand exited during start"; exit 1; fi
    if [ $i -gt 40 ]; then echo "$IFACE did not appear after 10 s"; stop_slcand; exit 1; fi
    sleep 0.25
done
ip link set "$IFACE" txqueuelen 1000
ip link set "$IFACE" up || { echo "could not set $IFACE up"; stop_slcand; exit 1; }
echo "$IFACE is UP (slcand -s$SPEED)"

# 4) supervise
while kill -0 "$PID" 2>/dev/null; do
    if [ ! -e "$TTY" ]; then
        echo "USB-CAN adapter disappeared ($TTY) - check cable / USB power. Restarting when it is back."
        stop_slcand
        exit 1
    fi
    if ! ip link show "$IFACE" >/dev/null 2>&1; then
        echo "$IFACE disappeared - restarting"
        stop_slcand
        exit 1
    fi
    sleep 1
done
echo "slcand exited - restarting"
exit 1
