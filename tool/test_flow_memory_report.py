import json
import math
from pathlib import Path
import struct
import tempfile
import unittest

from flow_memory_report import report
from check_pulse_route import check_soak_wave


class FlowMemoryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.events = [dict(completed=n, pid=14, elapsedMs=n*300, rssBytes=2097152)
                       for n in range(20, 401, 20)]
        self.rows = [f'{s//60}:{s%60} 0:01.2 2048 1048576' for s in range(7, 120, 10)]

    def read(self, rows, events, end='All tests passed!', count=400):
        lines = ['Shell: ' + json.dumps(e) for e in events]
        (self.root / 'flutter.log').write_text('\n'.join([*lines, end]))
        (self.root / 'usage.txt').write_text('\n'.join(rows))
        return report(self.root, count)

    def test_mixed_wave_must_cover_all_requests_and_both_channels(self):
        events = [dict(e, mixed=True, elapsedMs=e['completed']*384) for e in self.events[:18]]
        path = self.root / 'wave.json'
        signal = dict(start=123, frames=360*18432, covered=360*18432, first=None,
                      passed=True, different=[0, 0], maxError=[1, 1])
        rows = [*self.rows, '2:07 0:01.2 2048 1048576']
        path.write_text(json.dumps(signal))
        result = self.read(rows, events, count=360)
        self.assertEqual(result['requestsPerFormat'], 120)
        self.assertEqual(len(result['windows']), 1)
        for update in (dict(covered=360*18432-1), dict(maxError=[1, 2]),
                       dict(frames=360*14400), dict(different=[0, 1])):
            path.write_text(json.dumps(dict(signal, **update)))
            with self.assertRaisesRegex(ValueError, 'mixed capture'):
                self.read(rows, events, count=360)

    def test_missing_resource_samples(self):
        window = self.read(self.rows, self.events)['windows'][0]
        self.assertEqual(window['medianFootprintMiB'], 1)
        self.assertEqual(window['medianRssMiB'], 2)
        for rows in (self.rows[1:], self.rows[:-2], self.rows[:3]+self.rows[4:],
                     [*self.rows[:-1], '1:57 0:01.2 2048 0']):
            with self.assertRaisesRegex(ValueError, 'sampling'):
                self.read(rows, self.events)

    def test_wave_keeps_one_origin_across_requests(self):
        path = self.root / 'audio.raw'
        cycle = b''.join(struct.pack('<h', round(16384*math.sin(11*math.pi*i/600)))*2
                         for i in range(1200))
        segment = cycle*12
        path.write_bytes(bytes(57600)+segment*2+bytes(12))
        self.assertEqual(check_soak_wave(path, 2)['frames'], 28800)
        for raw in (segment+bytes(4)+segment, segment[:-4]+segment,
                    segment*2+cycle, segment+segment[:-4]):
            path.write_bytes(raw)
            with self.assertRaises(ValueError):
                check_soak_wave(path, 2)

    def test_reject_partial_or_spliced_request_log(self):
        self.events[1]['mixed'] = True
        with self.assertRaisesRegex(ValueError, 'formats'):
            self.read(self.rows, self.events)
        del self.events[1]['mixed']
        with self.assertRaisesRegex(ValueError, 'playback'):
            self.read(self.rows, self.events, 'Some tests failed.')
        for events in (self.events[:-1], self.events[:5]+self.events[6:],
                       [*self.events[:-1], dict(self.events[-1], pid=15)]):
            with self.assertRaisesRegex(ValueError, 'playback'):
                self.read(self.rows, events)

    def test_vm_probe_distinguishes_resident_drop_and_rejects_gaps(self):
        for event in self.events:
            event['vmBytes'] = dict(footprint=100, resident=200, internal=100,
                                    external=100, compressed=0, compressedLifetime=0, reusable=0)
        self.events[-2]['vmBytes'].update(footprint=110, resident=210, internal=110)
        self.events[-1]['vmBytes'].update(footprint=115, resident=180, internal=90, external=90,
                                          compressed=25, compressedLifetime=25)
        vm = self.read(self.rows, self.events)['vm']
        self.assertEqual(vm['largestFootprintRise']['toRequest'], 380)
        step = vm['largestRiseWithResidentDrop']
        self.assertEqual(step['toRequest'], 400)
        self.assertEqual(step['deltaBytes']['resident'], -30)
        self.assertEqual(step['deltaBytes']['compressed'], 25)
        self.assertEqual(vm['withCompressedGrowth'], 1)
        self.assertEqual(vm['maxUnexplainedBytes'], 0)
        self.events[-1]['vmBytes']['footprint'] += 2
        self.assertEqual(self.read(self.rows, self.events)['vm']['maxUnexplainedBytes'], 2)
        self.events[-2]['vmBytes']['compressedLifetime'] = 30
        with self.assertRaisesRegex(ValueError, 'backwards'):
            self.read(self.rows, self.events)
        del self.events[-2]['vmBytes']
        with self.assertRaisesRegex(ValueError, 'Incomplete VM'):
            self.read(self.rows, self.events)
