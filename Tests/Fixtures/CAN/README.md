# Independent CAN arithmetic reference

`upstream-dbc.py` is the unmodified public `opendbc/can/dbc.py` from
[commaai/opendbc revision 341fb3d99334f1245018d89ca6aae981f07a63ae](https://github.com/commaai/opendbc/blob/341fb3d99334f1245018d89ca6aae981f07a63ae/opendbc/can/dbc.py),
Git blob `e1f9651c54c2cb3a9b656148d501a13ec4473477`. It retains the
upstream [MIT license](../../../Sources/SSMKit/Resources/CAN/Upstream/LICENSE.opendbc).

`scripts/generate-can-reference.py` loads only the original definition parser
and bit-extraction classes using Python's AST. Other vehicle imports and
checksum hooks are excluded explicitly; no integrity checks are claimed.
The two pinned source DBCs are parsed independently of the application's
normalized JSON generator. The Swift decoder is not used to generate expected
values.

`opendbc-reference.json` contains six invented byte patterns for each of the
28 messages, yielding 870 field expectations. Zero, all-one, alternating and
varying bytes exercise the 145 fields, including the five Motorola fields,
sign extension and negative factors. Empty message definitions remain empty.
The expectations cover arithmetic equivalence, not physical validity, source
bus, calibration, counter/checksum validity or vehicle compatibility. None of
these files are captured vehicle data, and the bytes must not be transmitted.

Regenerate with `python3 scripts/generate-can-reference.py`; check provenance
and deterministic output with `python3 scripts/generate-can-reference.py --check`.
The macOS Swift test suite consumes the fixture in `CANReferenceTests`.
