import unittest

from align_mimo_mp3 import align


class AlignmentTest(unittest.TestCase):
    def test_distinguishes_padding_from_content_with_rounding(self):
        start, _, error = align([500, -300, 50, 800], [40, 50, 501, -300, 50, 800, 10])
        self.assertEqual((start, error), (2, 1))

    def test_rejects_missing_frame_even_with_matching_prefix(self):
        with self.assertRaises(ValueError):
            align([500, -300, 50, 800], [500, -300, 800, 0, 0])

    def test_rejects_isolated_sample_damage_despite_high_correlation(self):
        with self.assertRaises(ValueError):
            align([32767, 200, 0], [32767, 202, 0])

    def test_rejects_silence_and_ambiguous_repetition(self):
        for reference in ([0, 0], [1, -1]):
            with self.assertRaises(ValueError):
                align(reference, [1, -1, 1, -1])


if __name__ == "__main__":
    unittest.main()
