import csv
import io
import unittest

from tools.decode_forester_candump import decode_stream


class ForesterCandumpTest(unittest.TestCase):
    def decode(self, data):
        output, errors = io.StringIO(), io.StringIO()
        counts = decode_stream(io.BytesIO(data), output, errors)
        return list(csv.DictReader(io.StringIO(output.getvalue()))), counts, errors.getvalue()

    def test_signed_scaling_counter_and_source_choice(self):
        rows, counts, errors = self.decode(
            b"(1.234567) can0 002#FF767005EA000000\n"
            b"(1.234568) can0 148#0B1BB68241001105\n"
            b"(1.234569) can0 0D1#81000080\n"
        )
        self.assertEqual((counts, errors), ({"reference_candidate": 3}, ""))
        self.assertEqual([(r["signal"], r["source_scaled"], r["choice"]) for r in rows],
                         [("Steering_Angle", "-13.8", ""), ("COUNTER", "2", ""),
                          ("Gear", "1", "D"), ("Gear_2", "1", ""), ("COUNTER", "11", ""),
                          ("Speed", "7.25625", "")])
        self.assertEqual((rows[0]["timestamp_s"], rows[0]["source_unit"], rows[0]["raw"]),
                         ("1.234567", "degree", "-138"))
        self.assertEqual((rows[-1]["reference_dlc"], rows[-1]["source_unit"]), ("4", "KPH"))

    def test_mismatch_extended_and_unselected_stay_raw(self):
        rows, counts, errors = self.decode(
            b"(1.0) can0 140#1122\n(1.0) can1 00000140#0000000000000000\n"
            b"(1.0) can0 362#0000000000000000\n(1.0) can0 7FF#\n"
            b"(1.0) can0 0D3#00000000000000\ninvalid\n"
        )
        self.assertEqual(counts, {"raw_dlc_mismatch": 2, "raw_unknown_id": 2,
                                  "raw_unselected": 1, "invalid": 1})
        self.assertIn("line 6: malformed_row", errors)
        self.assertEqual([(r["frame_format"], r["can_id"], r["signal"]) for r in rows],
                         [("standard", "140", ""), ("extended", "00000140", ""),
                          ("standard", "362", ""), ("standard", "7FF", ""), ("standard", "0D3", "")])
        self.assertEqual((rows[0]["dlc"], rows[0]["reference_dlc"], rows[0]["payload_hex"]),
                         ("2", "8", "1122"))
        self.assertEqual((rows[1]["interface"], rows[1]["reference_dlc"]), ("can1", ""))


if __name__ == "__main__":
    unittest.main()
