import unittest

from parallel_mixed import common_ms


class MixedOverlapTest(unittest.TestCase):
    def test_overlap_excludes_setup_and_cleanup_for_every_client(self):
        runs = [dict(pid=i, startNs=i*1000000000, stopNs=(i+12)*1000000000,
                     elapsedMs=10000) for i in range(3)]
        self.assertEqual(common_ms(runs), 6000)
        for change in (dict(pid=0), dict(elapsedMs=12001), dict(elapsedMs=3000)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                common_ms([*runs[:2], dict(runs[2], **change)])
