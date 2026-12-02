# macOS interface audit

This guide covers accessibility and data presentation in the native macOS interface.

## Direction

The existing `NavigationSplitView`, source-list sidebar, standard toolbar, Settings scene, and app menu commands are a sound foundation for a Mac utility. This change keeps that structure and the existing gauges, colors, and information density. It concentrates on accessible controls, keyboard operation, state continuity, and the boundaries of views that receive live readings.

Apple's [macOS design guidance](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos) emphasizes keyboard and pointer use, resizable windows, and discoverable commands. The [toolbar guidance](https://developer.apple.com/design/human-interface-guidelines/toolbars) favors standard controls and deliberate grouping. Those principles support refining the current interface without introducing a replacement navigation system or custom window chrome.

## Changes implemented

| Area | Finding | Change |
| --- | --- | --- |
| Dashboard controls | Configuration was available through a context menu, and reordering primarily relied on dragging. | Every gauge has a native options menu, sharing its actions with the context menu. Move Earlier, Move Later, and Move to Start provide alternatives to dragging. Movement resolves saved parameter IDs to the equivalent IDs reported by the current ECU. Commands that require a saved gauge are disabled for automatically generated playback gauges. |
| Dashboard readings | Custom gauges and their peak markers had no complete spoken representation. | The readout exposes the parameter name, current value and units, minimum, and maximum as one accessibility element. Switch readings expose On/Off, and unavailable readings expose No reading. Peak reset is also an accessibility action. The options menu remains a separate accessible control. |
| Live logger | The logging checkbox had an empty label; icon controls did not describe the parameter they affected. | Logging, dashboard membership, and units controls have meaningful names. The options menu has a semantic label. Live values and trend summaries expose the parameter and units to assistive technology. |
| Recording | The toolbar's recording label became an elapsed-time display, and clearing the logged selection could disable Stop. | The recording action always has an explicit Start/Stop Recording accessibility name. Stop remains enabled while recording is active. |
| Log playback | Icon-only transport controls had weak names. Snapshot rows relied on a tap gesture, and chart membership used color. | Transport controls use `Label`; snapshot selection uses native `Button` controls. Charted rows have a checkmark as well as their series color, and expose their reading and chart membership in text. The overview supports accessibility adjustment by sample. |
| Playback keyboard input | Unmodified space/arrow shortcuts were declared on transport buttons at window scope. | Space and left/right arrows are handled by the focused chart. Search fields retain ordinary text input. Transport and accessibility actions clear a stale hover position so the snapshot follows the selected sample. Native playback buttons remain available to keyboard navigation on both the Dashboard and Logs views. |
| State continuity | Logger and snapshot filters were lost when their views were recreated during navigation. | Lightweight search/filter state and the console Follow setting use per-scene storage. The Add Gauge sheet gives initial focus to its search field. |
| Console | Every arriving message forced a scroll to the end. | A Follow control lets people keep inspecting earlier messages. Reenabling Follow returns to the newest message. Empty Copy All and Clear actions are disabled. |
| Motion | The recording indicator pulsed, and gauge arrangement changes animated regardless of system preference. | Both effects respect Reduce Motion. |
| Setup | The issue-report link was a gesture attached to a label. | It is a native `Link`, preserving the existing copy and appearance. |

## Live-update boundaries

The app already uses Observation. A wholesale state-management migration would add risk without resolving a demonstrated problem.

`ParameterLiveValue` now owns the dependency on incoming logger samples, leaving each row's controls outside that dependency. `ParameterPollingSummary` owns the changing sample rate, so it no longer causes the browser's filtering and section construction to run. The set of polled IDs is calculated once per summary update. `GaugeTileReadout` similarly separates incoming gauge readings from the title and options menu.

These changes follow the dependency analysis described in Apple's [Optimize SwiftUI performance with Instruments, WWDC25](https://developer.apple.com/videos/play/wwdc2025/306/). They are structural improvements established by source inspection. No frame-rate, CPU, energy, or latency improvement is claimed without a Mac profiling run. The underlying dictionaries still update all reading views that access them; per-parameter observable storage should be considered only if a trace demonstrates a remaining bottleneck.

## Current guidance and compatibility

Accessibility decisions also follow Apple's [Accessibility HIG](https://developer.apple.com/design/human-interface-guidelines/accessibility), [Keyboards HIG](https://developer.apple.com/design/human-interface-guidelines/keyboards), and [Catch up on accessibility in SwiftUI, WWDC24](https://developer.apple.com/videos/play/wwdc2024/10073/): use native controls, describe custom content, provide alternatives to gestures, and convey state with more than color.

The APIs central to this change fit the existing deployment target:

| API | Documented macOS availability | Use |
| --- | --- | --- |
| [`SceneStorage`](https://developer.apple.com/documentation/swiftui/scenestorage) | 11.0 | Per-window transient state. |
| [`accessibilityActions`](https://developer.apple.com/documentation/swiftui/view/accessibilityactions(_:)) | 13.0 | Peak-reset action for a custom gauge readout. |
| [`defaultFocus`](https://developer.apple.com/documentation/swiftui/view/defaultfocus(_:_:priority:)) | 13.0 | Initial search focus in the gauge picker. |
| [`focusable(_:interactions:)`](https://developer.apple.com/documentation/swiftui/view/focusable(_:interactions:)) and [`onKeyPress`](https://developer.apple.com/documentation/swiftui/view/onkeypress(_:action:)) | 14.0 | Keyboard input scoped to the chart. |
| [`accessibilityReduceMotion`](https://developer.apple.com/documentation/swiftui/environmentvalues/accessibilityreducemotion) | 10.15 | Respect the system motion preference. |

All implementation changes for this audit are in `Sources/SubieScope/Views`, which the existing Windows target excludes. No shared transport or vehicle-protocol behavior is changed by this audit.

## Verification and remaining work

On a Mac, first run `swift build -c release --product SubieScope`. Then use the demo connection and a synthetic log to check:

1. Enable Keyboard Navigation or Full Keyboard Access. Reach each gauge's options menu; reorder the first, middle, and last gauges; change units and style; and remove a saved gauge. Repeat with an ECU-equivalent saved parameter and with fallback playback gauges.
2. With VoiceOver, inspect a numeric gauge, switch, missing reading, live logger row, recording action, and snapshot row. Confirm units and chart membership are announced, and invoke the peak-reset and playback-adjustment actions.
3. Focus a log chart. Use Space and the left/right arrows, including while the pointer remains over the chart. Verify the snapshot follows the playhead. Focus the filter field and type spaces and use arrows without changing playback.
4. Start a demo recording, clear the logged selection, and stop recording from the toolbar and logger. Turn on Reduce Motion and confirm the indicator and gauge rearrangements stop animating.
5. Set filters, navigate away and back, and check that they remain. Turn off Console Follow, inspect an earlier line while new traffic arrives, then reenable Follow.
6. Check the minimum window size, resized windows, light/dark appearances, Increase Contrast, toolbar overflow, and long parameter names. Use Accessibility Inspector to inspect labels, reading order, and contrast.
7. Profile a release build with Instruments' SwiftUI template while logging and searching. Check whether controls and list filtering still participate in sample-driven updates before making further performance changes.

The custom time-series plots still need a broader chart-accessibility pass if detailed nonvisual exploration of every historical point is required. This patch supplies readable sample values, sample navigation, and selection controls; it does not implement a full accessibility chart descriptor.
