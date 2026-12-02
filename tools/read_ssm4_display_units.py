"""Export the display-unit conversion rules and their English/Russian labels from UnitData.add."""
import argparse
import csv
import io
from pathlib import Path
import subprocess
import sys


RULE_FIELDS = ("ItemId", "UnitId", "GenreId", "UnitSymbolId", "Lsb", "Offset", "DecPntCount")
FIELDS = (*RULE_FIELDS, "ItemNameId", "UnitNameId", "item_en", "item_ru", "selected_unit_en",
          "selected_unit_ru", "genre_symbol_en", "genre_symbol_ru", "scope")


def read_table(source, executable, name, required):
    raw = subprocess.check_output([executable, source, name])
    reader = csv.DictReader(io.StringIO(raw.decode("utf-8"), newline=""))
    missing = set(required) - set(reader.fieldnames or ())
    if missing:
        raise ValueError(f"{name} lacks columns {', '.join(sorted(missing))}")
    return list(reader)


def keyed(rows, name, *columns):
    result = {}
    for row in rows:
        key = tuple(row[column] for column in columns)
        if key in result:
            raise ValueError(f"{name} has duplicate key {key}")
        result[key] = row
    return result


def conversion_rows(source, executable):
    items = keyed(read_table(source, executable, "ItemTable", ("ItemId", "ItemNameId")),
                  "ItemTable", "ItemId")
    units = keyed(read_table(source, executable, "UnitTable", ("ItemId", "UnitId", "UnitNameId")),
                  "UnitTable", "ItemId", "UnitId")
    strings = keyed(read_table(source, executable, "StringTable", ("StringId", "English", "Russian")),
                    "StringTable", "StringId")
    rules = keyed(read_table(source, executable, "UnitConversionTable", RULE_FIELDS),
                  "UnitConversionTable", "ItemId", "GenreId", "UnitId")

    for key in sorted(rules, key=lambda k: tuple(map(int, k))):
        item, _, unit = key
        rule = rules[key]
        try:
            item_name = items[(item,)]["ItemNameId"]
            unit_name = units[(item, unit)]["UnitNameId"]
            row = {field: rule[field] for field in RULE_FIELDS}
            row.update(ItemNameId=item_name, UnitNameId=unit_name, scope="display_unit_conversion")
            for prefix, string_id in (("item", item_name), ("selected_unit", unit_name),
                                      ("genre_symbol", rule["UnitSymbolId"])):
                label = strings[(string_id,)]
                row[prefix + "_en"] = label["English"]
                row[prefix + "_ru"] = label["Russian"]
        except KeyError as exc:
            raise ValueError(f"no matching label or unit for rule {key}, key {exc}") from exc
        yield row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path, help="path to the SSM4 UnitData.add database")
    parser.add_argument("--mdb-export", default="mdb-export", help="MDB Tools mdb-export executable")
    args = parser.parse_args()
    try:
        rows = list(conversion_rows(args.database.resolve(), args.mdb_export))
    except (OSError, ValueError, csv.Error, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")
    writer = csv.DictWriter(sys.stdout, fieldnames=FIELDS, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
