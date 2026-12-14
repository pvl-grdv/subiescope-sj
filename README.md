# SubieScope

![SubieScope dashboard in the upstream demo](docs/screenshots/dashboard.png)

SubieScope displays Subaru live data, records trips, reads trouble codes and opens saved results offline. The native macOS app includes a command-line client. This project builds on [SubieScope by Marvin Visser](https://github.com/marvin-socialista/subiescope), [FreeSSM](https://github.com/Comer352L/FreeSSM) and [RomRaider](https://github.com/RomRaider/RomRaider).

## Connect and record

With one OpenPort 2.0 attached, choose **OpenPort 2.0** in the sidebar’s adapter menu, select the vehicle profile and press **Connect**. **General OBD-II** discovers the engine’s supported standard measurements. **Forester SJ** combines broadcast CAN signals with requested diagnostic values. Its base CAN definitions cover 2017–2018 Forester SJ. The additional thermal signals apply to the North American MY2017 FB25/TR580 powertrain. Check applicability before using a signal on another variant.

Choose **Dashboard → Add Gauge** to arrange readings as dials, numbers, bars or trends. The source label shows how each measurement is obtained. While only broadcast gauges are selected, the Forester dashboard listens without requesting measurements. Adding a diagnostic gauge starts paced requests on the same adapter. During recording, the channels selected in **Logger** also participate. Mixed trip CSVs preserve each channel’s observation time and leave a cell empty when that channel has no new value. [Dashboard, CAN source definitions and recording](docs/forester-research.md)

Use **Demo Car** in the adapter menu to explore the app offline. The legacy SSM cable is available under **Settings → General → Other connections**. For a Bluetooth LE ELM adapter, choose **Find Bluetooth Adapter…** by the adapter picker, then select the device. To replay a CSV or candump file, choose **File → Open Recording…** (⌘O) or **Recorded Logs → Logs → Open…**. Both formats open alongside the recording list. Use **File → Open Recording in New Window…** (⇧⌘O) or a recording’s context menu to compare files side by side. Each window has its own playback position, speed and signal selection. Within a CAN recording, the **Gauges** and **Signals** tabs share the same playback controls. **Record** saves selected readings as a trip CSV. Use the research CLI `subarukit listen` to capture the full raw CAN stream. Virtual Dyno estimates power and torque from a recorded pull and the selected vehicle parameters. [Offline playback and import limits](docs/forester-research.md#recorded-can-workflow)

## Data Monitor

Open **Data Monitor** (⌘0) to select channels, save sets and compare two recordings by elapsed time. Inspect an interval with two cursors, review measured CAN and ECU pairs, or open a supported SSM4 recording directly. **Live** follows existing measurements. [Data Monitor guide and CLI](docs/data-monitor.md)

## Forester SJ module recordings

For a parked North American MY2017 Forester with a matching local SSM4 XML catalog, open **Checks → CAN Read Sets**. Record one block or run a single pass across 15 modules. The recorder saves raw CAN frames and a companion event journal. An ECU can reject individual readings. The journal keeps those replies and any reason the pass stopped.

To review a session offline, open its CAN log in **Recorded Logs → Open CAN Capture** and choose **Session Events → Module Results**. Filter by ECU and select a row to see the reading and raw response. Keep both files together. [Read sets and replay](docs/forester-research.md#record-the-prepared-factory-read-sets)

## Diagnostics and offline reference

In **Settings → Diagnostic Data → Choose SSM4 Data…**, select a legally obtained decoded SSM4 directory, its `VehicleSystem.xml` alongside the regional tables, or an exported JSON catalog. Local XML supports English or Russian factory labels. JSON supports offline reference browsing. Live factory reads require matching local XML and ECU identification.

| Section | Available functions |
| --- | --- |
| **Blocks** | Browse ECU families and monitor definitions. With matching local XML and OpenPort, identify installed ECUs, read supported channels and add them to Logger or Dashboard. |
| **Trouble Codes** | Search factory descriptions in **Reference**. **Results** displays captured codes and freeze frames, and opens **ECU Tools…** on a native OpenPort connection. |
| **Checks** | Browse service references and saved results. **Battery & Charging** reads the engine's qualified charging channels. **Telematics → DCM Factory Mode** checks identity, status, trouble codes and legacy menu conditions without changing the DCM. With both reviewed channels available it also reads signal strength and DCM supply voltage. |

**Read DCM & Save** keeps a separate local copy of the session after a complete check. A stopped or rejected read does not trigger that copy. Review any partial result before saving it manually. The two menu conditions do not establish adapter support for a reset. Measure sleep current separately with the adapter disconnected.

The app restores its last snapshot with the vehicle and capture time after relaunch. **Save Snapshot** keeps a separate copy under **Recorded Logs → Diagnostic Snapshots**. The CLI can list, open and compare saved results. [Telematics service bulletin 15-312-23R](https://static.nhtsa.gov/odi/tsbs/2024/MC-11010922-0001.pdf)

With an OpenPort 2.0, **Recorded Logs → Logs → Prepare OP2 microSD…** creates a standalone supply-voltage logging profile in the selected folder or card root. The CLI provides the same operation. An existing `logcfg.txt` is preserved. [Native OpenPort and microSD documentation](docs/native-openport.md)

The inherited SSM and ELM features include standard and extended logging where supported, guided troubleshooting, log playback, a virtual dyno and an Advanced-mode ROM editor for compatible local files. The [upstream project](https://github.com/marvin-socialista/subiescope) documents its experimental Windows interface, wideband gauge and legacy ROM features. Native OpenPort support in this fork targets macOS.

## Install and build

Download the macOS ZIP from [GitHub Releases](https://github.com/pvl-grdv/subiescope-sj/releases/latest). SubieScope requires Apple Silicon and macOS 27.0 or later. Verify the ZIP with the accompanying `checksums.sha256`, extract it and move `SubieScope.app` to Applications. The release notes describe the package's signing. [Development builds in Actions](https://github.com/pvl-grdv/subiescope-sj/actions/workflows/macos.yml) · [Build requirements and signing](docs/ci.md)

From the root of a local checkout on macOS:

```sh
scripts/package-macos.sh
scripts/test-macos.sh
```

Some legacy SSM and ROM features use external RomRaider definitions. See the [definition sources and import notes](definitions/README.md).

## Command line

The executable is included at `/Applications/SubieScope.app/Contents/MacOS/subiescope-cli`. The following examples operate on saved files:

```sh
cli="/Applications/SubieScope.app/Contents/MacOS/subiescope-cli"
"$cli" recording inspect trip.csv
"$cli" recording thermal frames.log
"$cli" recording brakes frames.log --csv
"$cli" recording session trip.can.log --reads --json
"$cli" read-sets list --source /path/to/decoded/DB
"$cli" snapshots open session.json --modules
"$cli" catalog profiles --source /path/to/decoded/DB
```

Use `snapshots latest` to read the most recent local snapshot, `snapshots list` to list saved copies and `microsd prepare-adc DIRECTORY` to prepare the standalone profile. The separate [Python tool guide](docs/subarukit-tools.md) covers catalog export and timestamped comparisons. [Diagnostic definition format](docs/diagnostic-definitions.md)

## Diagnostic reports

Live diagnostic journals and snapshots can contain a VIN, ECU identifiers, timestamps and raw replies. Review files before sharing them. Set up gauges and start recording while parked. SubieScope is independent of Subaru Corporation.

## Credits

- [FreeSSM](https://github.com/Comer352L/FreeSSM) by Comer352L: SSM2 diagnostics, clear-memory procedure, trouble code layout and engine details.
- [RomRaider](https://github.com/RomRaider/RomRaider) and its community: the SSM logger protocol, fast polling, the logger definitions with extended parameters for hundreds of ECUs, and the serial formats of the AEM wideband gauges.
- [SubaruDefs](https://github.com/Merp/SubaruDefs), the Subaru definitions the RomRaider community keeps, collected by Merp: which car, calibration, processor and flash method belong to an ECU ID (over 300 of them, shown on the ECU Info page), and the weights, gearing and tyre sizes in the virtual dyno's list of cars. Only those facts are taken over, in `Sources/SSMKit/Resources/Cars`; `scripts/build-car-data.py` rebuilds them.
- [OBDb](https://github.com/OBDb) (Subaru signal sets for Impreza, WRX, Forester, Outback and Crosstrek): the Mode 22 extended value definitions. That data is licensed [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/); the bundled file `Sources/SSMKit/Resources/ExtendedPIDs/subaru_mode22.json` keeps that license and is generated by `scripts/generate-extended-pids.py`.
- Subaru Diesel Crew ([ParsePID](https://github.com/giotec/ParsePID), GPLv3): how Subaru ECUs list the Mode 22 values they support, and where they report their ROM ID.
- [FastECU](https://github.com/miikasyvanen/FastECU) by Miika Syvänen (GPLv3): the ROM editor's Subaru Denso checksum maths, where Subaru keeps its calibration ID and checksum tables, and the steps for reading a ROM from a Denso SH7058 ECU over CAN. Also how a Tactrix OpenPort is set up for a Subaru's K-line and CAN bus.
- nisprog and npkern by [fenugrec](https://github.com/fenugrec), and the Subaru version by [rimwall](https://github.com/rimwall) (GPLv3): the helper program that copies the ROM out of the ECU. The bundled file `Sources/SSMKit/Resources/Kernels/ssmk_can_tp_sh7058.bin` matches the [FastECU binary at revision ff176bf](https://github.com/miikasyvanen/FastECU/blob/ff176bf37076a10ecf49309cdeb55420282bb057/kernels/ssmk_can_tp_sh7058.bin) byte for byte.
- [openport-j2534](https://github.com/bisak/openport-j2534) by Biser Atanasov (GPL-3.0-or-later): how a computer talks to a Tactrix OpenPort 2.0, measured on a real cable. SubieScope's OpenPort support is written from those notes.
- [tuneforge](https://github.com/firefighter-19/tuneforge) by Andrey Sazonov (GPL-2.0-or-later, its ROM dump part GPL-3.0-or-later), which ran on a real OpenPort and a 2007 Forester XT: the seed and key pairs and the piece of a kernel upload that SubieScope's ROM reading is tested against, how long an ECU locks itself after wrong keys, and its notes on SSM over CAN through an OpenPort (identify first, then read).
- [libwdi](https://github.com/pbatard/libwdi) by Pete Batard (LGPL-3.0-or-later), the library behind Zadig: the helper in the Windows zip that puts a Tactrix OpenPort on Windows' own USB serial driver is libwdi's `wdi-simple`, built unmodified by `scripts/fetch-openport-driver.ps1`.
- In the Windows app's window: [Preact](https://preactjs.com) (MIT) and [htm](https://github.com/developit/htm) (Apache-2.0) draw the page, the icons are from [Lucide](https://lucide.dev) (ISC), and Microsoft's WebView2 shows it. The table that turns Windows' names for time zones into the usual ones is from [Unicode CLDR](https://cldr.unicode.org) (Unicode License).

## License

[GPL-3.0](LICENSE). The bundled third-party data and libraries retain their own licenses and notices. Subaru, Impreza, WRX, STI, Legacy, Outback, Forester, Baja and Tribeca are trademarks of Subaru Corporation.
