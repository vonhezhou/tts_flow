import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

from linux_mixed import (
    COUNT, FRAMES, app_delivery, capture_mixed, check_progress, completion_overlap,
    credit_crossings, delivery_report, first_completion, gap_summary, long_intervals,
    pump_report, reply_cpu, server_ticks, write_intervals,
)


class LinuxMixedTest(unittest.TestCase):
    def test_credit_only_after_enough_taken_and_equal_clock_range(self):
        from linux_mixed import handoff_credits
        from linux_wake import queue_samples
        events = np.zeros((4, 18), dtype=np.int64)
        events[:, 4] = [0, 49, 53, 100]
        events[:, 17] = [1, 9, 16, 22]
        rows = [[300, 20, 25]]
        credits = handoff_credits(events, rows, 250)
        self.assertEqual(credits, [[50, 16, 53]])
        lines = ['Q 1 400 0', 'D 8 98 0', 'D 11 110 0', 'Q 20 600 0',
                 'D 20 140 0', 'Q 27 800 0', 'D 40 800 0']
        data = queue_samples(lines, 400, rows, credits)[2]['handoffs']['first']
        self.assertEqual((data['takeToCreditUs'], data['creditToAcceptUs']), (5, 4))
        self.assertEqual((data['acceptMin'], data['acceptMax'], data['atReceipt']), (145, 245, 230))
        with self.assertRaises(ValueError):
            queue_samples(lines, 400, rows, [[50, 10, 53]])
        with self.assertRaises(ValueError):
            handoff_credits(events, rows, 200)

    def test_handoff_uses_queue_before_packet_with_first_new_frame(self):
        from linux_wake import queue_samples
        lines = ['Q 10 600 0', 'D 15 100 0', 'Q 20 1000 0',
                 'D 20 1000 0', 'Q 30 1600 0', 'D 40 1600 0']
        rows = [[300, 12, 18], [520, 22, 29]]
        data = queue_samples(lines, 800, rows)[2]['handoffs']
        self.assertEqual(data['first'], dict(blockEnd=300, deliveryUs=6, toQueueUs=2,
                                             beforeFrames=250, mergedFrames=0))
        self.assertEqual((data['empty'], data['below5ms']), (1, 1))
        self.assertEqual(data['lowest']['mergedFrames'], 20)
        for bad in [[[300, 18, 21]], [[300, 19, 18]], [[800, 1, 2]], rows[::-1]]:
            with self.assertRaises(ValueError):
                queue_samples(lines, 800, bad)

    def test_handoff_clock_starts_at_acceptance_and_skips_prefetched_block(self):
        ends = np.array([FRAMES, FRAMES+100, FRAMES*2, FRAMES*2+200, FRAMES*3])
        blocks = np.column_stack((ends, [1, 20, 45, 60, 89], [10, 40, 50, 80, 99]))
        app = np.column_stack(([1, 2, 2, 3, 3], np.diff(ends, prepend=0)*2,
                               [0, 0, 41, 0, 81], [0, 2, 42, 46, 85], [1, 19, 43, 59, 86]))
        report = {}
        with patch('linux_mixed.COUNT', 3):
            app_delivery(blocks, app, [], report=report, track_handoffs=True)
            self.assertEqual(report['handoffs'], [[FRAMES+100, 40, 45], [FRAMES*2+200, 80, 89]])
            with self.assertRaises(ValueError):
                app_delivery(blocks[:-1], app[:-1], [], report={}, track_handoffs=True)

    def test_fast_successor_delivery_is_kept_outside_slowest_five(self):
        ends = np.array([FRAMES, *range(FRAMES+1, FRAMES+9)])
        received = np.array([1, 10, 12, 100, 200, 300, 400, 500, 600])
        blocks = np.column_stack((ends, received, received))
        app = np.column_stack(([1]+[2]*8, np.diff(ends, prepend=0)*2,
                               [0, 0, *received[1:-1]], received, received))
        report = {}
        slow = app_delivery(blocks, app, [], report=report)
        self.assertEqual(report['firstSuccessorDelivery']['ackToCallbackUs'], 2)
        self.assertNotIn(report['firstSuccessorDelivery'], slow)

    def test_first_completion_can_straddle_reply_but_must_precede_checks(self):
        reply = dict(sentUs=100)
        times = [150, 160, 180]
        marks = [80, 90, 110, 115, 125, 135]
        self.assertEqual(first_completion(marks, times, reply), [-20, -10, 10, 15, 25, 35])
        for i, value in [(0, 0), (2, 119), (5, 151)]:
            with self.assertRaises(ValueError):
                first_completion(marks[:i]+[value]+marks[i+1:], times, reply)

    def test_completion_clips_check_and_enqueue_to_reply_interval(self):
        times = np.arange(COUNT*3).reshape(-1, 3)*100
        self.assertEqual(completion_overlap(times, 40, 170), dict(checkUs=60, enqueueUs=70))
        self.assertEqual(completion_overlap(times, 210, 250), dict(checkUs=0, enqueueUs=0))
        times[1, 0] = 190
        with self.assertRaises(ValueError):
            completion_overlap(times, 0, 220)

    def test_reply_clock_bounds_exclude_probe_cost_and_reject_unpaired_threads(self):
        app = np.array([[1, 1440, 0, 2, 3, 7, 10020, 7020, 10024]])
        reply = np.array([[7, 10, 20, 20]])
        self.assertEqual(reply_cpu(app, reply), [
            dict(waitUs=10000, cpuMinUs=6984, cpuMaxUs=7001, sampleSpanUs=14)])
        for col, value in [(0, 8), (2, -1), (2, 7030), (3, 10030)]:
            bad = reply.copy()
            bad[0, col] = value
            with self.assertRaises(ValueError):
                reply_cpu(app, bad)

    def test_crossing_uses_first_credit_and_waits_through_idle_pumps(self):
        trace = np.array([[0, 1, 2, FRAMES+99, FRAMES-1],
                          [10, 11, 14, FRAMES+100, FRAMES+2],
                          [6014, 6015, 6016, FRAMES+100, FRAMES+2],
                          [6210, 6211, 6214, FRAMES+200, FRAMES+102],
                          [9000, 9001, 9003, FRAMES*2-1, FRAMES*3//2],
                          [9010, 9011, 9014, FRAMES*2, FRAMES*2]])
        data = credit_crossings(trace, 2*FRAMES)
        self.assertEqual(data['boundary']['between']['over5ms'], 1)
        self.assertEqual(data['boundary']['nextWrite']['maxUs'], 6200)
        self.assertEqual(data['boundary']['worst']['pumps'], 2)
        self.assertEqual(data['middle']['nextWrite']['maxUs'], 11)
        with self.assertRaises(ValueError):
            credit_crossings(trace[:-1], 2*FRAMES)

    def test_server_cpu_excludes_children_and_handles_parentheses_in_process_name(self):
        stat = '121 (server) worker) S 1 2 3 4 5 6 7 8 9 10 31 47 98 125'
        self.assertEqual(server_ticks(stat), 78)

    def test_onset_once_after_monitor_leading_silence_with_and_without_recording(self):
        refs = np.full((3, FRAMES), 500, dtype=np.int16)
        refs[:, :12] = 0

        def recorder(out, timeline, play):
            timeline.add(np.zeros((500, 2), dtype=np.int32))
            self.assertFalse(onsets)
            for ref in refs:
                timeline.add(np.repeat(ref[:, None], 2, axis=1).astype(np.int32))
            return timeline.report()

        with tempfile.TemporaryDirectory() as tmp, patch('pulse_signal.capture_timeline', recorder):
            for dest in ('', tmp):
                onsets = []
                with patch.dict(os.environ, TTS_FLOW_SOAK_RESULTS=dest):
                    wave = capture_mixed(Path(tmp), 3, None, refs=refs,
                                         on_start=lambda: onsets.append(True))
                self.assertTrue(wave['passed'])
                self.assertEqual(wave['start'], 500)
                self.assertEqual(onsets, [True])
                self.assertFalse((Path(tmp)/'monitor.s16le').exists())

    def test_default_run_requires_unmodified_capacity_and_keeps_memory_history(self):
        events = [dict(completed=n, pid=42, mixed=True, rssBytes=1024+n,
                       startedUs=1000, elapsedMs=n*384) for n in range(20, COUNT+1, 20)]
        def read():
            return check_progress('\n'.join([*map(json.dumps, events), 'All tests passed!']), None)
        self.assertEqual(read()['rssSamples'][-1], [COUNT, COUNT*384, 1024+COUNT])
        for override in [dict(capacityMs=500), dict(watermarkMs=60), dict(startedUs=None)]:
            original = events[0]
            events[0] = dict(original, **override)
            with self.assertRaises(ValueError):
                read()
            events[0] = original

    def test_separate_watermark_needs_one_matching_request_clock(self):
        events = [dict(completed=n, pid=42, mixed=True, capacityMs=120, watermarkMs=15,
                       startedUs=12345, rssBytes=1000, elapsedMs=n*384)
                  for n in range(20, 181, 20)]

        def check():
            return check_progress('\n'.join([*map(json.dumps, events), 'All tests passed!']), 120, 15)

        self.assertEqual(check()['startedUs'], 12345)
        events[0]['formatOffset'] = 2
        with self.assertRaises(ValueError):
            check()
        del events[0]['formatOffset']
        events[-1]['startedUs'] += 1
        with self.assertRaises(ValueError):
            check()
        events[-1].update(startedUs=12345, watermarkMs=120)
        with self.assertRaises(ValueError):
            check()

    def test_pump_matches_unique_write_before_source_silence_and_checks_capacity(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'pump.bin'
            trace = np.array([[0, 5, 10, 720, 0, 0, 0, 0],
                              [16010, 16012, 16015, 900, 180, 0, 0, 1],
                              [21000, 21001, 21002, 900, 900, 0, 0, 0]], dtype=np.int64)
            trace.tofile(path)
            reference = np.ones(900)
            reference[720:723] = 0
            window, = pump_report(path, [(723, 48)], reference, 15)['windows']
            self.assertEqual((window['submitted'], window['maxBetweenUs']), (720, 16000))
            self.assertEqual(window['refills'][-1], dict(elapsedUs=16005, credit=180,
                                                         held=0, pending=True))
            with self.assertRaises(ValueError):
                pump_report(path, [], reference, 14)

    def test_decoded_reply_matches_command_and_precedes_next_ack(self):
        blocks = np.array([[720, 10, 25], [FRAMES, 75, 89]])
        app = np.array([[1, 1440, 0, 1, 8, 4, 50], [1, (FRAMES-720)*2, 60, 64, 65, 8, 99]])
        replies = np.array([[4, 30], [8, 91]])
        row, = app_delivery(blocks, app, [], replies)
        self.assertEqual((row['acceptToSendUs'], row['sendToDispatchUs'], row['dispatchToAckUs']),
                         (5, 20, 10))
        for command in ([6, 30], [4, 24], [4, 51]):
            with self.assertRaises(ValueError):
                app_delivery(blocks, app, [], np.array([command, replies[1]]))
        app[0, 6] = 61
        with self.assertRaises(ValueError):
            app_delivery(blocks, app, [], replies)

    def test_delivery_distinguishes_prefetched_first_block_from_late_ack(self):
        blocks = np.array([[720, 10, 25], [FRAMES, 75, 89], [2*FRAMES, 100, 105]])
        app = np.array([[1, 1440, 0, 1, 8], [1, (FRAMES-720)*2, 60, 64, 65],
                        [2, 2*FRAMES, 0, 15, 95]])
        row = dict(submitted=720)
        slow, = app_delivery(blocks, app, [row])
        self.assertEqual(slow, dict(blockStart=720, acceptToAckUs=35, ackToCallbackUs=4,
                                    callbackToSubmitUs=1, submitToWorkerUs=10))
        self.assertEqual(row['application'], slow)
        self.assertIsNone(row['nextApplication']['acceptToAckUs'])
        for column, value in enumerate([2, 16, 20, 70, 80]):
            broken = app.copy()
            broken[1, column] = value
            with self.assertRaises(ValueError):
                app_delivery(blocks, broken, [row])

    def test_idle_and_collection_time_do_not_count_as_scheduling_gaps(self):
        events = np.zeros((4, 18), dtype=np.int64)
        events[:, 1:3] = [[0, 1], [8001, 18001], [18002, 18003], [25503, 25504]]
        events[:, 3] = [0, 720, 720, 720]
        events[:, 17] = [101, 18101, 18103, 25604]
        self.assertEqual(long_intervals(events), [dict(sent=720, endUs=18103, untilNextUs=7500)])

    def test_progress_overlap_and_delivery_at_exact_boundary(self):
        blocks = np.array([[720, 10, 25], [900, 42, 80]])
        samples = np.arange(20, 200, 10).reshape(-1, 2)
        row = dict(submitted=720, native=dict(previousWriteEndUs=28, refillWriteEndUs=45))
        delivery_report(blocks, samples, [row], 900)
        self.assertEqual(row['delivery'], dict(blockEnd=900, receivedFromWriteUs=14,
                                               acceptedFromWriteUs=52, previousAcceptedFromWriteUs=-3,
                                               nextReceivedFromWriteUs=None, sampleOverlapUs=7))
        for stamp in (24, 46):
            blocks[1, 1] = stamp
            with self.assertRaises(ValueError):
                delivery_report(blocks, samples, [row], 900)

    def test_native_interval_uses_writes_on_both_sides_of_intermediate_queries(self):
        events = np.zeros((4, 18), dtype=np.int64)
        events[:, 3] = [720, 720, 720, 900]
        events[:, 17] = [123, 130, 141, 145]
        row = dict(submitted=720, native={})
        write_intervals(events, [row])
        self.assertEqual(row['native'], dict(previousWriteEndUs=123, refillWriteEndUs=145))
        events[1, 17] = 122
        with self.assertRaises(ValueError):
            write_intervals(events, [row])

    def test_boundary_window_excludes_outer_edges_and_counts_beyond_preview(self):
        gaps = [(1, 10), (FRAMES-480, 20), (FRAMES+481, 30), (COUNT*FRAMES-1, 40)]
        gaps.extend((i*FRAMES, i) for i in range(2, 45))
        result = gap_summary(gaps)
        self.assertEqual(result['nearBoundary'], 44)
        self.assertEqual(result['longest'], (44*FRAMES, 44))
        self.assertEqual(result['gapFrames'], 100+sum(range(2, 45)))

    def test_reject_wrong_kernel_capacity_and_mixed_players(self):
        events = [dict(completed=n, pid=32, mixed=True, capacityMs=40, rssBytes=1024+n,
                       elapsedMs=n*384) for n in range(20, 181, 20)]

        def check(rows):
            return check_progress('\n'.join([*map(json.dumps, rows), 'All tests passed!']), 40)

        self.assertEqual(check(events), dict(pid=32, elapsedMs=69120, peakProgressRssBytes=1204))
        for change in [dict(deferred=True), dict(capacityMs=120), dict(mixed=False), dict(pid=33), dict(elapsedMs=10)]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                check([*events[:-1], dict(events[-1], **change)])
        with self.assertRaises(ValueError):
            check(events[:-1])


class GuestWakeTest(unittest.TestCase):
    def test_common_delay_excludes_sleep_and_touches(self):
        from linux_wake import overlap
        watches = [dict(delays=[[0, 5000], [6500, 10000]]),
                   dict(delays=[[500, 9500]]),
                   dict(delays=[[1000, 4400], [5000, 7500], [8000, 12000]])]
        self.assertEqual(overlap(watches), [(2000, 4400), (9000, 9500)])
        watches[1]['delays'] = []
        self.assertEqual(overlap(watches), [])

    def test_queue_uses_last_same_time_event_and_rejects_false_empty(self):
        from linux_wake import queue_samples
        lines = ['R 1 20 1', 'Q 3 20 0', 'D 3 8 0', 'D 5 20 0', 'U 6 20 0',
                 'Q 8 30 0', 'D 10 30 0']
        empty, at, stats, fills = queue_samples(lines, 15)
        self.assertEqual(stats, dict(packets=2, drained=1, totalDryUs=3, longestDryUs=3,
                                     dryOverMs=0))
        self.assertEqual(empty, {10: 6})
        self.assertEqual([at(t) for t in (1, 3, 5, 7, 8, 11)], [None, 6, 0, 0, 5, None])
        for broken in (lines[:-1], lines[:3]+['U 4 8 0']+lines[3:],
                       lines[:4]+['U 4 20 0']+lines[5:]):
            with self.assertRaises(ValueError):
                queue_samples(broken, 15)

    def test_unaligned_gap_keeps_other_windows_and_other_clients(self):
        from linux_wake import compare_queues
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root/'pump.bin'
            np.array([[0, 1, 2, 10, 0, 0, 0, 0], [3, 4, 5, 20, 10, 0, 0, 0],
                      [6, 7, 8, 20, 20, 0, 0, 0]], dtype=np.int64).tofile(path)
            pump = pump_report(path, [(5, 3), (10, 4)], np.ones(20), 15)
            self.assertEqual(pump['unaligned'], [
                dict(pos=5, earliest=5, silence=3, previous=None, following=10)])
            window, = pump['windows']
            self.assertEqual(window['submitted'], 10)
            window['server'] = {}
            (root/'1').write_text('Q 1 20 0\nD 2 20 0\nU 3 20 0\nF 4 8 0\n'
                                  'Q 5 40 0\nH 6 16 0\nD 7 40 0\n')
            (root/'2').write_text('Q 1 40 0\nD 2 40 0\n')
            failed = dict(serverId=1, wave=dict(frames=20, passed=False), pump=pump)
            good = dict(serverId=2, wave=dict(frames=20, passed=True), pump=dict(windows=[]))
            compare_queues(dict(commonLateUs=[], clients=[failed, good]), root)
            self.assertFalse(failed['wave']['passed'])
            self.assertEqual(failed['mixerComparison'], 'unresolved')
            self.assertEqual(good['serverQueue']['packets'], 1)

    def test_server_snapshot_compares_clients_at_the_same_underrun(self):
        from linux_wake import compare_queues
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root/'1').write_text('Q 10 20 0\nD 5100 20 0\nU 5200 20 0\nF 5201 8 0\nQ 5300 40 0\nH 5500 16 0\nD 11000 40 0\n')
            (root/'2').write_text('Q 10 40 0\nD 5000 8 0\nD 11000 40 0\n')
            window = dict(submitted=10, silence=4, server={})
            result = dict(commonLateUs=[(4000, 5100)], clients=[
                dict(serverId=1, wave=dict(frames=20), pump=dict(windows=[window])),
                dict(serverId=2, wave=dict(frames=20), pump=dict(windows=[]))])
            compare_queues(result, root)
            self.assertEqual(window['server']['emptyUs'], 5200)
            self.assertEqual(result['queueFrames'], [[200, 10, 20], [4000, 10, 20],
                                                      [5100, 0, 16], [5200, 0, 16], [10200, 10, 16]])
            self.assertEqual([r['emptyCount'] for r in result['clients']], [1, 0])
            window['silence'] = 5
            with self.assertRaisesRegex(ValueError, 'differs from monitor'):
                compare_queues(result, root)

    def test_mixer_counts_multiple_pulls_only_inside_playback(self):
        from linux_wake import queue_samples
        lines = ['F 1 60 0', 'Q 2 20 0', 'D 3 20 0', 'U 5 20 0', 'F 6 6 0',
                 'F 7 8 0', 'Q 8 30 0', 'H 9 28 0', 'D 10 30 0', 'F 11 40 0']
        fills = queue_samples(lines, 15)[3]
        self.assertEqual(fills, {10: dict(lastTakeUs=3, firstMissUs=6, requestedFrames=7,
                                          misses=2, resumeUs=9, sinkFrames=7)})
        for broken in (lines[:7]+lines[8:], lines[:7]+['H 9 24 0']+lines[8:]):
            with self.assertRaises(ValueError):
                queue_samples(broken, 15)
