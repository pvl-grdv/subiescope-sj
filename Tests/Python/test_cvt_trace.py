import unittest

from tools.check_forester_cvt_trace import read_pairs


def pairs(*lines):
    return list(read_pairs([line.encode("ascii") for line in lines], "test.log"))


class CvtTraceTests(unittest.TestCase):
    def test_matches_only_correlated_positive_and_negative_replies(self):
        rows = pairs("(1.000) can0 7A3#032210D200000000", "(1.008) can0 7AB#046210D242",
                     "(2.000) can0 7E1#03221017", "(2.006) can0 7E9#037F2278",
                     "(2.010) can0 7E9#037F2231")
        self.assertEqual(rows[0], ("can0", 1, 2, "7A3", "7AB", "2210D2", "6210D242", 8000, "positive"))
        self.assertEqual([r[-1] for r in rows[1:]], ["response_pending", "negative"])

    def test_unpaired_or_ambiguous_input_does_not_confirm_route(self):
        start = "(1.000) can0 7A3#032210D2"
        reply = "(1.020) can0 7AB#046210D242"
        self.assertEqual(pairs(reply), [])
        for mid in ("(1.005) can0 7DF#02010C", "(1.002) can0 7A3#032210D2",
                    "(0.999) can0 140#00", "(1.010) can0 7AB#0462113E00"):
            with self.subTest(mid=mid):
                self.assertEqual(pairs(start, mid, reply), [])
        for wrong in (reply.replace("can0", "can1"), reply.replace("7AB", "000007AB"),
                      reply.replace("1.020", "2.001"), reply.replace("0462", "1062"),
                      reply.replace("0462", "0762"), reply.replace("7AB", "7E9")):
            with self.subTest(wrong=wrong):
                self.assertEqual(pairs(start, wrong), [])
        with self.assertRaisesRegex(ValueError, "test.log:2"):
            pairs(start, "broken", reply)

    def test_prior_functional_or_overlapping_request_keeps_lane_ambiguous(self):
        first = "(1.000) can0 7A3#032210D2"
        query = "(1.010) can0 7A3#032210D2"
        positive = "(1.015) can0 7AB#046210D25A"
        self.assertEqual(pairs("(1.000) can0 7DF#032210D2", query, positive), [])
        self.assertEqual(pairs(first, query, "(1.012) can0 7AB#037F2278",
                               "(1.014) can0 7A3#032210D2", positive), [])
        self.assertEqual(len(pairs(first, query, positive, query.replace("1.010", "3.000"),
                                   positive.replace("1.015", "3.020"))), 1)
