import json
import unittest

from mobile_acceptance import CASES, PCM, READER, collect, device_info


class MobileAcceptanceTest(unittest.TestCase):
    def test_only_explicit_simulation_and_exact_mobile_target(self):
        device = dict(id="device-1", name="phone", sdk="API 37", emulator=True,
                      targetPlatform="android-arm64", isSupported=True)
        with self.assertRaises(ValueError):
            device_info([device], "device-1", False)
        self.assertTrue(device_info([device], "device-1", True)["emulator"])
        with self.assertRaises(ValueError):
            device_info([device], "device", True)
        with self.assertRaises(ValueError):
            device_info([dict(device, targetPlatform="darwin")], "device-1", True)

    def test_partial_or_duplicate_output_must_not_pass(self):
        lines = [f"{tag} {json.dumps(dict.fromkeys(fields, 0))}"
                 for tag, fields in READER.items()]
        lines += ["APP_REPLAY elapsedMs=8000 mp3Bytes=93312",
                  "APP_READER sentences=4 elapsedMs=9385"]
        for case in CASES:
            row = dict.fromkeys(PCM, 0)
            if case == "cancel":
                row = dict(released=8, replay=True, rssBytes=100)
            lines.append("I/flutter (123): FLOW_ADAPTIVE " + json.dumps(dict(row, case=case)))
        self.assertEqual(collect(lines)[1:], ([], []))
        for invalid in [lines[:-1], lines + lines[:1], lines + ["READER_NAV {"],
                        ["READER_CONTROLS {}"] + lines[1:]]:
            self.assertTrue(collect(invalid)[1])

    def test_buffering_requires_review_even_when_all_requests_complete(self):
        for field in ("boundary", "rebuffer"):
            row = dict(dict.fromkeys(PCM, 0), case="24ms", completed=24, firstPlayingUs=10)
            row[field] = 1
            self.assertTrue(collect(["FLOW_ADAPTIVE " + json.dumps(row)])[2])
