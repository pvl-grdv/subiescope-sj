"""Hand-calculated responses, not vehicle captures."""
import unittest

from subarukit.obd import (ProtocolError, classify_response, decode_pid,
                         supported_pids, request_for_pid, profile_pids)


class Mode01Tests(unittest.TestCase):
    def test_independent_physical_values(self):
        for pid, payload, value in [
            (0x0C, "410C1F40", 2000), (0x05, "410582", 90),
            (0x06, "410680", 0), (0x07, "410790", 12.5),
            (0x10, "411001F4", 5), (0x42, "414236B0", 14),
            (0x0E, "410E80", 0), (0x44, "41448000", 1),
            (0x5C, "415C00", -40),
        ]:
            with self.subTest(pid=pid):
                self.assertAlmostEqual(decode_pid(pid, bytes.fromhex(payload))["value"], value)

    def test_bitmap_bit_order_and_page_boundaries(self):
        self.assertEqual(supported_pids(0, bytes.fromhex("410008100001")), {5, 12, 32})
        self.assertEqual(supported_pids(0x40, bytes.fromhex("414040000010")), {0x42, 0x5C})

    def test_wrong_pid_and_truncated_response_never_become_values(self):
        for raw in ("410582", "410C1F", "7F0112"):
            with self.subTest(raw=raw), self.assertRaises(ProtocolError):
                decode_pid(0x0C, bytes.fromhex(raw))

    def test_padded_response_uses_declared_pid_width(self):
        self.assertEqual(decode_pid(0x05, bytes.fromhex("41058200000000"))["value"], 90)

    def test_transmit_and_start_indications_are_not_responses(self):
        raw = bytes.fromhex("000007E8410C1F40")
        for status in (1, 2, 8, 0x10, 0x80, 0x100):
            with self.subTest(status=status):
                kind, _ = classify_response(6, status, raw, 0x0C)
                self.assertNotEqual(kind, "response")

    def test_wrong_ecu_protocol_and_pid_are_ignored(self):
        for proto, raw in [(6, "000007E9410C1F40"), (5, "000007E8410C1F40"),
                           (6, "000007E8410582")]:
            self.assertEqual(classify_response(proto, 0, bytes.fromhex(raw), 0x0C)[0], "ignore")

    def test_negative_reply_preserves_nrc(self):
        self.assertEqual(classify_response(6, 0, bytes.fromhex("000007E87F0112"), 0x0C),
                         ("negative", bytes.fromhex("7F0112")))

    def test_live_request_surface_cannot_send_service_writes_or_arbitrary_pid(self):
        self.assertEqual(request_for_pid(0x0C), bytes.fromhex("010C"))
        for pid in (0x99, -1, 256):
            with self.assertRaises(ValueError):
                request_for_pid(pid)
        self.assertEqual(profile_pids("baseline"), [0x0C, 0x05])


if __name__ == "__main__":
    unittest.main()
