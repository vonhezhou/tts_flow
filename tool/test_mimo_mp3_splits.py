import unittest

from check_mimo_mp3_splits import candidate, source_position


class CandidateTest(unittest.TestCase):
    def test_same_audio_with_or_without_leading_packet(self):
        packets = [{"pos": "192", "size": "336"}, {"pos": "528", "size": "168"}]
        pcm = list(range(1152))
        for prefix in ([], [192]):
            result = candidate([-1] * (576 * len(prefix)) + pcm,
                               0 if prefix else 192, prefix + [336, 168],
                               576, 100, packets)
            self.assertEqual(result, pcm[47:523])

    def test_unverified_header_size_is_not_a_trim_instruction(self):
        with self.assertRaises(ValueError):
            candidate([0] * 1728, 0, [64, 336, 168], 576, 100,
                      [{"pos": "64", "size": "336"}, {"pos": "400", "size": "168"}])

    def test_source_check_detects_a_delayed_but_complete_signal(self):
        offset, score = source_position([80, -90, 20], [0, 0, 81, -90, 20])
        self.assertEqual(offset, 2)
        self.assertGreater(score, 0.99)

    def test_unknown_layout_or_incomplete_metadata_cannot_authorize_a_cut(self):
        packets = [{"pos": "192", "size": "336"}, {"pos": "528", "size": "168"}]
        for sizes, skip, discard in [
            ([336, 168], 0, 100), ([336, 168], 576, 0), ([336, 168], 1105, 47),
            ([168, 336], 576, 100), ([336], 576, 100),
        ]:
            with self.assertRaises(ValueError):
                candidate([0] * 1152, 192, sizes, skip, discard, packets)
