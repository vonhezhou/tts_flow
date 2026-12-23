import copy
import unittest

from check_apple_mp3_range import stream_range


class StreamRangeTest(unittest.TestCase):
    def setUp(self):
        self.info = {
            "leading": 0, "trailing": 0, "bytes": 504, "count": 2, "offset": 0,
            "table": {"leading": 50, "valid": 1000, "trailing": 102},
        }
        self.report = dict(first=copy.deepcopy(self.info), end=self.info, contiguous=True,
                           sizes=[192, 336, 168], firstByte=0, frames=1728, packets=3)

    def test_accounts_for_actual_header_delivery(self):
        self.assertEqual(stream_range(self.report, 696, 1728), slice(626, 1626))
        self.report.update(firstByte=192, sizes=[336, 168], frames=1152, packets=2)
        self.report["first"]["offset"] = self.info["offset"] = 192
        self.assertEqual(stream_range(self.report, 696, 1152), slice(50, 1050))

    def test_missing_or_contradictory_properties_preserve_all_pcm(self):
        for change in ({"table": {"status": 1}}, {"leading": 10}, {"offset": 192},
                       {"count": 3}, {"bytes": 0}, {"table": dict(valid=1200, leading=1, trailing=1)}):
            with self.subTest(change=change):
                info = dict(self.info, **change)
                self.assertIsNone(stream_range(dict(self.report, first=info, end=info), 696, 1728))
        self.info["table"]["leading"] += 1
        self.info["table"]["trailing"] -= 1
        self.assertIsNone(stream_range(self.report, 696, 1728))

    def test_rejects_truncation_concatenation_and_packet_substitution(self):
        for length in (695, 1392):
            self.assertIsNone(stream_range(self.report, length, 1728))
        self.assertIsNone(stream_range(self.report, 696, 1727))
        for change in (dict(contiguous=False), dict(sizes=[191, 337, 168]),
                       dict(sizes=[192, 504]), dict(sizes=[192, 336, 167])):
            self.assertIsNone(stream_range(dict(self.report, **change), 696, 1728))
