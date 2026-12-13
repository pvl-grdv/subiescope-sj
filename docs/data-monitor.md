# Data Monitor on macOS

Open **Car → Data Monitor** (⌘0). Select **Recordings** for offline work or **Live** to watch measurements already available to the app. Choosing a plot never connects an adapter or sends requests.

## Compare trips

1. Open a SubieScope or RomRaider CSV, a classic Forester SJ candump or a saved SSM4 `.SSIF` via **Open Trip…**. **Recorded Logs** also offers **Open in Data Monitor** in each recording's context menu. The welcome screen shows up to four recordings opened successfully during this session. Opening Data Monitor itself does not scan your logs folder.
2. Search by signal name, ECU family, frame ID or unit. Tick channels from different sources. **Channel Sets → Save Selection…** stores their ordered identities on this Mac. Reload, rename by replacing, or delete sets from the same menu. A saved set retains its missing channels and displays them as unavailable.
3. Use **Compare…** to add trip B. A uses a solid blue trace, B a dashed orange trace. Their origins are the start of each recording. Select **matching channels** to see all shared measurements. A trip keeps its own elapsed times, even when the other file has different sample rates, gaps or duration.
4. Move the pointer across a graph to inspect nearby samples with their actual times. Click to place the cursor or use the time slider. **Set Start** fixes one cursor. Move the second cursor to see elapsed time and, for numeric channels, sample count, minimum, arithmetic mean and maximum over the inclusive range. State codes have labels and no numeric mean. **Fit**, **4×** and **16×** adjust the visible range. **Clear Range** clears the first cursor.

A CSV column is keyed by heading, unit and occurrence. Source-qualified CAN headings remain distinct from diagnostic readings. CAN captures use profile revision, interface, frame identity, signal and unit. SSM4 numerical channels match by family, channel number, name and unit. A factory recording and a recorded module reply can therefore share a numerical channel. Measurements with different units or unmatched identifiers stay separate. No clock or value alignment across independent trips is inferred.

## Observations and quality

- A missing sample stays missing. In sparse observation CSVs a blank cell means the row was written for other channels. In ordinary rectangular CSVs blanks break the trace. Timestamps retain input order when equal. The viewer preserves isolated points and the minima and maxima of each display bucket. Statistics always use the full series.
- Hertz is the number of intervals divided by the span from first to last usable observation. **Max Δt** is the longest observed interval. With at least three positive intervals, a gap also breaks the graph when it exceeds both 250 ms and four times the median positive interval. This is a rendering rule. A gap alone cannot establish a timeout, a lost frame or a receive overflow.
- The CAN reader visits successive bounded importer windows. It rejects imports over six million decoded observations or 1,024 channels. The CSV guard limits inputs to 64 MiB and 12 million estimated cells. No partial result is presented as a complete trip.
- For a **.can.log** keep the companion **.events.jsonl** alongside it. Select a matching decoded NA MY2017 Forester database in **Settings → Diagnostic Data** and reopen the recording to include factory measurements. The decoder checks the identity marker, module route, DID, reply layout and measured adapter timestamp. It retains measured replies after the last broadcast frame. The review panel includes refusals and faults. Time estimated from a host clock cannot qualify a pair.
- For each eligible reading, the CAN review finds the nearest observed frame on the same OpenPort clock, up to 100 ms before or after. The 100 ms search radius is a project convention for inspecting candidates. The displayed Δt is CAN time minus reply time. Tighten the filter and compare the offset with the observed median period. Neither a nearby timestamp nor an equal reading proves simultaneous sampling. Reviewed comparisons cover engine speed, oil and coolant temperature, CVT fluid temperature, steering angle and four wheel speeds. The thermal definitions apply to MY2017 NA FB25/TR580. Raw pressure and ratio candidates receive no new physical scales.

## Saved SSM4 data

Choose a legally obtained single-list SSM4 28.6 recording with the same-stem `.SSIF`, `.SDTI` and `.SDCI` files together. The native reader follows [the standalone decoder](../tools/decode_ssm4_monitor.py). It checks section bounds, channel order, seek entries, every sample timestamp and status, and numeric summaries. The supported format uses Windows-1252 labels, millisecond ticks and zero sample status words. Missing companions, unknown layouts or states, and inconsistent summaries produce an error. Multi-list containers and encrypted exports are outside this reader's scope. Original files are opened read-only. The app does not copy OEM files into a channel set.

## Live view

**Live** shows the last 60 seconds of the existing observation history, or the current CSV playback. The UI refreshes four times per second independently of acquisition. **Show Logger Selection** displays the current logging set. **Add to Logger** explicitly includes available selections without removing existing ones. Use **Blocks** to qualify factory channels on the current connection first. The existing Dashboard and Logger govern polling and recording. The Forester SJ profile adds Logger requests during recording. **Demo Car** is available for offline practice. This version does not enable new continuous multi-ECU polling schedules.

## Offline window check

Launch with the adapter disconnected. Open two recordings, set the start cursor and move the slider. Check the interval summary and choose **Recording options → Close Recordings**. Verify the welcome screen appears with both filenames. Reopen A and add B again. Close B using the × in its header. A must stay visible and its time slider must stay within A's duration. Close A and reopen a recording from **Opened this session**.

## Offline CLI

```sh
subiescope-cli monitor trip.csv --compare other.csv --json
subiescope-cli monitor saved.SSIF --json --samples
subiescope-cli monitor modules.can.log --source "$SSM4_DATABASE" --json
```

The JSON report includes channel statistics, matching IDs, read counts, warnings, unsuccessful replies and paired readings with source lines. Use `--samples` with `--json` for up to 250,000 observations. Keep exports private. No hardware or network access is required.
