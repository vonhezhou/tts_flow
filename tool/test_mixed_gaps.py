import json
from pathlib import Path
import tempfile
import unittest

import numpy as np

from mixed_gaps import (gaps, native_windows, pump_summary, pump_windows,
                        server_windows, shared_packets, summarize)


class MixedGapsTest(unittest.TestCase):
    def test_reject_false_success_and_mixed_capacities(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for pid, ms in enumerate([40, 40, 120]):
                d = root/f'client-{pid}'
                d.mkdir()
                events = [json.dumps(dict(completed=n, elapsedMs=n*384, pid=pid,
                                          rssBytes=2048, mixed=True, capacityMs=ms))
                          for n in (20, 40, 60)]
                (d/'flutter.log').write_text('\n'.join(events+['All tests passed!']))
                (d/'usage.txt').write_text('0:05 0:01 2048 1024\n0:15 0:02 2048 1024\n')
                wave = dict(frames=60*18432, covered=60*18432, passed=True, first=None,
                            start=0, different=[0, 0], maxError=[1, 1])
                (d/'wave.json').write_text(json.dumps(wave))
                timing = dict(count=60, capacityMs=ms, exitCode=0, startNs=0, stopNs=25000000000)
                (d/'timing.json').write_text(json.dumps(timing))
            with self.assertRaisesRegex(ValueError, 'matching count'):
                summarize(root, None)
            (d/'wave.json').write_text(json.dumps(dict(wave, different=[0, 1])))
            with self.assertRaisesRegex(ValueError, 'mixed capture'):
                summarize(root, None)
            (d/'timing.json').write_text(json.dumps(dict(timing, exitCode=1)))
            with self.assertRaisesRegex(ValueError, 'status disagree'):
                summarize(root, None)

    def test_preserve_source_silence_and_allow_quantization(self):
        ref = np.array([0, 10, 0, -9, 2], dtype=np.int32)
        pcm = np.array([[0, 0], [11, 9], [0, 0], [0, 0], [0, 0],
                        [-9, -9], [2, 2], [0, 0]], dtype=np.int16)
        self.assertEqual(gaps(pcm, ref), [(3, 2)])
        for broken in (pcm[1:], pcm[:-2], pcm[:, ::-1] * 2, pcm[[0, 1, 5, 6]]):
            with self.subTest(broken=broken), self.assertRaises(ValueError):
                gaps(broken, ref)

    def test_reject_damage_to_only_one_channel(self):
        pcm = np.array([[4, 4], [0, 7], [8, 8]], dtype=np.int16)
        with self.assertRaises(ValueError):
            gaps(pcm, np.array([4, 7, 8]))


class PumpWindowsTest(unittest.TestCase):
    def test_reference_end_not_audio_length_establishes_readiness(self):
        rows = ['P 8 36', 'J 9 16', 'W 10 360', 'R 11 360',
                'P 12 72', 'J 13 16', 'W 14 18', 'R 15 18']
        samples = ['Z 1 35 2', 'Z 3 36 4', 'Z 5 34 6', 'Z 12 72 14']
        packets = shared_packets(rows, samples, {0: 11, 180: 15})
        self.assertEqual(packets[0]['sampledReadyUs'], 5)
        self.assertNotIn('sampledReadyUs', packets[180])
        for broken in (rows[1:], rows[:-1], rows[:2]+['W 10 16']+rows[3:]):
            with self.assertRaises(ValueError):
                shared_packets(broken, samples, {0: 11, 180: 15})

    def test_mono_refill_after_server_empty_with_clock_uncertainty(self):
        events = np.zeros((2, 18), dtype=np.int64)
        events[:, [1, 2, 3, 17]] = [[1, 2, 720, 102], [11, 12, 900, 114]]
        lines = ['R 103 1440 0', 'R 116 360 0', 'Q 104 1440 0', 'D 106 1440 0',
                 'U 107 1440 0', 'Q 117 1800 0', 'D 118 1800 0']
        row = dict(submitted=720)
        events[:, 0] = 1
        server_windows(lines, events, [row])
        self.assertEqual(row['server'].pop('crossing'), dict(
            lastEndUs=-5, startMinUs=4, startMaxUs=6, endUs=7, write=True, uncredited=720))
        self.assertEqual(row['server'], dict(writeMinUs=4, writeMaxUs=6, writeEndUs=7,
                                             priorEndUs=-5, receiveUs=9, queueUs=10))
        server_windows(lines[:4]+lines[5:], events, [row])
        self.assertIsNone(row['server'])
        for broken in (lines[:-1], ['R 103 1441 0']+lines[1:]):
            with self.assertRaises(ValueError):
                server_windows(broken, events, [row])

    def test_native_read_sample_precedes_refill_and_notification_can_arrive_later(self):
        events = np.array([[1, 0, 1, 720, 0, -1, -1, 0, 0, 0, 0, -1],
                           [0, 2, 5, 720, 180, 240, -1, 0, 1, 1, 0, 3],
                           [1, 9, 10, 900, 180, 720, 720, 0, 0, 1, 0, 1],
                           [0, 11, 12, 900, 900, 900, 720, 0, 0, 1, 0, 1]])
        row = dict(submitted=720, uncreditedBeforeNext=720, nextCredit=180)
        native_windows(events, [row], 900, 720)
        self.assertEqual(row['native'], dict(uncredited=540, unreadAtSample=480,
                                             sampleAgeUs=7, notificationRelativeUs=1))
        events[1, 9] = 0
        native_windows(events, [row], 900, 720)
        self.assertIsNone(row['native']['sampleAgeUs'])
        with self.assertRaises(ValueError):
            native_windows(events, [row], 1800, 720)
        with self.assertRaisesRegex(ValueError, 'credits disagree'):
            native_windows(events, [dict(row, nextCredit=179)], 900, 720)

    def test_source_zeros_allow_only_one_submission_boundary(self):
        trace = np.array([[0, 1, 2, 1, 0, 0, 0, 1],
                          [3, 4, 5, 3, 1, 0, 0, 1],
                          [6, 7, 8, 4, 4, 0, 0, 0]])
        row, = pump_windows(trace, [(3, 9)], 4, 4, [5, 6, 0, 7])
        self.assertEqual(row['submitted'], 3)
        with self.assertRaises(ValueError):
            pump_windows(trace, [(3, 9)], 4, 4, [5, 0, 0, 7])

    def test_held_tail_before_wakeup_and_rejection_of_incomplete_data(self):
        trace = np.array([[0, 10, 20, 720, 0, 0, 0, 1],
                          [1000, 1040, 1050, 720, 90, 90, 90, 1],
                          [7000, 7050, 7150, 900, 200, 0, 0, 1],
                          [8000, 8050, 8100, 900, 900, 0, 0, 0]])
        row, = pump_windows(trace, [(720, 42)], 900, 720)
        self.assertEqual(pump_summary(trace), dict(positions=1, heldPositions=1, maxBetweenUs=5950))
        self.assertEqual((row['maxHeld'], row['maxBetweenUs'], row['nextCredit']), (90, 5950, 110))
        for invalid, pos in [(trace[:-1], 720), (trace, 721), (trace[::-1], 720)]:
            with self.assertRaises(ValueError):
                pump_windows(invalid, [(pos, 42)], 900, 720)
