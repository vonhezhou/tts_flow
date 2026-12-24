import json
import unittest

from check_short_pcm_node import check, correlate_render, delayed_write, slot_timing, timer_activity


class ShortNodeTest(unittest.TestCase):
    def group(self, host):
        return ['PCM_TIMING buffering 0 1 2 0 0',
                'PCM_TIMING buffering 12000 3 5 1 2',
                'PCM_RESUME 3 0', 'PCM_TAP full 1',
                f'PCM_NODE 0 {host} 576 0:0:576']

    def test_buffering_and_node_continuity_are_independent(self):
        def trace(phase, *, request=1):
            phases = dict(startup=0, boundary=0, rebuffer=0)
            rows = []
            if phase:
                phases[phase] += 1
                rows.append('FLOW_BUFFER ' + json.dumps(dict(
                    slots=2, request=request, completed=0, positionUs=0, phase=phase)))
            rows.append('FLOW_SHORT ' + json.dumps(dict(
                slots=2, ms=12, completed=1, depths=[0, 1, 0, 0],
                bufferingSnapshots=len(rows), bufferingByPhase=phases)))
            return rows + self.group(1000)

        for phase in [None, 'startup', 'boundary', 'rebuffer']:
            result = check(trace(phase), 2)
            self.assertTrue(result['continuous'])
            self.assertEqual(result['playbackBuffering'], int(phase in ('boundary', 'rebuffer')))
        with self.assertRaisesRegex(ValueError, 'Invalid buffering phase'):
            check(trace('startup', request=2), 2)
        lines = trace('startup')
        lines[0] = lines[0].replace('startup', 'boundary')
        with self.assertRaisesRegex(ValueError, 'Incomplete buffering phases'):
            check(lines, 2)
        lines = trace(None)
        lines[-1] = 'PCM_NODE 0 1000 577 0:0:288 289:288:288'
        self.assertFalse(check(lines, 2)['continuous'])

    def test_reopen_is_not_continuous_even_if_both_taps_match(self):
        lines = ['FLOW_BUFFER {"slots":2}',
                 'FLOW_SHORT {"slots":2,"bufferingSnapshots":1,"ms":12,'
                 '"completed":2,"depths":[0,1,1,0]}']
        report = check(lines + self.group(1000) + self.group(15000), 2)
        self.assertFalse(report['continuous'])
        self.assertEqual(report['restartIntervalsUs'], [2000])
        with self.assertRaisesRegex(ValueError, 'Missing PCM generations'):
            check(lines + self.group(1000), 2)

    def test_missing_tap_rejected_even_if_tagged_audio_is_complete(self):
        lines = ['FLOW_BUFFER {"slots":3}',
                 'FLOW_SHORT {"slots":3,"bufferingSnapshots":1,"ms":12,'
                 '"completed":1,"depths":[0,1,0,0]}'] + self.group(1000)
        self.assertTrue(check(lines, 3)['continuous'])
        with self.assertRaisesRegex(ValueError, 'pause policy'):
            check(lines, 3, pause_mode=4)
        lines[-2] = 'PCM_TAP full 2'
        with self.assertRaisesRegex(ValueError, 'Missing tap buffers'):
            check(lines, 3)

    def test_gap_uses_write_completing_the_first_frame_after_the_boundary(self):
        lines = ['PCM_RAW 1153 1153 1 2 5', 'PCM_RAW 2304 1151 11 12 19',
                 'PCM_RENDER 0 576 3 10 11 12', 'PCM_SUBMIT 0 4',
                 'PCM_RENDER 576 576 14 31 32 33', 'PCM_SUBMIT 576 16',
                 'PCM_DELAY pcm 2 4', 'PCM_TIMING playing 0 3 4 3 5',
                 'PCM_TIMING playing 12000 13 14 12 5']
        gap = {'frame': 576, 'zeros': 20}
        report = correlate_render(lines, 24000, [gap], request_frames=1152)
        self.assertEqual(report['joins']['within']['zerosAfterCallback'], 1)
        self.assertEqual(report['joins']['boundary']['total'], 0)
        self.assertEqual(gap['handoff']['previousAdmittedToAckUs'], 2)
        self.assertEqual(gap['handoff']['previousEnteredToAckUs'], 3)
        self.assertEqual(gap['handoff']['previousAckToReceiveUs'], 6)
        self.assertEqual(gap['handoff']['receivedUs'], 1)
        self.assertEqual(gap['handoff']['submittedUs'], 6)
        self.assertEqual(gap['handoff']['timerGapsUs'], [['pcm', -8, -6]])
        with self.assertRaisesRegex(ValueError, 'Invalid PCM write'):
            correlate_render(lines[1:], 24000, [], request_frames=576)
        with self.assertRaisesRegex(ValueError, 'Incomplete write or submit'):
            correlate_render(lines[:5], 24000, [], request_frames=576)

    def test_overlapping_timers_exclude_endpoints_and_keep_render_activity(self):
        delays = [('main', 1, 60000), ('pcm', 10000, 65000),
                  ('main', 70000, 100000), ('pcm', 70000, 100000),
                  ('main', 120000, 200000), ('pcm', 120000, 200000)]
        writes = {2: (10000, 60000, 70000)}
        render = {0: (9000, 40000, 60000, 61000), 1: (65000, 105000, 106000, 107000)}
        report = timer_activity([], delays, writes, render, {0: 10000})
        self.assertEqual((report['overlaps'], report['withActivity']), (2, 1))
        self.assertEqual(report['longest']['counts'], {'main': 0, 'pcm': 0, 'render': 1})
        self.assertEqual(report['longest']['noRecordUs'], 30000)

    def test_delay_must_start_on_a_request_and_hold_the_ack(self):
        writes = {1152: (1, 2, 4), 2149: (5, 6, 66010), 2304: (66020, 66021, 144000)}
        self.assertEqual(delayed_write(['PCM_RAW_DELAY 2149 10'], writes, 576),
                         dict(request=2, bytes=997, waitUs=66000, nextReceiveUs=10))
        for mark in ['PCM_RAW_DELAY 2149 11', 'PCM_RAW_DELAY 2304 66022']:
            with self.assertRaisesRegex(ValueError, 'Invalid delayed write'):
                delayed_write([mark], writes, 576)

    def test_slot_release_uses_the_boundary_for_the_selected_capacity(self):
        lines = ['PCM_RENDER 0 576 1 10 11 21', 'PCM_SLOT_DELAY 576 11 17',
                 'PCM_TIMING playing 12000 20 23 1 2', 'PCM_RENDER 576 576 3 25 26 27',
                 'PCM_RENDER 1152 576 4 35 36 37', 'PCM_RAW 3456 1152 28 29 30',
                 'PCM_RAW 4608 1152 32 33 34', 'PCM_RENDER 1728 576 35 45 46 55']
        two, = slot_timing(lines, 2, 576, [{'frame': 1152, 'zeros': 2}])
        three, = slot_timing(lines, 3, 576, [])
        self.assertEqual((two['request'], two['receiveMarginUs'], two['zeros']), (3, -3, 2))
        self.assertEqual((three['request'], three['receiveMarginUs']), (4, 3))
        self.assertEqual(three['mainToReceiveUs'], 9)
        tail = slot_timing(lines + ['PCM_SLOT_DELAY 2304 46 49'], 3, 576, [])[-1]
        self.assertEqual(tail, dict(boundary=4, injectedUs=3, request=None))
        with self.assertRaisesRegex(ValueError, 'outside rendering'):
            slot_timing(lines + ['PCM_SLOT_DELAY 1152 26 28'], 3, 576, [])
