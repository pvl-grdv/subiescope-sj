import ctypes
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from native_fixture import compile_fixture
from subarukit.j2534 import J2534, PassThruMessage
from subarukit.obd import classify_response, decode_pid


class NativeBindingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.library = compile_fixture(Path(cls.temp.name))

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def test_lp64_roundtrip_partial_timeout_and_echo_filtering(self):
        events = []
        with patch.dict("os.environ", {"FAKE_J2534_SCENARIO": "normal"}):
            driver = J2534(str(self.library), lambda event, **fields: events.append((event, fields)))
            driver.open()
            self.assertEqual(driver.version()["firmware"], "1.17.4877")
            self.assertGreater(driver.battery_voltage(), 10)
            driver.connect()
            driver.write_pid(0x0C, 500)
            status, messages = driver.read_messages(20)
            driver.close()
        self.assertEqual(status, 9)  # real ABI returns data together with partial timeout
        replies = [payload for m in messages
                   for kind, payload in [classify_response(m.protocol, m.status, m.data, 0x0C)]
                   if kind == "response"]
        self.assertEqual(len(replies), 1)
        self.assertEqual(decode_pid(0x0C, replies[0])["value"], 750)
        self.assertEqual(ctypes.sizeof(PassThruMessage), 6 * ctypes.sizeof(ctypes.c_ulong) + 4128)
        begins = [f["api"] for e, f in events if e == "api_begin"]
        self.assertEqual(begins[-1], "PassThruClose")
        self.assertNotIn("PassThruSetProgrammingVoltage", begins)

    def test_native_error_text_is_kept_with_the_failing_api(self):
        events = []
        with patch.dict("os.environ", {"FAKE_J2534_SCENARIO": "disconnect"}):
            driver = J2534(str(self.library), lambda event, **fields: events.append((event, fields)))
            driver.open()
            driver.connect()
            driver.write_pid(0x0C, 500)
            status, _ = driver.read_messages(20)
        self.assertEqual(status, 8)
        diagnostic = [f for event, f in events if event == "driver_diagnostic"]
        self.assertTrue(diagnostic, events)
        self.assertEqual(diagnostic[-1]["api"], "PassThruReadMsgs")
        self.assertEqual(diagnostic[-1]["code"], 8)
        self.assertIn("synthetic fixture", diagnostic[-1]["description"])

    def test_invalid_native_lengths_keep_bounded_raw_evidence(self):
        for scenario in ("invalid_size", "invalid_extra"):
            with self.subTest(scenario=scenario), patch.dict("os.environ", {"FAKE_J2534_SCENARIO": scenario}):
                events = []
                driver = J2534(str(self.library), lambda event, **fields: events.append((event, fields)))
                driver.open()
                driver.connect()
                driver.write_pid(0x0C, 500)
                with self.assertRaises(RuntimeError):
                    driver.read_messages(20)
                invalid = [f for e, f in events if e == "invalid_rx"]
                self.assertEqual(len(invalid), 1, events)
                self.assertIn("data_size", invalid[0])
                self.assertIn("extra_data_index", invalid[0])
                self.assertLessEqual(len(bytes.fromhex(invalid[0]["data"])), 4128)


if __name__ == "__main__":
    unittest.main()
