# Forester SJ offline CAN profile

The two original DBC sources and MIT notice in `Upstream/` were fetched from public
`commaai/opendbc` at commit `341fb3d99334f1245018d89ca6aae981f07a63ae`.
`source-manifest.json` records exact upstream URLs, Git blob hashes, SHA-256 and byte counts.
Regenerate or check with `python3 scripts/generate-forester-can-profile.py [--check]`.
The macOS application reads the JSON directly and requires no Python installation.

The upstream Forester Pre-global profile covers model years 2017–2018. Its 28 messages
and 145 signal definitions include unknown fields, counters and checksums; these are
not 145 verified SSM4 measurements. `CVT_Ratio` (0x149) and `Fuel` (0x362) have no decoded
fields. Unspecified units remain unspecified. Declared ranges are retained without
clamping or treating plausible values as proof of calibration.

Broadcast message IDs are not diagnostic ECU request addresses. Recorded interface
names stay separate; openpilot harness bus numbers do not establish an OBD pin map.
The decoder requires exact DLC, reports mismatches and unknown IDs, and performs no
checksum validation, control, transmission or vehicle discovery.

The importer retains an exact bounded prefix of complete frames, with explicit limits
and truncation reasons. Its observations are sparse and preserve the original decimal
timestamp. Replay uses actual retained observations and their ages; chart rendering may
separately reduce points. No missing measurement is fabricated or forward-filled.
