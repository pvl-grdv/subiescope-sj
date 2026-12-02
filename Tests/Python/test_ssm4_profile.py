# SPDX-License-Identifier: GPL-3.0-or-later
import tempfile
import unittest
from pathlib import Path

from subarukit.ssm4_profile import export_forester_profile


class ForesterProfileTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.db = Path(directory.name)
        self.write("VehicleSystem.xml", """
            <VehicleSystemTable><Vehicle Id="1602" PubNo="G822_B_"><System Id="3" Name="TM">
              <Ecu Id="100" DataMonitorDb="101_DTM.xml" DtcDb="101_DTC.xml"/>
              <Ecu Id="101" DataMonitorDb="101_DTM.xml" DtcDb="101_DTC.xml"/>
              <Ecu Id="102"/>
            </System></Vehicle></VehicleSystemTable>""")
        self.write("M_English.xml", """
            <DiagWordsTable><CData DicId="TM">Transmission</CData>
            <CData DicId="T">Temperature</CData></DiagWordsTable>""")
        self.write("101_DTM.xml", """
            <DataMonitorTable EcuId="101">
              <Pid PidId="1" PidNo="$1234" SignalName="T" Offset="-50" Unit="UNKNOWN">
                <Pattern Value="$FF" Str="MISSING_LABEL"/>
              </Pid>
              <Pid PidId="2" PidNo="$1234" SignalName="T" BitPos="1"/>
              <Pid PidId="3" ReplaceId="F_Variant"/>
            </DataMonitorTable>""")
        self.write("101_DTC.xml", """
            <DtcTable EcuId="101"><Dtc DtcDisp="P0001" DtcName="MISSING_DTC"/></DtcTable>""")

    def write(self, name, text):
        (self.db / name).write_text(text, encoding="utf-8")

    def test_shared_definitions_and_optional_tables(self):
        profile = export_forester_profile(self.db)
        first, second, empty = profile["ecus"]
        self.assertEqual([first["id"], second["id"], empty["id"]], ["100", "101", "102"])
        self.assertEqual(first["system"], "Transmission")
        self.assertEqual(first["dtm"], second["dtm"])
        self.assertEqual([r["pid"] for r in first["dtm"]], ["$1234", "$1234", ""])
        temp = first["dtm"][0]
        self.assertEqual((temp["channel_id"], temp["label"], temp["unit"]), ("1", "Temperature", "UNKNOWN"))
        self.assertEqual(temp["attributes"]["Offset"], "-50")
        self.assertEqual(temp["patterns"][0]["label"], "MISSING_LABEL")
        self.assertEqual(first["dtm"][2]["attributes"]["ReplaceId"], "F_Variant")
        self.assertEqual(first["dtc"][0]["label"], "MISSING_DTC")
        self.assertIsNone(empty["dtm_file"])
        self.assertEqual(empty["dtm"], [])
        self.assertEqual(len(profile["sources"]), 4)

    def test_declared_missing_or_wrong_table_fails(self):
        self.write("101_DTM.xml", '<DataMonitorTable EcuId="102"/>')
        with self.assertRaisesRegex(ValueError, "EcuId"):
            export_forester_profile(self.db)
        (self.db / "101_DTM.xml").unlink()
        with self.assertRaisesRegex(ValueError, "101_DTM.xml"):
            export_forester_profile(self.db)

    def test_other_region_with_same_vehicle_id_fails(self):
        source = self.db / "VehicleSystem.xml"
        self.write(source.name, source.read_text().replace("G822_B_", "G822_G_"))
        with self.assertRaisesRegex(ValueError, "NA Forester"):
            export_forester_profile(self.db)
