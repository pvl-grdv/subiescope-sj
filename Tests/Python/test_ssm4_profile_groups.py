import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from tools.join_ssm4_profile_groups import channel_index, matched_rows
from tools.read_ssm4_pid_group import Entry


class ProfileGroupIndexTests(unittest.TestCase):
    def test_full_catalog_keeps_entries_outside_saved_profiles(self):
        entries = [Entry(1, 3, 7, "Volts", "$1234", "V"), Entry(2, 4, 0, "Count", "", "")]
        profiles = {(40, 3): {"saved"}}
        with tempfile.TemporaryDirectory() as tmp, patch(
            "tools.join_ssm4_profile_groups.read_group", return_value=entries
        ):
            root = Path(tmp)
            for family in ("40", "41"):
                path = root / "Function" / family / "read.FCLT"
                path.parent.mkdir(parents=True)
                path.write_bytes(b"group")
            filtered = matched_rows(root, profiles, {}, {})
            full = matched_rows(root, profiles, {}, {}, {40})

        self.assertEqual([(r["family"], r["local_channel"]) for r in filtered], [(40, 3)])
        self.assertEqual([(r["family"], r["local_channel"], r["in_saved_project"])
                          for r in full], [(40, 3, 1), (40, 4, 1), (41, 3, 0), (41, 4, 0)])
        self.assertEqual([json.loads(r["profiles"]) for r in full], [["saved"], [], [], []])
        self.assertEqual((full[2]["attribute"], full[2]["group_extra"], full[2]["group_tags"]), (7, "V", "$1234"))
        self.assertEqual(full[3]["ordinal_in_group"], 2)

    def test_union_preserves_profile_only_channels_variants_and_shared_tags(self):
        a, b, c, d = (40, 1), (40, 2), (41, 1), (41, 2)
        profiles = {a: {"first", "second"}, b: {"first"}, c: {"third"}, d: {"third"}}
        monitors = {a: ("RPM", "rpm", "numeric")}
        freezes = {a: ("RPM", "rpm", "numeric"), d: ("Switch", "", "enum")}
        matches = [
            {"family": 40, "local_channel": local, "group_name": name,
             "group_label": label, "group_tags": "$101E"}
            for local, name, label in [(1, "one", "$101E"), (1, "$101E/one", ""),
                                       (1, "one", "$101E"), (2, "two", "$101E")]
        ]
        rows = list(channel_index(profiles, monitors, freezes, matches))
        self.assertEqual([(r["family"], r["local_channel"]) for r in rows], [a, b, c, d])
        one, two, unknown, switch = rows
        self.assertEqual((one["english_name"], one["unit"], one["kind"]), ("RPM", "rpm", "numeric"))
        self.assertEqual((one["in_monitor_recording"], one["in_freeze_descriptors"]), (1, 1))
        self.assertEqual((one["group_entry_count"], one["profile_count"]), (3, 2))
        self.assertEqual(json.loads(one["group_display_variants"]), [["$101E/one", ""], ["one", "$101E"]])
        self.assertEqual((one["group_tags"], two["group_tags"]), ("$101E", "$101E"))
        self.assertEqual((unknown["english_name"], unknown["kind"], unknown["group_display_variants"]),
                         ("", "", ""))
        self.assertEqual((unknown["profile_count"], unknown["group_entry_count"]), (1, 0))
        self.assertEqual((switch["english_name"], switch["kind"], switch["in_freeze_descriptors"]),
                         ("Switch", "enum", 1))

    def test_inconsistent_source_descriptions_raise_error(self):
        key = (40, 1)
        with self.assertRaisesRegex(ValueError, "descriptions differ"):
            list(channel_index({key: {"p"}}, {key: ("RPM", "rpm", "numeric")},
                               {key: ("RPM", "km/h", "numeric")}, []))


if __name__ == "__main__":
    unittest.main()
