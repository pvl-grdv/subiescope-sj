# Python command-line tools

Use Python 3.10 or later from the SubieScope checkout. `SUBARUKIT_DATA_ROOT` points to an optional local evidence archive. The `ssm4` command takes its decoded regional database from `--db`, `SUBIESCOPE_SSM4_DB` or the current directory, in that order. The normal offline suite uses checked-in test fixtures.

```sh
python3 -m subarukit doctor --parameters
python3 -m subarukit ssm4 --db /path/to/NA/DB --export /tmp/catalog.json
python3 -m unittest discover -s Tests/Python -v
```

Open the exported JSON or select the decoded XML with **Settings → Diagnostic Data → Choose SSM4 Data…**. Browse factory parameters in **Blocks** and descriptions in **Trouble Codes → Reference**. The [OBDb definitions](../data/obdb/README.md) are CC BY-SA 4.0. The [OpenDBC source data](../Sources/SSMKit/Resources/CAN/README.md) is MIT.

### Export an archived diagnostic session for the macOS app

From the SubieScope checkout, pass completed, labelled diagnostic exchange logs from the same vehicle in capture order. The offline exporter writes a portable snapshot to standard output.

~~~sh
python3 -m tools.research.export_diagnostic_snapshot --vehicle "Test vehicle" \
  /path/to/readings/events.jsonl /path/to/freeze/events.jsonl > session.json
subiescope-cli snapshots open session.json --modules
~~~

Use **Recorded Logs → Diagnostic Snapshots → Import Snapshot…** to keep a copy in the app. The exporter retains the response address, read time, source line, request and reply for each report. Supply a display name with `--block ID=NAME`. UDS trouble codes retain all three bytes and the recorded status. Use `--sae16-block ID` only when the source confirms the SAE interpretation of the lower two bytes for that route. A freeze-frame report uses the time the ECU was read. The original recordings provide the evidence for the event itself.

### Compare passive CAN and ATF on one OpenPort

The `coexist` research command uses two J2534 channels on one OpenPort
session. It records a raw-only baseline, a window with both channels idle,
and a window with up to four read-only TCM temperature requests two seconds
apart. This is for the Forester SJ NA MY2017 TCM family 12022 route.
Keep the vehicle parked with ignition on and engine off. Close the macOS
app and other diagnostic clients first. Remove the microSD while the
adapter is disconnected from USB and OBD.

~~~sh
python3 -m subarukit coexist --confirm-500k --output /path/to/new-capture
python3 -m subarukit summarize /path/to/new-capture --json
~~~

The capture retains `frames.log`, `samples.csv` and the native exchange
journal. Compare frame rates and adapter timestamp gaps for IDs `140` and
`0D4` across all three windows. A completed capture and valid ATF responses
alone do not establish continuous reception. The command stops on driver
or response errors without sending another request.

### Compare raw CAN and charging readings on one OpenPort

Use the charging preset on a parked Forester SJ NA MY2017 whose engine ECU has
already identified as family 12002. Close SubieScope and other diagnostic
clients. Keep the vehicle parked and the electrical load steady throughout
each capture. Record the engine state and actual accessory settings in the
note. Use a new output directory for each condition.

~~~sh
python3 -m subarukit coexist --preset charging --confirm-500k --confirm-parked-12002 \
  --note "Parked stationary check" --output ./charging-check
python3 -m subarukit summarize ./charging-check --json
~~~

The first five seconds are raw CAN only. The next five add an idle ISO15765
channel. During the final 13 seconds, the tool requests ECM terminal voltage
(`1321`, V), battery charge/discharge current (`1322`, A), and commanded
alternator duty (`10B2`, %) along with the alternator control mode (`1137`).
Each of the four channels is read three times, with at least one second
between writes. The CSV preserves the raw mode code. Passive CVT fluid
temperature stays in frame `368`.

For each accepted measurement, `samples.csv` includes the raw reply and the
adapter's TX-completion and reply timestamps in microseconds. Compare
`adapter_timestamp_us` with the surrounding raw frames in `frames.log` on
that same clock. The 32-bit clock wraps every 71.6 minutes. CSV `utc` marks
arrival at the journal writer. Keep the original timestamps and payloads
when comparing across channels. The summary includes frame counts and gaps
for `140`, `0D4`, `362` and `368` by phase.

Wheel movement, loss of those raw streams, low or high adapter supply, a
receive overflow, a busy queue before sending, or a missing or invalid
diagnostic reply stops the run. The journal and any earlier samples remain
available. Simulated tests cover the preset, its timing and output files.
