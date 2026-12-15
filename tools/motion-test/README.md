# motion test overlay

Double-click `lumen-motion-test.command` (default 75 seconds; pass a number of seconds to change
it) and it overlays a full-screen animated window on **every** display: a moving box, a sweeping
colour bar, a clock/frame counter and a barcode at the bottom. Each display is redrawn at its own
refresh rate (the terminal prints it per screen), so a 120 Hz virtual display gets 120 new frames a
second. The first version redrew at a fixed 60 Hz, which made every 120 Hz reading meaningless: one
captured frame in two was a duplicate.

Without moving content, ScreenCaptureKit has nothing new to capture and the encoder takes the
"re-encode the last frame" shortcut, which makes encode rate, encoder output latency and frame
processing latency readings meaningless. With the overlay running, every frame is real work, so
the numbers in the log mean something. Ctrl-C ends it early. Needs macOS 14 or newer.

## What the client really showed: `lumen_frame_check.py`

The barcode carries a frame counter and a CRC-8 (the method of
[remote-desktop-benchmark](https://github.com/LewisOrton/remote-desktop-benchmark), MIT). Film the
client while it streams the overlay and the script tells which frames reached the screen and when.

1. Start the stream from the iPad (120 fps), then run the motion test on the Mac.
2. On the iPad, record the screen (Control Centre, Screen Recording) for 20 to 30 seconds. A
   slow-motion video from a phone (240 fps) held still in front of the iPad works too; pass
   `--crop X:Y:W:H` with the iPad screen's rectangle in that video.
3. Send the video to the Mac, then (`brew install ffmpeg` once):

   ```sh
   python3 lumen_frame_check.py ~/Downloads/recording.mov --fps 120
   ```

It prints:

- **frames shown / dropped**: counters that never appeared on the client.
- **delivered fps**: new frames per second on the client.
- **time between new frames (p50/p95/p99/max)**: 8.33 ms everywhere is a perfect 120 Hz stream;
  p99 or max well above it is the stutter a player feels.
- **late** and **freezes**: intervals over 1.5 frames, and over 200 ms.

A recording slower than twice the stream frame rate cannot see every frame: the script warns, and
"dropped" is then an upper bound. Intervals stay right to within one recording frame. The tests run
with `python3 -m unittest discover tools/motion-test`.

## What the host sent: the log

With `min_log_level = debug`, Lumen logs every 20 seconds the spread of the time between two frames
leaving the Mac:

```
Video: frame send interval (p50/p95/p99/max): 8.33ms/8.41ms/9.02ms/12.10ms, late (>12.50ms): 0/2400 frames
```

`tools/scroll-prof/lumen-metrics.sh` collects it with the other metrics. If the log is regular and
the client video is not, the loss is on the network or in the client; if both show the same
stutter, it starts on the Mac.

## 120 Hz checklist

Lumen's defaults are already the low-latency choice: `virtual_display = enabled`,
`virtual_display_fps = 0` (the virtual display follows the client's frame rate),
`vt_realtime`, `vt_low_latency` and `vt_drain` enabled, `drop_stale_frames_macos` enabled. Check
that none of them was changed in `sunshine.conf`, then:

- **Moonlight on the iPad**: 120 FPS, the iPad's native resolution, HEVC, a bitrate the Wi-Fi holds
  (start around 80 Mbps and raise it while the client shows no dropped frames).
- **Network**: the Mac on Ethernet, the iPad on 5 GHz Wi-Fi. At home, connect to the Mac's local
  address rather than through Tailscale (the log names the path the client used).
- **Measure before and after each change**: one motion test, one recording, one
  `lumen_frame_check.py` report and the log line, so a change is kept only when the numbers move.
