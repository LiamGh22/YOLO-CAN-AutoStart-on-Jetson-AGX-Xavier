#!/usr/bin/env python3
"""
YOLO (DeepStream nvinfer) + NvDCF tracker -> CAN bus
Headless version, meant to run as a systemd service in the car.

v3 - robust version:
  * Detection runs even when CAN is missing; CAN is (re)connected in the background
    whenever can0 appears / disappears (adapter unplugged, slcand restarted ...).
  * CAMERA_DEVICE=auto picks the connected USB camera by itself and waits for it.
  * Camera format is checked before starting: raw (YUYV) or MJPEG, with or without the
    requested FPS. If the camera cannot do the requested size, the log lists what it can do.
  * A [STATUS] line every 30 s: fps, CAN state, sent / dropped / errors.

CAN protocol (11-bit IDs, unchanged layout):
  0x1A1  [frame_hi, frame_lo, n_objects, 0, 0, 0, 0, 0]                   once per frame (heartbeat)
  0x1A2  [frame_hi, frame_lo, obj_id, x_hi, x_lo, y_hi, y_lo, class_id]   per object (box centre)
  0x1A3  [frame_hi, frame_lo, obj_id, w_hi, w_lo, h_hi, h_lo, conf%]      per object (box size)
Coordinates are in camera pixels (streammux runs at camera resolution).
"""
import os
import sys
import glob
import errno
import time
import signal
import socket

import gi
gi.require_version('Gst', '1.0')
from gi.repository import GLib, Gst
import pyds
import can

# ---------------- configuration (override with environment variables) ----------------
BASE_DIR = os.path.dirname(os.path.abspath(__file__))

CAMERA_DEVICE = os.environ.get("CAMERA_DEVICE", "auto")   # "auto" or a path like /dev/video0
CAM_WIDTH = int(os.environ.get("CAM_WIDTH", "640"))
CAM_HEIGHT = int(os.environ.get("CAM_HEIGHT", "480"))
CAM_FPS = os.environ.get("CAM_FPS", "").strip()            # e.g. "25"; empty = camera default
CAN_CHANNEL = os.environ.get("CAN_CHANNEL", "can0")
PGIE_CONFIG = os.environ.get("PGIE_CONFIG", os.path.join(BASE_DIR, "config_infer_primary_yoloV8.txt"))
TRACKER_LIB = "/opt/nvidia/deepstream/deepstream/lib/libnvds_nvmultiobjecttracker.so"
TRACKER_CONFIG = os.environ.get(
    "TRACKER_CONFIG",
    "/opt/nvidia/deepstream/deepstream/samples/configs/deepstream-app/config_tracker_NvDCF_perf.yml")

# COCO class ids to send: 0 person, 1 bicycle, 2 car, 3 motorcycle, 5 bus, 7 truck
SEND_CLASSES = {int(c) for c in os.environ.get("SEND_CLASSES", "0,2").split(",") if c.strip()}

CAN_SEND_TIMEOUT = 0.005      # seconds; never block the video thread for long
STALL_TIMEOUT = 10            # seconds without frames -> exit, systemd restarts us
STATUS_INTERVAL = 30          # seconds between [STATUS] log lines

ID_FRAME, ID_POS, ID_SIZE = 0x1A1, 0x1A2, 0x1A3


def log(tag, msg):
    print(f"[{tag}] {msg}", flush=True)


# ---------------- CAN (self-reconnecting) ----------------
class CanLink:
    """Keeps a socketcan connection to CAN_CHANNEL. Never blocks, never crashes the program.
    maintain() is called every second from the main loop; send() from the video thread."""

    def __init__(self, channel):
        self.channel = channel
        self.bus = None
        self.ifindex = None
        self.sent = 0
        self.dropped = 0          # messages not sent because CAN was not available
        self.errors = 0           # send errors while CAN was open
        self._last_err_log = 0.0
        self._last_wait_log = 0.0

    @property
    def state(self):
        return "UP" if self.bus is not None else "DOWN"

    def _close(self):
        bus, self.bus, self.ifindex = self.bus, None, None
        if bus is not None:
            try:
                bus.shutdown()
            except Exception:
                pass

    def maintain(self):
        try:
            idx = socket.if_nametoindex(self.channel)
        except OSError:
            idx = None

        if self.bus is not None and idx != self.ifindex:
            log("CAN", f"{self.channel} disappeared (USB-CAN adapter unplugged or slcand restarted)")
            self._close()

        if self.bus is None:
            if idx is None:
                now = time.monotonic()
                if now - self._last_wait_log > 30:
                    log("CAN", f"{self.channel} does not exist yet - detection keeps running, "
                               f"CAN messages are dropped until it appears (check: systemctl status can0)")
                    self._last_wait_log = now
            else:
                try:
                    self.bus = can.Bus(channel=self.channel, interface="socketcan")
                    self.ifindex = idx
                    log("CAN", f"{self.channel} connected")
                except (OSError, can.CanError) as e:
                    log("CAN", f"{self.channel} exists but could not be opened: {e}")
        return True   # keep the GLib timer running

    def send(self, arb_id, data):
        bus = self.bus
        if bus is None:
            self.dropped += 1
            return
        try:
            bus.send(can.Message(arbitration_id=arb_id, data=data, is_extended_id=False),
                     timeout=CAN_SEND_TIMEOUT)
            self.sent += 1
        except (can.CanError, OSError) as e:
            self.errors += 1
            now = time.monotonic()
            if now - self._last_err_log > 5:
                hint = ""
                if getattr(e, "errno", None) == errno.ENOBUFS or "buffer" in str(e).lower():
                    hint = " (TX buffer full: nobody on the bus ACKs? check wiring, 120 ohm termination, bitrate)"
                log("CAN", f"send failed ({self.errors} total): {e}{hint}")
                self._last_err_log = now

    def shutdown(self):
        self._close()


canlink = CanLink(CAN_CHANNEL)
last_frame_time = time.monotonic()
frames_counted = 0


def u16(v):
    v = max(0, min(int(v), 0xFFFF))
    return [(v >> 8) & 0xFF, v & 0xFF]


# ---------------- probe ----------------
def tracker_src_pad_buffer_probe(pad, info, u_data):
    global last_frame_time, frames_counted
    last_frame_time = time.monotonic()

    gst_buffer = info.get_buffer()
    if not gst_buffer:
        return Gst.PadProbeReturn.OK
    batch_meta = pyds.gst_buffer_get_nvds_batch_meta(hash(gst_buffer))
    if not batch_meta:
        return Gst.PadProbeReturn.OK

    l_frame = batch_meta.frame_meta_list
    while l_frame is not None:
        try:
            frame_meta = pyds.NvDsFrameMeta.cast(l_frame.data)
        except StopIteration:
            break
        frames_counted += 1

        fh, fl = u16(int(frame_meta.frame_num) & 0xFFFF)

        objs = []
        l_obj = frame_meta.obj_meta_list
        while l_obj is not None:
            try:
                obj = pyds.NvDsObjectMeta.cast(l_obj.data)
            except StopIteration:
                break
            if obj.class_id in SEND_CLASSES:
                objs.append(obj)
            try:
                l_obj = l_obj.next
            except StopIteration:
                break

        # Header once per frame (sent even with 0 objects, so the receiver knows we are alive)
        canlink.send(ID_FRAME, [fh, fl, min(len(objs), 255), 0, 0, 0, 0, 0])

        for obj in objs:
            r = obj.rect_params
            x_c = r.left + r.width / 2
            y_c = r.top + r.height / 2
            raw_conf = obj.tracker_confidence if obj.tracker_confidence > 0 else obj.confidence
            conf = min(max(int(raw_conf * 100), 0), 100)
            obj_id = int(obj.object_id) & 0xFF
            cls = int(obj.class_id) & 0xFF

            canlink.send(ID_POS, [fh, fl, obj_id, *u16(x_c), *u16(y_c), cls])
            canlink.send(ID_SIZE, [fh, fl, obj_id, *u16(r.width), *u16(r.height), conf])

        try:
            l_frame = l_frame.next
        except StopIteration:
            break

    return Gst.PadProbeReturn.OK


# ---------------- camera discovery ----------------
def camera_candidates():
    if CAMERA_DEVICE != "auto":
        return [CAMERA_DEVICE]
    by_id = sorted(glob.glob("/dev/v4l/by-id/*-video-index0"))
    plain = sorted(glob.glob("/dev/video*"), key=lambda p: int(p.replace("/dev/video", "") or 0))
    return by_id + [p for p in plain if p not in {os.path.realpath(b) for b in by_id}]


def query_camera_caps(dev):
    """Ask the camera which formats/sizes/fps it supports (v4l2src in READY state)."""
    src = Gst.ElementFactory.make("v4l2src", None)
    src.set_property("device", dev)
    if src.set_state(Gst.State.READY) == Gst.StateChangeReturn.FAILURE:
        src.set_state(Gst.State.NULL)
        return None
    caps = src.get_static_pad("src").query_caps(None)
    src.set_state(Gst.State.NULL)
    return caps


def describe_caps(caps):
    seen = []
    for i in range(caps.get_size()):
        s = caps.get_structure(i)
        name = s.get_name()
        fmt = s.get_value("format") if s.has_field("format") else ""
        ok_w, w = s.get_int("width")
        ok_h, h = s.get_int("height")
        if ok_w and ok_h:
            item = f"{name.split('/')[-1]}{('/' + str(fmt)) if fmt else ''} {w}x{h}"
            if item not in seen:
                seen.append(item)
    return ", ".join(seen[:25]) or "(nothing)"


def choose_camera_format(caps):
    """Return (kind, caps_string) or None. Prefers raw, then MJPEG; requested FPS first."""
    fps_opts = [f", framerate={CAM_FPS}/1", ""] if CAM_FPS else [""]
    for media, kind in (("video/x-raw", "raw"), ("image/jpeg", "jpeg")):
        for fps in fps_opts:
            want = f"{media}, width={CAM_WIDTH}, height={CAM_HEIGHT}{fps}"
            if caps.can_intersect(Gst.Caps.from_string(want)):
                return kind, want
    return None


def wait_for_camera():
    """Block until a camera that supports CAM_WIDTH x CAM_HEIGHT is found. Returns (dev, kind, caps)."""
    last_log = 0.0
    while True:
        problems = []
        for dev in camera_candidates():
            if not os.path.exists(dev):
                problems.append(f"{dev}: not present")
                continue
            caps = query_camera_caps(dev)
            if caps is None or caps.is_empty():
                problems.append(f"{dev}: cannot be opened (busy, or not a capture device)")
                continue
            fmt = choose_camera_format(caps)
            if fmt is None:
                problems.append(f"{dev}: does not support {CAM_WIDTH}x{CAM_HEIGHT}. "
                                f"Supported: {describe_caps(caps)}")
                continue
            return dev, fmt[0], fmt[1]

        now = time.monotonic()
        if now - last_log > 30:
            if not problems:
                problems = ["no /dev/video* device at all - is the USB camera plugged in?"]
            log("CAM", "waiting for a usable camera:")
            for p in problems:
                log("CAM", "  " + p)
            last_log = now
        time.sleep(2)


# ---------------- pipeline ----------------
def make(factory, name):
    el = Gst.ElementFactory.make(factory, name)
    if el is None:
        raise RuntimeError(f"Could not create element {factory}")
    return el


def main():
    global last_frame_time
    exit_code = [0]

    Gst.init(None)
    log("MAIN", f"start: camera={CAMERA_DEVICE} {CAM_WIDTH}x{CAM_HEIGHT} fps={CAM_FPS or 'default'} "
                f"can={CAN_CHANNEL} classes={sorted(SEND_CLASSES)}")

    canlink.maintain()                         # connect now if can0 exists; otherwise later
    cam_dev, cam_kind, cam_caps = wait_for_camera()
    log("CAM", f"using {cam_dev} -> {os.path.realpath(cam_dev)} as {cam_kind}: {cam_caps}")

    pipeline = Gst.Pipeline()

    source = make("v4l2src", "usb-cam-source")
    source.set_property("device", cam_dev)
    caps_v4l2src = make("capsfilter", "v4l2src_caps")
    caps_v4l2src.set_property("caps", Gst.Caps.from_string(cam_caps))

    chain = [source, caps_v4l2src]
    if cam_kind == "jpeg":
        chain += [make("jpegparse", "jpeg-parse"), make("jpegdec", "jpeg-decoder")]
    chain += [make("videoconvert", "convertor_src1"), make("nvvideoconvert", "convertor_src2")]
    caps_nvmm = make("capsfilter", "nvmm_caps")
    caps_nvmm.set_property("caps", Gst.Caps.from_string("video/x-raw(memory:NVMM)"))
    chain.append(caps_nvmm)

    streammux = make("nvstreammux", "stream-muxer")
    streammux.set_property("live-source", 1)
    streammux.set_property("width", CAM_WIDTH)     # same as camera: no stretching, coords = camera pixels
    streammux.set_property("height", CAM_HEIGHT)
    streammux.set_property("batch-size", 1)
    streammux.set_property("batched-push-timeout", 40000)

    pgie = make("nvinfer", "primary-inference")
    pgie.set_property("config-file-path", PGIE_CONFIG)

    tracker = make("nvtracker", "tracker")
    tracker.set_property("tracker-width", 640)
    tracker.set_property("tracker-height", 384)
    tracker.set_property("ll-lib-file", TRACKER_LIB)
    tracker.set_property("ll-config-file", TRACKER_CONFIG)

    sink = make("fakesink", "fakesink")
    sink.set_property("sync", False)
    sink.set_property("enable-last-sample", False)

    for el in chain + [streammux, pgie, tracker, sink]:
        pipeline.add(el)
    for a, b in zip(chain, chain[1:]):
        if not a.link(b):
            raise RuntimeError(f"could not link {a.get_name()} -> {b.get_name()}")
    sinkpad = streammux.get_request_pad("sink_0")
    assert caps_nvmm.get_static_pad("src").link(sinkpad) == Gst.PadLinkReturn.OK
    assert streammux.link(pgie)
    assert pgie.link(tracker)
    assert tracker.link(sink)

    tracker.get_static_pad("src").add_probe(Gst.PadProbeType.BUFFER, tracker_src_pad_buffer_probe, 0)

    loop = GLib.MainLoop()

    def on_bus_message(_bus, message):
        t = message.type
        if t == Gst.MessageType.ERROR:
            err, dbg = message.parse_error()
            log("GST", f"ERROR from {message.src.get_name()}: {err} | {dbg}")
            exit_code[0] = 1
            loop.quit()
        elif t == Gst.MessageType.EOS:
            log("GST", "end of stream (camera unplugged?)")
            exit_code[0] = 1
            loop.quit()
        elif t == Gst.MessageType.WARNING:
            w, _dbg = message.parse_warning()
            log("GST", f"warning: {w}")
        return True

    gst_bus = pipeline.get_bus()
    gst_bus.add_signal_watch()
    gst_bus.connect("message", on_bus_message)

    def watchdog():
        if time.monotonic() - last_frame_time > STALL_TIMEOUT:
            log("WATCHDOG", f"no frames for {STALL_TIMEOUT}s (camera frozen/unplugged?), exiting -> restart")
            exit_code[0] = 1
            loop.quit()
            return False
        return True

    status_state = {"t": time.monotonic(), "frames": 0}

    def status():
        now = time.monotonic()
        fps = (frames_counted - status_state["frames"]) / max(now - status_state["t"], 1e-6)
        status_state.update(t=now, frames=frames_counted)
        log("STATUS", f"fps={fps:.1f} can={canlink.state} sent={canlink.sent} "
                      f"dropped(no CAN)={canlink.dropped} errors={canlink.errors}")
        return True

    def on_signal():
        log("MAIN", "stop signal received")
        loop.quit()
        return False

    GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, on_signal)
    GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, on_signal)

    if pipeline.set_state(Gst.State.PLAYING) == Gst.StateChangeReturn.FAILURE:
        log("GST", "could not start pipeline")
        return 1

    # The first start may build the TensorRT engine; give the watchdog generous slack.
    last_frame_time = time.monotonic() + 600
    GLib.timeout_add_seconds(2, watchdog)
    GLib.timeout_add_seconds(1, canlink.maintain)
    GLib.timeout_add_seconds(STATUS_INTERVAL, status)

    log("MAIN", "running")
    try:
        loop.run()
    finally:
        pipeline.set_state(Gst.State.NULL)
        canlink.shutdown()
    return exit_code[0]


if __name__ == "__main__":
    sys.exit(main())
