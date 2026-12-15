"""Tests for lumen_frame_check.py: python3 -m unittest discover tools/motion-test"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lumen_frame_check as fc  # noqa: E402


def levels(counter, white=235, black=16):
    return [white if bit else black for bit in fc.encode_cells(counter)]


class Barcode(unittest.TestCase):
    def test_crc8_check_value(self):
        # Standard CRC-8 (poly 0x07, init 0) check value; the Swift generator uses the same algorithm.
        self.assertEqual(fc.crc8(b"123456789"), 0xF4)

    def test_round_trip_every_counter(self):
        for counter in range(fc.MOD):
            self.assertEqual(fc.decode_cells(levels(counter)), counter)

    def test_layout(self):
        cells = fc.encode_cells(0)
        self.assertEqual(len(cells), fc.CELLS)
        self.assertTrue(cells[0])
        self.assertFalse(cells[-1])

    def test_flipped_bit_is_rejected(self):
        bad = levels(1234)
        bad[5] = 251 - bad[5]
        self.assertIsNone(fc.decode_cells(bad))

    def test_low_contrast_is_unreadable(self):
        self.assertIsNone(fc.decode_cells(levels(7, white=120, black=100)))


class NewFrames(unittest.TestCase):
    def test_repeats_drops_and_wrap(self):
        samples = [(0, fc.MOD - 2), (1, fc.MOD - 2), (2, fc.MOD - 1), (3, 1), (4, None), (5, 2)]
        self.assertEqual(fc.new_frames(samples), [(0, fc.MOD - 2), (2, fc.MOD - 1), (3, fc.MOD + 1), (5, fc.MOD + 2)])

    def test_older_counter_is_skipped(self):
        self.assertEqual([c for _, c in fc.new_frames([(0, 10), (1, 11), (2, 9), (3, 12)])], [10, 11, 12])

    def test_misread_ahead_is_skipped(self):
        # 500 passed the CRC by chance: the next sample (12) is behind it, so it is a misread.
        self.assertEqual([c for _, c in fc.new_frames([(0, 10), (1, 11), (2, 500), (3, 12)])], [10, 11, 12])


class Analyze(unittest.TestCase):
    def test_steady_stream_with_one_drop_and_one_freeze(self):
        # 120 fps stream sampled at 240 fps: each frame twice, frame 50 never shown, frame 80 held for 250 ms.
        samples = []
        t = 0.0
        for counter in range(1, 121):
            if counter == 50:
                t += 1 / 120
                continue
            hold = 0.25 if counter == 80 else 1 / 120
            for k in range(round(hold * 240)):
                samples.append((t + k / 240, counter))
            t += hold
        result = fc.analyze(samples, 120)
        self.assertEqual(result["expected"], 120)
        self.assertEqual(result["dropped"], 1)
        self.assertEqual(result["freezes"], 1)
        self.assertAlmostEqual(result["p50"], 1000 / 120, places=3)
        self.assertAlmostEqual(result["max"], 250, places=3)
        self.assertEqual(result["late"], 2)  # the gap left by frame 50 and the freeze
        self.assertAlmostEqual(result["recording_fps"], 240, delta=3)  # the dropped frame leaves no samples

    def test_one_camera_frame_late_is_not_late(self):
        # 240 fps camera, 120 fps stream, every tenth frame shown one camera frame late: 12.5 ms intervals,
        # exactly the threshold, with timestamps rounded like ffprobe's.
        samples, i = [], 0
        for counter in range(1, 121):
            n = 3 if counter % 10 == 0 else 1 if counter % 10 == 1 and counter > 1 else 2
            for _ in range(n):
                samples.append((round(i / 240, 6), counter))
                i += 1
        result = fc.analyze(samples, 120)
        self.assertEqual(result["dropped"], 0)
        self.assertEqual(result["late"], 0)

    def test_too_few_frames(self):
        self.assertNotIn("expected", fc.analyze([(0, 5), (1, None)], 120))
        self.assertIn("not enough readable frames", fc.report(fc.analyze([(0, 5)], 120), 120))

    def test_report_warns_on_slow_recording(self):
        samples = [(i / 60, i) for i in range(60)]
        self.assertIn("warning", fc.report(fc.analyze(samples, 120), 120))


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "needs ffmpeg")
class EndToEnd(unittest.TestCase):
    def test_encoded_video(self):
        # A 640x400 'screen' at 60 fps showing counters 1..60 with 30 missing, through a real H.264 encode.
        w, h = 640, 400
        band_top = h - round(h * fc.BAND)
        frames = []
        for counter in [c for c in range(1, 61) if c != 30]:
            row = bytearray()
            for cell, white in enumerate(fc.encode_cells(counter)):
                x0, x1 = round(cell * w / fc.CELLS), round((cell + 1) * w / fc.CELLS)
                row += bytes([235 if white else 16]) * (x1 - x0)
            frames.append(bytes([90]) * (w * band_top) + bytes(row) * (h - band_top))
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "screen.mp4")
            subprocess.run(["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "gray", "-s", f"{w}x{h}", "-r", "60",
                            "-i", "-", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "18", path],
                           input=b"".join(frames), check=True)
            result = fc.analyze(fc.read_video(path, "0:0:iw:ih"), 60)
        self.assertEqual(result["unreadable"], 0)
        self.assertEqual(result["expected"], 60)
        self.assertEqual(result["dropped"], 1)
        self.assertAlmostEqual(result["p50"], 1000 / 60, places=1)


if __name__ == "__main__":
    unittest.main()
