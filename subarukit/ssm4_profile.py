# SPDX-License-Identifier: GPL-3.0-or-later
"""Export local SSM4 Forester monitor and trouble-code definitions for offline use."""
from __future__ import annotations

import hashlib
from pathlib import Path
import re
from xml.etree import ElementTree as ET


def _required(row: ET.Element, key: str, source: str) -> str:
    value = row.get(key)
    if not value:
        raise ValueError(f"{source}: {row.tag} is missing {key}")
    return value


def export_forester_profile(db_dir: Path) -> dict:
    """Read a decrypted NA DB directory, following the tables of vehicle record 1602."""
    sources = {}

    def load(name: str, tag: str) -> ET.Element:
        path = Path(db_dir) / name
        try:
            data = path.read_bytes()
            root = ET.fromstring(data)
        except (OSError, ET.ParseError, LookupError) as exc:
            raise ValueError(f"Cannot read decrypted SSM4 table {path}: {exc}") from exc
        if root.tag != tag:
            raise ValueError(f"{name}: expected {tag}, got {root.tag}")
        sources[name] = {
            "sha256": hashlib.sha256(data).hexdigest(),
            "attributes": dict(root.attrib),
        }
        return root

    models = load("VehicleSystem.xml", "VehicleSystemTable")
    vehicle = models.find("Vehicle[@Id='1602'][@PubNo='G822_B_']")
    if vehicle is None:
        raise ValueError("VehicleSystem.xml lacks the NA Forester 17MY record 1602 (G822_B_)")
    dictionary = load("M_English.xml", "DiagWordsTable")
    labels = {
        _required(row, "DicId", "M_English.xml"): row.text or ""
        for row in dictionary.findall("CData")
    }

    def label(key: str | None) -> str:
        return labels.get(key, key or "")

    # Several ECU variants deliberately point to the very same table.
    tables = {}

    def read_table(name: str | None, kind: str) -> list[dict]:
        if not name:
            return []
        if re.fullmatch(rf"[0-9]+_{kind}\.xml", name) is None:
            raise ValueError(f"Unexpected {kind} table reference: {name!r}")
        if name in tables:
            return tables[name]

        is_monitor = kind == "DTM"
        root = load(name, "DataMonitorTable" if is_monitor else "DtcTable")
        if root.get("EcuId") != name.split("_", 1)[0]:
            raise ValueError(f"{name}: table EcuId {root.get('EcuId')!r} differs from filename")
        expected = "Pid" if is_monitor else "Dtc"
        rows = []
        for row in root:
            if row.tag != expected:
                raise ValueError(f"{name}: unexpected {row.tag} in {root.tag}")
            if is_monitor:
                # Conditional replacement rows have a channel ID and no physical PID.
                record = {
                    "channel_id": _required(row, "PidId", name),
                    "pid": row.get("PidNo", ""),
                    "label": label(row.get("SignalName")),
                    "unit": label(row.get("Unit")),
                    "patterns": [
                        {**pattern.attrib, "label": label(pattern.get("Str"))}
                        for pattern in row.findall("Pattern")
                    ],
                    "variable_lsb": [dict(part.attrib) for part in row.findall("VariableLsb")],
                    "support_check_count": len(row.findall("CommSupport")),
                }
            else:
                record = {
                    "code": _required(row, "DtcDisp", name),
                    "label": label(row.get("DtcName")),
                }
            record["attributes"] = dict(row.attrib)
            rows.append(record)
        tables[name] = rows
        return rows

    ecus = []
    for system in vehicle.findall("System"):
        for ecu in system.findall("Ecu"):
            monitor = ecu.get("DataMonitorDb")
            trouble = ecu.get("DtcDb")
            ecus.append({
                "id": _required(ecu, "Id", "VehicleSystem.xml"),
                "system": label(system.get("Name")) or system.get("Comment", ""),
                "system_id": _required(system, "Id", "VehicleSystem.xml"),
                "system_abbreviation": system.get("ShortName", ""),
                "component_id": ecu.get("ComponentId", ""),
                "replacement_ids": [
                    _required(node, "Id", "VehicleSystem.xml") for node in ecu.findall("Replace")
                ],
                "dtm_file": monitor,
                "dtc_file": trouble,
                "dtm": read_table(monitor, "DTM"),
                "dtc": read_table(trouble, "DTC"),
            })
    if not ecus:
        raise ValueError("VehicleSystem.xml has no ECU records for the NA Forester 17MY")
    return {
        "schema_version": 1,
        "profile": "NA-Forester-17MY",
        "vehicle": dict(vehicle.attrib),
        "sources": sources,
        "ecus": ecus,
    }
