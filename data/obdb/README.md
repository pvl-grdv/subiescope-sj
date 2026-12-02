# Pinned OBDb data

Vehicle signal definitions from the [OBDb](https://github.com/OBDb), by OBDb
contributors, licensed under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
The complete upstream license is retained in [LICENSE](LICENSE).

`default.json` is the unchanged
`signalsets/v3/default.json` from `OBDb/Subaru-Forester` commit
`dc607d172e52c4d575463457e0ff19828b982e0a`.
`signals.schema.json` is unchanged from `OBDb/.schemas` commit
`4ed09f929c0dbe257802bc0a523489cfe29ae752`.
All original file paths, exact revision URLs, Git blob IDs, SHA-256 hashes and
byte lengths are recorded in [manifest.json](manifest.json). The importer
verifies both the file SHA-256 and the original Git blob ID before use.

The original YAML files in `fixtures/` contain captures from **2015, 2016 and
2025**. `command-support-2017.yaml` is the complete
upstream 2017 command inventory; it contains 45 standard Mode 01 entries across
two ECU headers and no extended command entries. Its absence of extended entries
does not prove an extended command cannot work.

`forester-2017.catalog.json` and `decoder-fixtures.json` are derived data, also
distributed under **CC-BY-SA-4.0**. Changes consist of normalization, provenance,
explicit conservative applicability labels, and removal of CAN header/ISO-TP
single-frame length bytes from fixture payloads. Original definitions and source
fixtures remain unchanged. None of these files are a live polling allowlist.
The separately written Python tooling has its own source-code license.

`dbgfilter.years` lists years needing debugging; it is **not a positive support
list**. All 140 commands / 162 signals in this snapshot are candidates for 2017.
Five commands lack an explicit `rax`; the decoder refuses to guess their reply
address. The catalog alone does not establish support on a particular vehicle.

Rebuild and verify, without network or hardware:

```sh
python tools/import_obdb.py
python tools/import_obdb.py --check
python -m unittest discover -s Tests/Python -p test_catalog.py -v
```

The import script reads local files only. Refreshing the snapshot is a deliberate
review task: select an exact upstream revision, retain its applicable license and
unchanged source files, update the manifest from those bytes, inspect all schema
and applicability changes, then regenerate the derived data. A new schema feature
fails import until reviewed; the script does not fetch a moving branch.

See [diagnostic definitions and applicability](../../docs/diagnostic-definitions.md).
