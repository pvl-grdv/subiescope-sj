# Forester CAN recordings and diagnostic candidates

The macOS app uses public Forester definitions to decode recorded and live
broadcast frames and to inspect diagnostic candidates. Vehicle compatibility
is assessed separately for each signal and ECU.

## Data sources and entry points

| Data | Entry point | Meaning |
|---|---|---|
| Recorded broadcast CAN | File → Open Recording… (⌘O) | Replay gauges and inspect observations and frame quality using the Forester SJ map |
| Live Forester dashboard | Adapter → OpenPort 2.0 → Vehicle profile → Forester SJ | Combine supported broadcast gauges and selected diagnostic readings on one dashboard |
| Combined CAN session | Logger → Record | Save original CAN frames, diagnostic events and optional selected telemetry in one set of companion files |
| Factory comparison sets | Checks → CAN Comparisons → Read Once | Read charging, CVT fluid temperature or brake control on an identified MY2017 Forester ECU and display recent companion CAN frames |
| Factory tire pressures | Dashboard → Tire Pressure → Open Check | Read four numbered slots once through Checks → Tire Pressure and show the timestamped readings on the Dashboard |
| Prepared factory recordings | Checks → CAN Read Sets | Record one selected module or all 15 in one raw CAN and diagnostic event session |
| Mode 22 diagnostic candidates | Trouble Codes → Results → ECU Tools… | Select one explicit request/reply route and definition, then choose Read Once or Monitor on a connected OpenPort |
| Standard OBD live data | Adapter → OpenPort 2.0 → Vehicle profile → General OBD-II | Discover the engine’s supported PIDs and request standard diagnostic readings |
| Factory charging parameters | Checks → Battery & Charging | Read Once checks the engine identity and reads charging channels from the selected local XML profile |
| Live charging gauges | Blocks → Engine → select a charging parameter → Add to Dashboard | Battery terminal voltage, battery charge/discharge current and alternator duty after the ECU is identified |

Broadcast arbitration IDs identify individual CAN frames. Mode 22 identifies
a data item within a request to a particular ECU, and the OpenPort helper
returns its reassembled ISO-TP response. Keep the diagnostic path for readings
such as ECM battery current and alternator duty, ABS diagnostic values and
TPMS candidates. The passive Forester gauges and offline file importer need
no diagnostic requests. The diagnostic registry retains separate source IDs.

## Tire pressure check

Choose the local North American MY2017 SSM4 XML in Settings and connect with
OpenPort 2.0 using the Forester SJ profile. Drive normally to wake the
sensors. Keep ignition on after parking, then choose **Checks → Tire Pressure →
Read Once**. SubieScope checks the vehicle profile, waits for a fresh
stationary wheel-speed frame, and identifies TPMS family 12071 before reading
the two four-byte groups for sensor state and pressure. Each pressure is shown
in kPa and bar. A zero reply produces an unavailable reading. The four slot
numbers are the ones used by the module. Physical corner assignments require
independent confirmation. The last result is available offline in the
diagnostic snapshot.

## Recorded CAN workflow

For synchronized plots, channel sets, interval statistics and comparisons with recorded factory replies, see [Data Monitor](data-monitor.md).

Open a text recording in classic candump compact format:

```text
(1.000000) can0 140#0000E80300000000
(1.010000) can0 0D4#6400C8002C019001
```

These bytes are invented arithmetic examples, not captured vehicle messages.
They have no checksum, physical or vehicle validation and are never transmitted
by this viewer. Compressed archives, openpilot `rlog`, CAN FD, RTR and diagnostic
adapter journals are not supported as decodable input in this first version.
Unsupported records are counted separately where their format is recognized.

When the dashboard is offline, **Open Recording…** opens the file in **Recorded Logs**. For a side-by-side comparison, use **File → Open Recording in New Window…** or a recording’s context menu. Each window has its own cursor and playback speed. In the Signals graph, Space plays or pauses and the arrow keys move between recorded observation times when the graph has focus.
Choose **Gauges** to watch several signals together. **Play**, the speed menu
and the timeline also control the cursor on the **Signals** tab. Gauges use
the latest valid observation on that bus for up to 500 ms of recorded time
for fast signals. The limits for door state (`0x374`) and the instrument
cluster units flag (`0x6D1`) are 2.0 and 2.4 seconds respectively.
The supported Forester channels reuse the Dashboard scales. Other signals
with a declared numeric range also have a needle. Status values and fields
without a scale use a readout. Each gauge identifies its bus and CAN ID,
and the source file can be replayed with OpenPort unplugged.

**CVT Gear Code** and **CVT Gear 2 Code** are available on the Dashboard and
in CAN replay. They show the distinct four-bit `Gear` and `Gear_2` fields of
`0x148`. Shift selector position remains a separate reading. The two codes can
change at different times and are displayed as integers. Their relationship
to the transmission’s mechanical ratio is unconfirmed.

Choose a signal by its source interface, message and original DBC field name.
The chart uses real observations. Its cursor reports the last observation at
or before the selected time, together with its age. A frame from another ID
does not refresh that value's timestamp. Missing data is not replaced by zero.
Clock reversals are reported; retained points are ordered by timestamp with
input order preserved for ties. Original timestamp text remains available for
export because a floating-point epoch timestamp can round small intervals.

**Export Signal CSV…** saves the selected field's decoded observations for
the current window, with source identity, raw value and recorded timestamp.
The CSV includes the source filename, whether the export covers a portion
of the capture, stop reasons, line range and retained frame and observation
counts. Private directory paths are omitted.

Under **Frames & Quality**, select an inventory row and choose **Browse Raw
Frames…** to read its original timestamps, source line numbers and payloads.
Pages contain up to 250 matching frames from the current window, including
unknown IDs and length mismatches. Each row selects a bus, ID width and
payload length. Standard and extended IDs remain distinct. The byte picker
plots values from 0 to 255 against their original source lines on that page.

To stream raw classic data frames from the entire file as CSV, use
`subiescope-cli recording frames frames.log`. Add `--id 362` for a standard
ID or pass eight hex digits for an extended ID. `--bus` and `--dlc` further
filter the export. CSV preserves file order and the original timestamp text.
Unsupported and malformed records remain in the source file.

`subiescope-cli recording thermal frames.log` and
`subiescope-cli recording brakes frames.log` read all windows and report
sample counts and ranges for the full file. Add `--json` for the same summary
as JSON or `--csv` for the observations, with one header and the source
timestamps and line numbers. CSV follows source window order and sorts
observations by time and source line within each window.

### Bounded import and rendering

Import streams the source file in 64 KiB chunks outside MainActor. Default
limits are 250,000 admitted classic data frames, 64 MiB of input, 500,000
decoded observations, 512 distinct series, 1,024 inventory entries and 512
bytes per input line. Inventory retains at most three payload examples per
interface/ID/format/DLC key. These limits apply to one window at a time.
**Next Window** continues from the first unprocessed line and **Previous
Window** returns to an earlier section. Original timestamps and line numbers
span the file, while elapsed time, gauges and quality counts describe the
current window. A frame that would exceed a limit moves intact to the next
window. Keep the source file available and unchanged during playback.

The chart renders a bounded selection of actual points from the retained
series, preserving extrema within its display buckets. It reports displayed
versus retained point counts. Cursor lookup and CSV export use the retained
observations, not that display reduction. The file on disk is not modified.

The viewer loads large recordings sequentially, keeping the current window
and the locations of earlier windows. Parser counts cannot establish how many
frames the recording device lost before it wrote the file.

### Profile, lengths and units

The base map comes from the public [commaai/opendbc source at
341fb3d99334f1245018d89ca6aae981f07a63ae](https://github.com/commaai/opendbc/tree/341fb3d99334f1245018d89ca6aae981f07a63ae).
Upstream `values.py` maps Forester 2017–2018 preglobal to
`subaru_forester_2017_generated`. Its two source DBCs, exact Git hashes, MIT
notice and deterministic normalized JSON are bundled under
`Sources/SSMKit/Resources/CAN`.

The upstream map has 28 messages and 145 fields, including five Motorola and 140 Intel
fields. The decoder preserves signedness, exact source scale/offset values,
declared ranges and explicit enum labels. It never infers a physical unit from
a field name. Empty unit strings remain unspecified. Declared range excursions
are flagged, not clamped. Source `[0|0]` bounds are treated as unspecified;
the original metadata remains present.

Payload length must match an explicitly accepted length for the selected
message definition. Other lengths remain in **Frames & Quality** as
mismatches. The importer keeps standard and extended IDs and different
interfaces separate.

The Forester SJ profile accepts seven bytes for `0x0D3` and two bytes for
`0x150`, as observed in the
[published MY2017 CAN-LOG corpus](https://doi.org/10.11583/DTU.24805506.v1).
Both also retain the upstream eight-byte definition. The same source fields
fit entirely within the shorter layouts. **Frames & Quality** identifies
the short layout. The two `0x150` fields are uncalibrated byte values.

`subiescope-cli recording brakes frames.log --csv` exports time-stamped
brake flags, counters and raw pedal and pressure fields. Use `--json` for
per-signal sample counts and ranges. Both read the same Forester profile as
the offline viewer.

`CVT_Ratio` (`0x149`) and `Fuel` (`0x362`) have no signal definitions in the
pinned source. The combined map adds requested engine RPM to `0x149`. The
`0x362` payload remains available as raw bytes. The Charging comparison shows
the byte 6 estimate (0.064 V per count) beside its original value. The scale
was compared with ECM voltage while parked and with adapter supply voltage
during a drive. The source and exact calibration of the broadcast remain open.
Counter progression and checksum validation are outside the current decoder.

## Diagnostic candidate workflow

The separate catalog adapts [OBDb/Subaru-Forester at
dc607d172e52c4d575463457e0ff19828b982e0a](https://github.com/OBDb/Subaru-Forester/blob/dc607d172e52c4d575463457e0ff19828b982e0a/signalsets/v3/default.json).
Its data and source fixture retain CC-BY-SA-4.0 attribution, license and a
description of the normalization. The application decoder is independently
written code under the repository's code license.

| Group | Request → reply | Commands / signals |
|---|---|---:|
| CVT / AWD | `7A3 → 7AB` | 17 / 17 |
| ABS | `7B0 → 7B8` | 5 / 5 |
| TPMS | `753 → 75B` | 2 / 8 |

Every selected command has an explicit source reply address. No address is
inferred as request ID plus eight. The catalog remains separate from the
inherited merged extended-PID definitions, so conflicting formulas are not
silently replaced. Upstream `dbg` / `dbgfilter` conditions are preserved as
research status and never converted into positive MY2017 compatibility.

Selecting or importing a definition sends nothing. After an explicit native
connection, Read Once requests the selected DID; Monitor repeats only that
read through the existing shared serial queue and request budget. TPMS sensor
identification is Read Once only. Source `freq` metadata does not authorize an
automatic polling schedule. Three pressure fields with unit `unknown` stay
unknown; an unusual upstream eight-bit ratio definition is preserved rather
than guessed into a different formula.

A positive reply establishes communication with that route. It does not
automatically match the formula to the connected ECU. Establish the module's
identity/calibration and compare against an independent reading before
promoting a research definition into a supported vehicle profile.

The TPMS pressure candidate returns four values in one response. The separate
factory read uses the numbers defined by the matching regional SSM4 catalog.
Wheel positions require independent sensor identification.

## Live Forester SJ dashboard

For the Forester NA MY2017 with the matching local SSM4 engine definition,
the charging gauges appear after identifying the ECM in **Blocks**. Select
**Add to Dashboard** beside a parameter to add a needle gauge and share the
diagnostic request budget. Current above zero shows charging the battery.
Alternator duty is the control command in percent. The High / Low mode remains
a status in **Checks → Battery & Charging**.

On macOS, disconnect any current session, choose **OpenPort 2.0** in the sidebar’s adapter menu, and
select **Vehicle profile → Forester SJ**. The live gauges and the offline CAN
viewer share one map. Base definitions for the 2017–18 SJ supply measured
engine RPM from standard CAN ID `0x140` and estimated road speed from the
four wheel speeds in `0x0D4`. The front left, front right, rear left and rear right
wheel speeds are also individually selectable in Dashboard and Logger. Each
uses the same 0.0592 km/h scale as the average and has its own CSV column.
The same base map defines two light-switch
indications in `0x152` (Stalk). Both fields describe the switch position. Actual illumination
and electrical load require independent measurements.

| Dashboard and Logger | Field in the recorded CAN viewer | Broadcast source |
|---|---|---|
| Parking Light Switch | `Runlights` | `0x152`, byte 7 bit 2 (DBC start bit 58) |
| Headlight Switch | `Headlights` | `0x152`, byte 7 bit 3 (DBC start bit 59) |

Add individual wheels and switches with **Dashboard → Add Gauge** or select
them in **Logger**.
A switch reads 0 (off) or 1 (on) for a fresh frame and clears when stale.

The engine and transmission signals below are specific to the North American
MY2017 FB25/TR580. Their interpretation on other SJ variants requires
separate validation. Matching a broadcast ID alone cannot establish
the vehicle's market or powertrain. For another or unidentified vehicle,
**General OBD-II** discovers its supported standard engine PIDs. Offline CAN
Capture always uses the Forester SJ map. For captures from an unidentified vehicle, use
the frame bytes and timestamps until the source of each signal is established.

| Display | Broadcast source | Unit or interpretation |
|---|---|---|
| Engine oil / coolant temperature | `0x360`, bytes 2 and 3 | °C, each independently unavailable at raw `FF` |
| CVT fluid temperature | `0x368`, byte 3 | °C reported by the TCM. A displayed 80 °C may also be its substitute value in a sensor fault. |
| CVT gear | `0x148`, byte 6 low nibble | Virtual step 1–6 while the selector code in byte 0 indicates D. Other codes leave the gear blank. |
| Requested engine RPM | `0x149`, byte 2 | Request from the transmission, which may be present when actual RPM is zero |
| Cold shift-pattern request | `0x360`, byte 6 bit 3 | Engine requests a shift pattern for cold coolant |
| AT OIL TEMP command | `0x368`, byte 1 bits 7–6 | Transmission requests lamp on for the encoded state `01`. Lamp illumination is independently observable at the cluster. |

For the cold-shift and lamp commands, compare asserted states with an independent vehicle observation. Byte and bit numbering starts at zero.
A missing channel keeps its own gauge blank, and a gauge clears when its source
stops updating for 500 ms. Temperatures and speed follow the unit preference.

Choose **Add Gauge** in Dashboard. A source label identifies broadcast, standard
OBD-II and factory SSM4 readings. On the NA MY2017 FB25 CVT, you can put
broadcast CVT fluid temperature and an engine fuel-trim gauge on the same screen. Measured engine RPM, coolant and engine oil use the
profile's broadcasts where available. Wheel-mean speed and the standard OBD
vehicle-speed PID are distinct measurements. An explicitly chosen factory
reading keeps its own diagnostic source.

CVT Gear and CVT Fluid Temperature are included in the Forester SJ Dashboard
layout. An existing layout gains any missing CVT gauges once. They can then be
moved or removed. Read tire pressure with the matching North American MY2017 SSM4
catalog selected. After a drive, park with the ignition still on and use
**Read Once** in the tire pressure check. The dashboard displays the latest
result for that connection with a timestamp. Unavailable slots show a dash.
The two factory reads verify the TPMS response route and use the ECU’s four
slot numbers. The dashboard does not start TPMS polling.

The Forester session opens a raw 500 kbit/s channel first. With only broadcast
gauges selected, opening the dashboard sends zero ECU requests. The first
selected diagnostic read opens ISO-TP on the same OpenPort. The helper
continues delivering broadcast frames while it waits for an ECU reply. Removing
the last requested gauge stops dashboard polling. During recording, checked
diagnostic channels in **Logger** also contribute requests. Explicit operations
such as **Identify ECUs** can initiate their own requests. Native diagnostic
polling waits at least 200 ms after each diagnostic exchange before the next
request. Broadcast reception continues during this interval.

The read-only dashboard stops on an invalid adapter voltage or a value outside
10.5–16.0 V. Three successive decreasing readings with a total drop of at
least 0.15 V also stop the session if any of the three is outside the normal
charging range of 13.4–14.9 V. This check uses the measured supply directly.
The helper stops on overflow or transport failure. The controller may still acknowledge bus traffic while receiving
broadcasts. The pinned driver reports that firmware 1.17.4877 accepts and
ignores SNIFF_MODE. [OpenPort protocol notes](https://github.com/bisak/openport-j2534/blob/364440ee8652035415971ab0692aa1cb80b23fae/docs/PROTOCOL.md)

The Forester SJ Dashboard and Logger also offer steering angle, brake-light and
brake-pedal flags, selector position and the left and right turn-signal flags.
The selector uses the source labels when defined and preserves the raw code in
the recording. The offline gauges allow two nominal periods for the known slow
`0x374` and `0x6D1` frames. The fast signals still expire after 500 ms.

### Record and reopen a combined CAN session

Start **Record** in **Logger** with the Forester SJ OpenPort profile. The
recording saves a `.can.log` file for received classic CAN frames and an
`.events.jsonl` journal for diagnostic requests, replies, timeouts and marks.
The next adapter read or diagnostic exchange starts supplying raw batches to
the recorder, so an exchange already in progress stays outside the capture.
Select Logger channels to also write a telemetry CSV. A blank CSV cell means
that channel supplied no new sample on that row. **Mark Event** adds a label
to the session while it records. Existing files stay readable after an
adapter fault or interruption.

In **Recorded Logs**, use **Open CAN Capture**, then **Session Events**. The
event table displays host elapsed time and any CAN timestamp. A clock anchor
relates the adapter clock to the host clock. The viewer marks an estimate
with `≈` when a nearby anchor can be used for a host-timed event. A selected
event within the open CAN window can move the playback cursor. Keep both files
together to reopen the capture and journal.

For offline inspection of either companion, run
`subiescope-cli recording session FILE --json`. This counts raw frames and
events, and reports whether a stop, fault or incomplete journal was recorded.
`subiescope-cli recording frames FILE` exports the classic frames without a
profile or a live adapter.

### Compare selected factory readings

Choose a local MY2017 North American Forester SSM4 XML installation and the
Forester SJ OpenPort profile. **Checks → CAN Comparisons** uses the current
vehicle profile and confirms the ECU on its known route before the explicit
**Read Once** action runs the selected set. Plan definitions can be inspected
offline with `subiescope-cli catalog comparisons --source PATH --json`.

- **Charging** reads terminal voltage, battery charge/discharge current,
  alternator duty and alternator control mode. The comparison shows the raw CAN byte
  and its estimated voltage.
- **CVT Fluid Temperature** reads factory ATF temperature and shows the
  corresponding recent `0x368` observation when present.
- **Brake Control** reads the brake-light switch and pressure sensors from
  ABS/VDC. The `0x0D3` status and `0x150` payloads remain separately attributed
  CAN observations. The two `0x150` bytes have no calibrated pressure units.

### Record the prepared factory read sets

Choose the local North American MY2017 SSM4 XML in Settings, connect with
**OpenPort 2.0 → Forester SJ**, then open **Checks → CAN Read Sets**. Park in
P with ignition on and choose **Record Selected Block** or **Record All
15 Blocks**. Each set performs one pass of reviewed Data Monitor reads.
The selection covers ECM, CVT, ABS/VDC, EPS, BIU, A/C, Combination Meter,
Multi-function Display, TPMS, EyeSight, both rear radar modules, Occupant
Detection, SRS, and Telematics.

Each run checks the VIN against the local SSM4 profile and gets a fresh
SSMID on the selected route. Factory identity masks are checked when the
local catalog provides them. The route must resolve to one named family
in that profile. Fresh stationary wheel speeds and adapter voltage are
checked before transmission. Unsupported readings and skipped identities
are included in the results. Motion, loss of fresh wheel data, cancellation,
or a transport or decoding failure stops the run and preserves the data
already written.

The companions share one OpenPort session. The `*.can.log` file contains
raw CAN in candump format. The `*.events.jsonl` records request and response
bytes by transaction ID, route and timestamps, plus the decoded results,
skips and refusals. The file includes the adapter clock mapping needed
to pair diagnostic responses with raw frames. **Show Recording in Finder**
reveals both files. Open the CAN companion in **Recorded Logs → Open CAN
Capture**, then choose **Session Events → Module Results**. Select a block
to see its status counts and individual readings. Select a row for the
recorded text, route and reply bytes. **Move Playhead to Event** aligns the
open CAN window with that reading when its timestamp falls in the window.
Older recordings identify requests by family and hexadecimal DID. New
recordings also save the title. Reviewing either format works offline.

After a failed module pass on an open connection, the dashboard pauses
diagnostic polling. Check the reported cause before choosing **Resume
diagnostic polling** on Dashboard. Passive CAN reception can continue.

The packaged CLI uses the same definitions and transport.

```sh
subiescope-cli recording session ./forester-modules.events.jsonl --reads --json
subiescope-cli read-sets list --source "$SSM4_DB"
subiescope-cli read-sets capture --source "$SSM4_DB" --family 12022 \
    --output ./forester-cvt --confirm-parked
subiescope-cli read-sets capture --source "$SSM4_DB" --all \
    --output ./forester-modules --confirm-parked
```

Use the decoded local SSM4 folder or its regional `VehicleSystem.xml` for
`SSM4_DB`. The **list** command works offline and supports `--json`.
The offline **recording session** summary counts each module result status.
Add `--reads` for the individual results in journal order. The summary reports
`interrupted` when files closed normally but a marked module pass stopped early,
`faulted` on a recorded fault, and `unterminated` for a missing stop or partial
last event without a recorded fault. Check the per-read statuses even on a
complete run. A block can reject individual readings.
Release the adapter in the app before using the CLI. Use a new output
base for each capture. Ctrl-C closes the files with the recorded data.

## Reproducibility and acceptance evidence

```sh
python3 scripts/generate-forester-can-profile.py --check
python3 scripts/generate-can-reference.py --check
python3 scripts/generate-diagnostic-candidates.py --check
swift test --filter CAN
swift test --filter DiagnosticCandidateCatalog
```

The CAN oracle fixture is independently generated by the original pinned
opendbc parser and bit extractor from the original DBC files: 168 synthetic
frames and 870 field expectations. It tests arithmetic against upstream code,
not a roundtrip through this implementation's own encoder. Other tests cover
strict DLC, sparse timestamps, unknown IDs, bounded import and cancellation.
None of the public fixtures contain private captures or vehicle identity data.

The macOS workflow checks generated sources, compiles and tests the application,
then uploads a verified app archive only after the packaging and test gates
succeed. Its final run result is the evidence for that exact source commit.
Compilation, package verification and offline tests do not replace a physical
Mac UI review, Instruments profiling or an adapter/vehicle test.
