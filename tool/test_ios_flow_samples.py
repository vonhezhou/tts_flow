import json
import unittest

from ios_flow_samples import report


def playback():
    lines = []
    for count in (20, 40, 60):
        event = dict(completed=count, elapsedMs=count*384, pid=12, rssBytes=1000,
                     states=dict(completed=count), bufferingSnapshots=0)
        lines.extend(['FLOW_SAMPLE ' + json.dumps(event), f'FOOTPRINT {count} {count+100}'])
    return lines + ['00:23 +1: All tests passed!']


class IosFlowSamplesTest(unittest.TestCase):
    def test_pairs_footprint_with_progress(self):
        result = report(playback(), 60)
        self.assertEqual(result['samples'], 3)
        self.assertEqual(result['peakFootprintBytes'], 160)

    def test_missing_or_misaligned_samples(self):
        for index in range(len(playback())):
            with self.subTest(index=index), self.assertRaises(ValueError):
                lines = playback()
                del lines[index]
                report(lines, 60)
        lines = playback()
        lines[3] = 'FOOTPRINT 20 140'
        with self.assertRaises(ValueError):
            report(lines, 60)

    def test_invalid_intermediate_state(self):
        for change in (dict(pid=13), dict(bufferingSnapshots=1), dict(states=dict(completed=39)),
                       dict(elapsedMs=7000)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                lines = playback()
                event = json.loads(lines[2].split(' ', 1)[1])
                lines[2] = 'FLOW_SAMPLE ' + json.dumps({**event, **change})
                report(lines, 60)
