# Native OpenPort diagnostics

Choose **OpenPort 2.0** in the sidebar’s adapter menu on macOS. The **General OBD-II** profile starts with the standard 11-bit engine route at 500 kbit/s, request `7E0`, reply `7E8`. Choosing **Forester SJ** starts raw CAN reception first. The helper opens ISO-TP on the same device when a selected reading or an explicit diagnostic operation requires a request. [Forester dashboard and data sources](forester-research.md#live-forester-sj-dashboard)

The macOS CI package includes `libj2534.dylib` from [bisak/openport-j2534 0.5.0](https://github.com/bisak/openport-j2534/tree/364440ee8652035415971ab0692aa1cb80b23fae) and libusb 1.0.29. The [packaging script](../scripts/build-j2534-driver.sh) fetches the pinned sources. Installing the packaged app is sufficient for native OpenPort. Standalone microSD logging runs on the adapter firmware using the configuration prepared by the app.

## Architecture

```mermaid
flowchart TD
    A["Native SwiftUI views"] --> B["OBDSession serial queue"]
    A --> R["Forester CAN broadcast reader"]
    R --> D
    B --> C["DiagnosticOBDClient · shared request budget"]
    C --> D["J2534DiagnosticTransport · helper IPC"]
    D --> E["Supervised helper process"]
    E --> F["CJ2534 · native ABI"]
    F --> G["Pinned OpenPort J2534 driver"]
    G --> H["OpenPort and vehicle"]
    D --> J["Local request and trace journal"]
```

`OBDClient` is the common interface needed by the inherited dashboard, code reader and logger. Its existing ELM implementation retains the original serial, Bluetooth and network behavior. `DiagnosticOBDClient` implements those functions directly in diagnostic bytes. It never sends AT commands and does not wrap OpenPort in an ELM emulator.

The lower `DiagnosticTransport` interface carries an explicit request ID, response ID, bitrate, address width, payload and timeout. It does not restrict service IDs. Standard OBD, UDS and suitable Subaru-specific service clients can use the same packet path. This distinction matters: implementing a generic transport does not establish that a particular ECU supports a service or that its OEM data definitions are known.

The Swift transport supports classic ISO-TP payloads of 1–4095 bytes. The C bridge separately validates the driver's 4128-byte J2534 buffer, including its four-byte address. Larger ISO-TP formats require an explicit implementation extension; they must not be silently truncated. Request/reply IDs are always supplied independently. There is no automatic `request + 8` rule for unfamiliar modules.

The default helper uses one native device. The pinned driver's `PassThruOpen` ignores `pName`, so the UI presents a single OpenPort option and asks for only one connected unit. It does not imply that selecting a macOS serial path selects a particular OP2. No clone firmware update procedure is included.

## Driver isolation and faults

The app launches `subiescope-diagnostics-helper`, which alone loads `libj2534.dylib`. The native bridge uses the pinned driver's native `long`/`unsigned long` ABI. On a 64-bit Mac, this is not interchangeable with a packed Windows structure containing 32-bit integer fields.

All requests are serialized. The bridge switches exact receive/flow-control filters when an endpoint changes, discards bounded pre-request traffic, validates native counts and lengths, ignores transmit notifications and incomplete first-frame notifications, and retains complete data returned alongside documented partial-read statuses. A matching `7F <service> 78` response keeps waiting within the original absolute deadline; it does not resend the request or extend the deadline indefinitely.

The parent process uses bounded, nonblocking pipe operations and a monotonic deadline. Default startup budget is eight seconds. Exchanges use their explicit timeout plus 350 milliseconds of helper overhead; normal close has a two-second budget. The app status property has a separate short-lived lock, so reading connection state never waits for the driver's transaction lock.

A helper crash, deadline, invalid IPC or malformed transport result ends that session. The parent terminates only its owned helper and records the fault. The fault path does not call the vendor's close, disconnect or reset routines and does not automatically reconnect. A fresh session requires an explicit connection action. In-process ownership is shared with the legacy OpenPort SSM path, so switching modes cannot open a second owner before the previous connection releases the cable. Closing a healthy session does call the driver's ordinary close sequence, and the driver's ordinary initialization/close can reset or initialize the adapter. Isolation protects the application from a blocked call; it does not prove that an OP2 clone's firmware or a vehicle ECU cannot hang.

Calls that have not started can be cancelled in the session queue. An already executing driver request remains subject to the watchdog. Stopping or dismissing ECU Tools does not enqueue another request or update the UI from a stale response. Connection generation checks prevent an earlier connection task from overwriting a newer connection or disconnect.

## Live readings

Standard polling and explicit reads share a 200 ms minimum interval. In the mixed Forester session the interval starts at completion of the previous exchange, so the actual rate falls with slower replies. This is a conservative software budget. Vehicle-specific limits require measurement.

The native polling scheduler reads one due PID per queue turn. Fast PIDs have a nominal 0.2-second due interval and slow PIDs a two-second interval, subject to the shared budget and the number of selected values. A selection of many PIDs necessarily reduces the per-value rate. Each completed reading is published immediately, instead of waiting for a whole group to finish.

**Settings → Diagnostic Data → Group engine charging readings (experimental)** enables an optional factory-read group for ECM 12002 on OpenPort. When two or three reviewed gauges are due together, battery terminal voltage, battery current and alternator duty can share one physical `0x22` request. The request fits one classic ISO-TP frame. The client checks every returned DID and its expected data length before publishing the group at its reception time. A group-level rejection due to format, response size or range, or a well-formed partial reply, returns the rest of the connection to individual reads. Transport failures and malformed replies follow the normal fault path. The default is individual reads. The common request pacing and the factory gauges' two-second polling interval apply in both modes.

Each measurement has its reception time. An unpolled cached temperature is not inserted as a new temperature measurement into the next RPM sample. The app retains the last visible value, while chart points are added only for newer measurement times. Sparse CSV rows leave unmeasured values blank and use the completion time of the acquisition frame; the raw journal retains packet reception timestamps. Guided recipes and offline analyses use a separate context snapshot with original per-value times, carried-value markers and a five-second age bound. Carried values are not counted as additional observations in statistics or written into raw CSV rows. Derived values are recomputed only when an input changes and all their required input timestamps are within five seconds. Those are software freshness rules, not a guarantee that all inputs were sampled simultaneously by the ECU.

The native polling loop stops on a failed request. The mixed Forester profile can skip a reading that the ECU explicitly reports as unsupported. A receive backlog found before sending pauses diagnostic polling and leaves the passive CAN stream available. **Resume diagnostic polling** resumes it explicitly after the issue is investigated. The older ELM path retains its own polling behavior.

## ECU Tools

With a native OpenPort connection, open **Trouble Codes → Results → ECU Tools…**. A qualified factory channel in **Blocks** can also open the tool for that channel. It shares the connection's I/O queue and pacing budget.

- Enter the documented request and reply addresses for the selected module.
- **Read Once** sends one `22` request for the specified two-byte identifier and validates the exact `62` + identifier prefix.
- **Monitor** repeats that read at the selected interval after each completed request. Stop, a connection change or an error ends the loop.
- **Read Module Codes** sends `19 02 FF`, validates `59 02`, and shows the status availability mask plus complete three-byte DTC/fourth-byte status records. It retains raw codes rather than guessing an OBD `Pxxxx` label. A module may reject this UDS subfunction; support has not been established for every Subaru module.
- **Import Definition** loads one explicit Mode 22 `DiagnosticCommandDefinition`. One response can supply several independently named values, including packed flags, signed numbers, 24-bit IDs and null sentinels. Importing does not transmit a request or mark the formula verified for this ECU.

The imported definition is decoded only after exact reply-address and prefix checks. Definitions include source attribution, optional pinned revision, model/year/ECU/calibration applicability and verification evidence. Conflicting formulas are distinct variants; no automatic merge chooses one by DID alone. See [the definition model](diagnostic-definitions.md).

The transport supports other service bytes without a whitelist. Exposing an actuator test, adaptation, coding operation or programming workflow requires an ECU-qualified procedure, its state transitions and positive/negative response semantics. These are not fabricated from a service number or a matching model year.

## Local journal and privacy

Each native connection writes a new JSONL journal under `~/Library/Application Support/SubieScope/Diagnostics/`, with private directory/file permissions. It records a command before transmission, native API before/after events, raw transmitted/received bytes, helper stderr and a terminal fault when applicable. Adapter and host reception timestamps are retained separately.

**The raw journal can contain a VIN or other identifying ECU data.** ECU Tools provides **Show Session Journal in Finder**. Journals are local and are not automatically attached to diagnostic reports or uploaded. The ordinary traffic observer hides standard VIN replies. Review a journal before deliberately sharing it. Synthetic fixtures and public upstream source data are the only diagnostic bytes in the repository's tests.

## Vehicle compatibility

The General OBD-II profile discovers the engine’s supported standard PIDs. The Forester SJ profile can combine multiple broadcast readings with selected, addressed diagnostic reads. Exact ECU, calibration and market applicability matter for interpreted factory channels. Local XML supplies the factory monitor definitions. The read-only native interface exposes module identification, targeted reads and diagnostics. The availability of an active OEM menu does not execute its procedure. [Diagnostic definition model](diagnostic-definitions.md) · [Forester signals and recording](forester-research.md)

## OpenPort microSD recording

Use **Recorded Logs → Logs → Prepare OP2 microSD…** or the bundled CLI to
prepare a short standalone voltage test in an existing folder or the mounted
card root:

```sh
/Applications/SubieScope.app/Contents/MacOS/subiescope-cli microsd prepare-adc /path/to/folder
```

This writes the bundled [ADC-only profile](../configs/adc-only/logcfg.txt) as `logcfg.txt` and preserves existing files. The profile samples pin 16 and scales millivolts to volts. Standalone logging uses the adapter's firmware with USB disconnected. Eject the prepared card volume before disconnecting USB. The first supervised test on the target adapter should retain the emitted CSV, any parser output and the elapsed time for comparison with the CSV time scale.

## References

- [OpenPort J2534 v0.5.0 source](https://github.com/bisak/openport-j2534/tree/364440ee8652035415971ab0692aa1cb80b23fae): native ABI, device discovery, driver lifecycle and transport.
- [udsoncan ReadDTCInformation implementation](https://udsoncan.readthedocs.io/en/latest/_modules/udsoncan/services/ReadDTCInformation.html): a primary implementation reference for UDS subfunction/record structure; no ECU-specific compatibility inference.
- [macOS interface audit and Apple sources](macos-interface-audit.md).
- [CI, source pins and packaging](ci.md).
