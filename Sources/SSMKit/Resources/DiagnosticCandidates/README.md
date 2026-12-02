# Forester research candidates

These **24 commands / 30 signals** are public OBDb definitions selected for
explicit, read-only investigation in ECU Tools. They are **not a verified
Forester MY2017 profile**, a vehicle inventory, or a default polling list.

| Group | Request / reply | Commands | Signals |
|---|---|---:|---:|
| CVT / AWD | `7A3 / 7AB` | 17 | 17 |
| ABS | `7B0 / 7B8` | 5 | 5 |
| TPMS | `753 / 75B` | 2 | 8 |

## Source, attribution and license

Vehicle signal definitions by [OBDb contributors](https://github.com/OBDb),
licensed under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
The complete license is retained in `LICENSE-CC-BY-SA-4.0.txt`.

`Source/default.json` is the unchanged public
[Subaru-Forester signalset](https://github.com/OBDb/Subaru-Forester/blob/dc607d172e52c4d575463457e0ff19828b982e0a/signalsets/v3/default.json)
at commit **dc607d172e52c4d575463457e0ff19828b982e0a**. Its SHA-256 is
`36fc3f4acc4e388e7b7f4dbead3df7c0b5c30ecafd64704fa0987ccd344dbddc`.
`Source/manifest.json` records exact public URLs, revision, SHA-256, Git blob
identifiers and sizes for all six retained originals, including the license.

`forester-research.json` is derived data, also **CC-BY-SA-4.0**. Changes are:
selection of the three explicit-address groups, normalization into SubieScope's
definition model, source/variant-qualified command IDs, conservative candidate
metadata, grouped display names for the two multi-signal TPMS commands, and a
read-once policy for TPMS identifiers. Original signal IDs, names, units,
widths, signed flags, offsets, numerical scaling, ranges, null thresholds and
source debug conditions are retained. No formula was corrected by inference.
The newly written adapter and application code retain the repository's code
license; the data is not relicensed as application code.

## Evidence boundaries

Every selected command is a debug candidate for MY2017. `dbgfilter.years` is
**not** a support list. The catalog's `reviewedModelYear` identifies the research
question; its positive `modelYears`, ECU and calibration constraints are empty.
A successful reply confirms communication, not the meaning of the result.

Three pressure signals retain unit `unknown`. Target ratio DID `113D` retains
its original 8-bit width. Tire pressures preserve FL, FR, RR, RL byte order and
zero-as-null. TPMS identifiers are four separate 24-bit values and are offered
as **Read Once**. The 2017 model label does not establish fitted equipment.

The original `freq`, `tmo`, and `fcm1` fields are preserved as source metadata.
They do not configure the native transport or override its shared request
budget. Selecting or importing a definition sends no packet. Read Once and
Monitor remain explicit user actions, with one selected command at a time.
The legacy merged engine catalog remains separate.

Signal widths establish a minimum response span, not a proven full ECU response
length, so `exactDataLength` is unset. The native decoder accepts uninterpreted
trailing data. CAN framing and ISO-TP reassembly remain transport duties.

## Reproduction and tests

From the repository root, without network access or an adapter:

```sh
python3 scripts/generate-diagnostic-candidates.py
python3 scripts/generate-diagnostic-candidates.py --check
python3 -m unittest discover -s scripts/tests -p test_diagnostic_candidates.py -v
```

The generator verifies pinned input hashes and rejects unreviewed command and
numeric format fields. It never downloads a moving branch. An upstream update
requires deliberate revision/hash changes and review of applicability and
format semantics.

`Source/Fixtures` retains **22 published cases from 2015, 2016 and 2025**:
steering angle, four tire pressures, CVT temperature and AWD actual current.
`DiagnosticCandidateCatalogTests` adapts them into assembled payloads and checks
the bundled definitions. The adaptation removes CAN header and ISO-TP length
bytes and expresses expected values in Swift. Those test data remain under
CC-BY-SA-4.0. Additional ID/routing/corruption checks use synthetic input.
Passing these tests establishes decoder agreement with those fixtures, not
MY2017 compatibility, target hardware stability or SSM4 feature parity.
