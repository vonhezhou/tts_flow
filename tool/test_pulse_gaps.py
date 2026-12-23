import struct
import unittest

from check_pulse_route import check_three_route, group_gaps, monitor_gaps, short_gaps, tail_report


class MonitorGapsTest(unittest.TestCase):
    def test_codec_trace_requires_full_device_and_source_credit(self):
        from check_pulse_codecs import inspect_trace
        result = dict(capacityUs=20000, source=160, target=147, gaps=[])
        rows = [['W', 0, 1, 147, 0] + [0]*7 + [-1] + [0]*5 + [160],
                ['C', 5, 6, 147, 147] + [0]*7 + [-1] + [0]*5 + [160]]
        self.assertEqual(inspect_trace(rows, result, False)['peakScheduled'], 160)
        with self.assertRaisesRegex(ValueError, 'replies'):
            inspect_trace(rows, result, True)
        for column in (4, 18):
            damaged = [row.copy() for row in rows]
            damaged[-1][column] -= 1
            with self.assertRaisesRegex(ValueError, 'credit'):
                inspect_trace(damaged, result, False)
        with self.assertRaisesRegex(ValueError, 'scheduled'):
            inspect_trace(rows, dict(result, capacityUs=1000), False)

    def test_three_route_rejects_leaks_and_changed_recovery(self):
        old = b''.join(struct.pack('<hh', i, 1) for i in range(1, 241))
        new = b''.join(struct.pack('<hh', i, n) for n in (4, 5, 6) for i in range(1, 1153))
        silence = bytes(12)
        for switch in (False, True):
            def check(prefix=old, recovered=new, inactive=silence, cancel=False):
                a, b = (inactive, recovered) if switch else (recovered, inactive)
                return check_three_route(silence+prefix+silence+a, silence+b, switch_default=switch, cancel=cancel)
            self.assertEqual(check()['originalFrames'], 240)
            self.assertEqual(check(recovered=new[4608:], cancel=True)['recoveredFrames'], 2304)
            with self.assertRaises(ValueError):
                check(cancel=True)
            for args in [dict(inactive=old), dict(prefix=old[4:]), dict(prefix=old+old[:4]),
                         dict(recovered=old+new), dict(recovered=new[4:]), dict(recovered=new+new[-4:]),
                         dict(recovered=new[:4608]+silence+new[4608:])]:
                with self.assertRaises(ValueError):
                    check(**args)

    def test_route_conversion_compares_complete_interleaved_frames(self):
        old = struct.pack('<hh', 1, 1)
        for channels in (1, 2):
            width = channels*2
            silence = bytes(width)
            ref = b''.join(struct.pack('<hh', i, 0)[:width] for i in (256, 4, 6, 7))

            def check(signal):
                return check_three_route(old, signal, switch_default=True, rate=44100,
                                         channels=channels, direct=silence+ref)

            self.assertEqual(check(ref+silence)['recoveredFrames'], 4)
            for raw in (ref[width:], ref + ref[-width:], ref[:-1], silence,
                        ref[:width]+silence+ref[width:], ref[:-1]+b'\1'):
                with self.assertRaises(ValueError):
                    check(raw)

    def test_padded_controls_must_match_each_other_and_the_unpadded_prefix(self):
        original = struct.pack('<hh', 2, 5)
        padded = original + struct.pack('<hh', 1, -32768)
        self.assertEqual(tail_report(original, padded, padded+bytes(8), 2),
                         dict(extraActiveFrames=1, extraPeak=32768))
        for short, long in [(original, padded), (padded[4:], padded[4:])]:
            with self.assertRaises(ValueError):
                tail_report(original, short, long, 2)

    def test_short_request_sequence(self):
        a, b = [b''.join(struct.pack('<hh', i, n) for i in range(1, 1153)) for n in (1, 2)]
        self.assertEqual(short_gaps(bytes(4) + a + b + bytes(8), 2), {})
        self.assertEqual(short_gaps(a + bytes(12) + b, 2), {1: 3})
        for raw in (a + a, a[4:] + b, b + a, a + b[:4] + b):
            with self.assertRaises(ValueError):
                short_gaps(raw, 2)

    def test_separates_join_from_delayed_chunk_even_with_silent_first_frames(self):
        parts = [bytes(4) + bytes([value]) * 8 for value in (1, 2, 3)]
        for join, inside in [(0, 0), (330, 0), (0, 336), (2, 1)]:
            raw = (bytes(8) + parts[0] + bytes(join * 4) + parts[1]
                   + bytes(inside * 4) + parts[2] + bytes(12))
            self.assertEqual(monitor_gaps(raw, parts), [join, inside])

    def test_group_pause_is_excluded_but_still_checked(self):
        a, b, c = bytes([1]) * 50688, bytes([2]) * 2304, bytes([3]) * 2304
        ref = a + b + c
        first = a + bytes(12) + b + c
        last = a + b + bytes(8) + c
        self.assertEqual(group_gaps(ref, first + bytes(80) + last, 2), [(3, 0), (0, 2)])
        with self.assertRaises(ValueError):
            group_gaps(ref, first + bytes([1]) * 4 + last, 2)
        with self.assertRaises(ValueError):
            group_gaps(ref, first, 2)

    def test_rejects_damage_instead_of_counting_it_as_silence(self):
        a, b, c = (bytes([value]) * 8 for value in (1, 2, 3))
        for raw in [a + b[4:] + c, a + b + b[:4] + c, a + b + bytes(2) + c,
                    a + b + bytes([0, 1, 0, 0]) + c, a + c + b, a + b + c + a]:
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                monitor_gaps(raw, [a, b, c])
