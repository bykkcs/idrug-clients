import unittest
from unittest.mock import patch

import android_power_window as power


# Checkin columns intentionally include another UID and extra platform fields.
SAMPLE = """9,0,l,bt,3,20000,100,50000,500,1740000000000,15000,100,42
9,10005,l,cpu,5432,500,0
9,10122,l,cpu,100,17,0
9,10122,l,nt,200,30,4,0,10,5,0,0,100,22,0
9,10005,l,nt,999,999,999,999,999,999,999,999
"""


class PowerWindowTest(unittest.TestCase):
    def setUp(self):
        period, data = power.counters(SAMPLE, '10122')
        self.a = dict(pid=42, period=period, version=150, pss_kib=None, counters=data)
        self.b = dict(self.a, pss_kib=12000, counters=dict(data, cpu_ms=120, on_battery_ms=21000))

    def test_scope_and_units(self):
        self.assertEqual(self.a['period'], [3, 1740000000000])
        self.assertEqual(self.a['counters']['cpu_ms'], 117)
        self.assertEqual(self.a['counters']['screen_off_ms'], 15000)
        self.assertEqual(self.a['counters']['mobile_rx_bytes'], 200)
        result = power.compare(self.a, self.b)
        self.assertEqual(result['delta']['cpu_ms'], 3)
        self.assertEqual(result['delta']['on_battery_ms'], 1000)
        self.assertIsNone(result['pss_kib_start'])
        self.assertEqual(result['pss_kib_end'], 12000)

    def test_missing_is_not_zero(self):
        del self.b['counters']['mobile_rx_bytes']
        self.assertNotIn('mobile_rx_bytes', power.compare(self.a, self.b)['delta'])
        with self.assertRaises(ValueError):
            power.counters(SAMPLE, '10123')

    def test_stale_snapshots(self):
        for changed in [dict(pid=1), dict(version=151), dict(period=[4, 20]),
                        dict(counters=dict(self.b['counters'], cpu_ms=2)), {}]:
            with self.assertRaises(ValueError):
                power.compare(self.a, dict(self.a, **changed))

    def test_only_read_only_calls(self):
        replies = {
            ('pm', 'list', 'packages', '-U', '--user', 'current', power.APP):
                f'package:{power.APP}.debug uid:10005\npackage:{power.APP} uid:10122\r\n',
            ('dumpsys', 'package', power.APP): 'versionCode=150 minSdk=24',
            ('pidof', power.APP): '42\n',
            ('dumpsys', 'activity', 'services', power.APP): '.vpn.IDrugVpnService',
            ('dumpsys', 'batterystats', '-c', '--charged', power.APP): SAMPLE,
            ('dumpsys', 'meminfo', '-s', power.APP): 'TOTAL PSS:  31542    TOTAL RSS: 54232',
        }
        with patch.object(power, 'shell', side_effect=lambda *cmd: replies[cmd]):
            self.assertEqual(power.snapshot(), dict(self.a, pss_kib=31542))


if __name__ == '__main__':
    unittest.main()
