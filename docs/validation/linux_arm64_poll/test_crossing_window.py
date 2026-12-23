import unittest

from crossing_window import parse_window, summarize


FIRST = '100,110,48000,0,0,48000,8783'
WAIT = '120,130,48000,0,0,-1,-1'
DRAIN = '140,150,50688,0,50688,48000,8783'
LATE = f'CROSS 0 55296 2304 3 160 175 0 {FIRST} {WAIT} {DRAIN}'
MERGED = f'CROSS 0 55296 3840 1 120 125 0 {FIRST}'


class CrossingWindowTest(unittest.TestCase):
    def test_final_return_after_stalled_poll(self):
        row = parse_window(LATE)
        self.assertEqual(row['remainingFrames'], 672)
        self.assertEqual(row['empty'], dict(poll=2, afterCrossUs=40,
                                             beforePoll=False, beforeSubmitUs=10))
        self.assertEqual((row['submitUs'], row['writeUs']), (50, 15))
        before = parse_window(LATE.replace('50688,0,50688', '50688,50688,50688'))
        self.assertTrue(before['empty']['beforePoll'])
        self.assertIsNone(parse_window(MERGED)['empty'])

    def test_already_drained_at_crossing(self):
        row = parse_window(MERGED.replace(FIRST, '100,110,50688,0,50688,-1,-1'))
        self.assertEqual(row['remainingFrames'], 0)
        self.assertEqual(row['empty']['poll'], 0)

    def test_incomplete_or_contradictory_window(self):
        for bad in [LATE.replace('175 0 ', '175 1 '), LATE.rsplit(' ', 1)[0],
                    LATE.replace('120,130', '109,130'), LATE.replace('160 175', '149 175'),
                    LATE.replace('50688,0,50688', '50688,0,0'),
                    LATE.replace(WAIT, '120,130,47996,0,0,-1,-1')]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                parse_window(bad)

    def test_pairing_preserves_failed_waveforms(self):
        log = '\n'.join(
            f'{window}\nAll tests passed!\n'
            f'secondDelayMs={delay} group=0 joinFrames={gap} insideFrames=0'
            for window, delay, gap in [(LATE, 0, 300), (MERGED, 14, 0)])
        rows = summarize(log, groups=1)
        self.assertEqual(rows[0]['joinFrames'], 300)
        self.assertIsNone(rows[1]['empty'])
        for bad in [log.replace('group=0', 'group=1'), log.replace(LATE, ''),
                    log.replace('CROSS 0', 'CROSS 1'),
                    log.replace('All tests passed!', ''), log + '\n' + LATE]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                summarize(bad, groups=1)
