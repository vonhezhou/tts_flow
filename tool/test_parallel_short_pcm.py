import json
import unittest

from parallel_short_pcm import overlap_ms, summarize


class ParallelShortTest(unittest.TestCase):
    def test_reject_partial_runs_and_keep_silence_despite_successful_events(self):
        lines = [json.dumps(dict(completed=i, elapsedMs=i*24, maxRssBytes=123))
                 for i in range(20, 2401, 20)]
        lines += ['All tests passed!',
                  json.dumps(dict(startNs=0, stopNs=58000000000, userUs=1, systemUs=1)),
                  json.dumps(dict(seams=2399, gapsAfter={'4': 7}))]
        self.assertEqual(summarize('\n'.join(lines))['gapsAfter'], {'4': 7})
        for i in (42, -3, -2, -1):
            partial = lines.copy()
            partial.pop(i)
            with self.subTest(missing=i), self.assertRaises(ValueError):
                summarize('\n'.join(partial))

    def test_exclude_non_playback_time_from_overlap(self):
        a = dict(startNs=0, stopNs=60000000000, elapsedMs=57600)
        self.assertEqual(overlap_ms([a, a]), 55200)
        b = dict(startNs=56000000000, stopNs=116000000000, elapsedMs=57600)
        with self.assertRaises(ValueError):
            overlap_ms([a, b])
