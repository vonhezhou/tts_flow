import unittest

from ios_flow_profile import CLASSES, check, live_counts, profile, report


class ProfileTest(unittest.TestCase):
    def test_missing_class_is_not_zero(self):
        with self.assertRaises(ValueError):
            live_counts([dict(instancesCurrent=0, **{'class': {'name': key}})
                         for key in CLASSES - {'SequenceStream'}])

    def test_wrong_process_never_receives_gc(self):
        calls = []

        def query(method, **params):
            calls.append(method)
            return dict(pid=321)

        with self.assertRaises(ValueError):
            profile(query, 123, None)
        self.assertEqual(calls, ['getVM'])

    def test_requires_both_active_and_released_objects(self):
        rows = [dict(completed=n, live=dict.fromkeys(CLASSES, 1)) for n in (20, 40)]
        rows.append(dict(completed='disposed', live=dict.fromkeys(CLASSES, 0)))
        check(rows, {20, 40})
        with self.assertRaises(ValueError):
            check(rows[1:], {20, 40})
        rows[-1]['live']['TtsRequestHandle'] = 1
        with self.assertRaises(ValueError):
            check(rows, {20, 40})

    def test_summary_excludes_teardown_and_rejects_reversed_time(self):
        rows = [dict(completed=n, live=dict.fromkeys(CLASSES, int(n != 'disposed')),
                     elapsedMs=t, footprintBytes=fp,
                     memory=dict(heapUsage=100, heapCapacity=200, externalUsage=0))
                for n, t, fp in [(20, 7600, 600), (40, 15400, 750), ('disposed', None, 500)]]
        result = report(rows, 60)
        self.assertEqual(result['active']['footprintBytes']['minimum'], 600)
        self.assertEqual(result['secondHalf']['firstRequest'], 40)
        rows[1]['elapsedMs'] = 7200
        with self.assertRaises(ValueError):
            report(rows, 60)
