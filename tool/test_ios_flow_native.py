import unittest

from ios_flow_native import CLASSES, heap_counts, report, timeline_intervals, timeline_step, verify, vm_summary


class NativeSamplesTest(unittest.TestCase):
    def test_exact_type_excludes_wrappers(self):
        data = """1 16 16.0 AVAudioSession ObjC AudioSession
        3 288 96.0 PlayerEvents Swift Runner.debug.dylib
        1 160 160.0 Swift._DictionaryStorage<Int, PlayerEvents> Swift libswiftCore
        20 3200 160.0 AVAudioPCMBuffer._impl (malloc) C AVFAudio"""
        counts = heap_counts(data)
        self.assertEqual(counts['PlayerEvents'], 3)
        self.assertEqual(counts['AVAudioPCMBuffer'], 0)
        with self.assertRaises(ValueError):
            heap_counts('')

    def test_zone_header_and_region_totals(self):
        text = """REGION TYPE PAGES
Malloc Small 1792 1391 699 0 0 0 0 34 see MALLOC ZONE table below
Stack 1775 46 44 0 0 0 0 25
Untagged 7346 5796 5786 10 0 0 0 290
TOTAL 28922816.13 40943.89 7281.16 10 0 2 0 3549
MALLOC ZONE PAGES
DefaultMallocZone_0x103 2095 1394 704 0 51265 9044K 2220K 20% 25
caulk::audio_buffer_resource_0x104 641 30 28 0 86 405K 43K 10% 2
TOTAL 2778 1463 769 0 54992 9567K 2737K 23% 49"""
        sample = vm_summary(text)
        self.assertEqual(sample['regions']['TOTAL']['dirtyPages'], 7281.16)
        self.assertEqual(sample['regions']['Untagged']['swappedPages'], 10)
        self.assertEqual(sample['zones']['caulk::audio_buffer_resource']['objects'], 86)
        with self.assertRaises(ValueError):
            vm_summary(text.replace('caulk::audio_buffer_resource', 'unknown'))

    def test_missing_or_retained_output(self):
        rows = [dict(pid=42, completed=n, native=dict.fromkeys(CLASSES, 1)) for n in (20, 40)]
        rows.append(dict(pid=42, completed='disposed', native=dict.fromkeys(CLASSES, 0)))
        rows[-1]['native']['AVAudioSession'] = 1
        verify(rows, 60)
        with self.assertRaises(ValueError):
            verify(rows[1:], 60)
        rows[-1]['native']['PcmOutput'] = 1
        with self.assertRaises(ValueError):
            verify(rows, 60)

    def test_swapped_pages_and_disposal_are_separate(self):
        rows = []
        for mark in (20, 40, 'disposed'):
            native = dict.fromkeys(CLASSES, int(mark != 'disposed'))
            native['AVAudioSession'] = 1
            region = dict(dirtyPages=4, swappedPages=3)
            zone = dict(dirtyPages=2, swappedPages=1, objects=20, allocated='18K')
            rows.append(dict(pid=42, completed=mark, pageBytes=16384, footprintBytes=200000,
                             native=native, regions=dict(Stack=region, Untagged=region, TOTAL=region),
                             zones=dict.fromkeys(['DefaultMallocZone', 'caulk::audio_buffer_resource',
                                                  'TOTAL'], zone)))
        result = report(rows, 60)
        self.assertEqual(result['samples'][0]['untaggedBytes'], 7*16384)
        self.assertEqual(result['samples'][0]['mallocBytes'], 3*16384)
        self.assertEqual(result['activeCounts']['PcmOutput'], [1])
        rows[-1]['pageBytes'] = 4096
        with self.assertRaises(ValueError):
            report(rows, 60)

    def test_timeline_requires_own_pid_and_readback(self):
        calls = []

        def query(method, **params):
            calls.append(method)
            return dict(pid=43, recordedStreams=['Dart'], recorderName='Ring')

        with self.assertRaisesRegex(ValueError, 'process differs'):
            timeline_step(query, 42, None, True)
        self.assertEqual(calls, ['getVM'])
        with self.assertRaisesRegex(ValueError, 'not applied'):
            timeline_step(query, 43, None, True)

    def test_switch_after_snapshot_and_require_continuity(self):
        flags = ['Dart', 'Embedder']

        def sample(mark, count, before, after):
            return dict(completed=mark, zones={'TOTAL': dict(objects=count)}, footprintBytes=10000,
                        timeline=dict(recorder='Ring', before=before, after=after))

        rows = [sample(20, 5, flags, flags), sample(1600, 16000, flags, []),
                sample(2400, 16001, [], []), sample(3200, 16002, [], flags)]
        enabled, disabled = timeline_intervals(rows, 9600)
        self.assertTrue(enabled['enabled'])
        self.assertFalse(disabled['enabled'])
        self.assertEqual(disabled['mallocObjectDelta'], 2)
        rows[2]['timeline']['before'] = flags
        with self.assertRaises(ValueError):
            timeline_intervals(rows, 9600)
