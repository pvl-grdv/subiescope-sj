# Qualified diagnostic definitions

`Sources/SSMKit/Diagnostics/DiagnosticDefinitions.swift` is a transport-independent,
offline definition and decoding component. It represents several signals in one
diagnostic response, keeps competing source definitions separate, and records
the identity and evidence needed before a definition can be considered verified.
It does not send commands, discover ECUs, enable polling or change the existing
extended-PID catalog.

## Model and boundaries

| Type | Purpose |
|---|---|
| `DiagnosticCommandDefinition` | Explicit request bytes, positive response prefix, protocol/address metadata, multiple signals, source attribution, applicability and verification |
| `DiagnosticSignalDefinition` | Byte/bit position, width, byte order, signedness, scaling, optional valid range, null thresholds and enum labels |
| `DiagnosticSourceProvenance` | Source URL, revision when known, license, attribution and notes |
| `DiagnosticECUContext` | Observed protocol, request/reply addresses, model/year, ECU identifier, calibration identifier and market |
| `DiagnosticApplicability` | Positive identity constraints, distinct from source debug conditions |
| `DiagnosticVerification` | Candidate, upstream-reported, verified or rejected status, with evidence references |
| `DiagnosticDefinitionCatalog` | Validated, ordered definitions; all distinct variants are retained |
| `DiagnosticDefinitionDecoder` | Pure decoding of an already reassembled diagnostic response |

The address fields contain protocol metadata as unsigned integers. The transport
must validate its own address width, addressing mode, routing and framing. There
is no `request address + 8` rule. Missing reply addresses remain missing. Request
and response prefix bytes are explicit rather than inferred from a service
number, so this component is not tied to ELM commands or to Mode 22.

Definition and signal constructors retain their input for inspection. Validation
runs when building a catalog or decoding. This includes definitions read through
`JSONDecoder`: decoding a JSON object alone does not assert its validity.

```swift
let definitions = try JSONDecoder().decode(
    [DiagnosticCommandDefinition].self, from: definitionData)
let catalog = try DiagnosticDefinitionCatalog(definitions: definitions)
```

The decoder itself does not enable live requests. A separate
`DiagnosticCandidateCatalog` now bundles 24 explicitly addressed Forester
research commands for optional selection in ECU Tools; see
[the research guide](forester-research.md). It is not a complete Forester
catalog or an automatically qualified live profile.

## Binary layout and numerical semantics

The decoder accepts a complete, reassembled diagnostic payload, such as
`62 10 22` followed by four TPMS data bytes. CAN identifiers, ISO-TP frame-control
bytes and adapter text belong to lower layers and must already be removed.

1. The response must start with the exact declared `responsePrefix`. A truncated
   prefix, wrong service, wrong identifier or unrelated negative response fails.
2. Field offsets begin immediately after that prefix. `byteOffset` is
   nonnegative; `bitOffset` is 0–7, counted from the most-significant bit of that
   byte. For an OBDb `bix`, the corresponding coordinates are `bix / 8` and
   `bix % 8`, subject to reviewing that source version's semantics.
3. Big-endian fields may cross byte boundaries and use widths 1–32. This includes
   meaningful one-bit flags and packed enum/status fields. Little-endian fields
   must be byte-aligned and have widths 8, 16, 24 or 32; ambiguous packed
   little-endian layouts are rejected rather than treated as DBC start bits.
4. Signed fields use two's complement at the declared width. `rawValue` is an
   `Int64`, preserving both signed 32-bit values and the entire unsigned 32-bit
   range without integer overflow.
5. Scaling is exactly `(raw * multiplier) / divisor + offset`. All coefficients
   must be finite and the divisor must be nonzero. A nonfinite result is an
   error. There is no arbitrary formula evaluator or silent numeric clamping.
6. Null thresholds are inclusive and apply **after scaling**. A scaled value at
   or below `atOrBelow`, or at or above `atOrAbove`, produces `value == nil` and
   no enum label. The raw integer is still returned. Reserved null sentinels are
   evaluated before the valid physical range, allowing a sentinel outside that
   range without presenting it as a measurement. An importer with raw-integer
   null semantics must translate them explicitly; fields must not be copied
   between formats merely because their names look similar.
7. Non-null values outside an explicitly declared `minimum`/`maximum` fail.
   Enum labels are indexed by the raw integer after sign extension. A value
   without a label remains numeric; it does not acquire a guessed state.

The pinned [OBDb reference decoder's `Scaling.decode_value`](https://github.com/OBDb/.schemas/blob/4ed09f929c0dbe257802bc0a523489cfe29ae752/python/can/signals.py)
also applies null bounds to scaled values, but first clamps to its min/max and
uses a machine-epsilon tolerance at the thresholds. This component deliberately
uses the strict semantics above: no clamping and exact inclusive comparisons.
The TPMS zero-null example has the same result under both. This is not a
drop-in OBDb importer; future import code must retain and explicitly review
differences in range, tolerance, endian and enumeration behavior.

The minimum required data length is the largest declared signal span rounded up
to a whole byte. All those bytes must be present before any result is returned.
Trailing data is allowed by default because a known signal span need not
describe the ECU's entire record. When a source establishes an exact record
length, set `exactDataLength`; both shorter and longer records then fail.
Trailing bytes are never silently interpreted as additional known signals.

Invalid field widths, offsets, integer overflow in position arithmetic, invalid
enum values, reversed ranges, empty metadata and duplicate signal IDs are
rejected. Any field failure fails the entire response, rather than returning a
partial set that could look like a complete sample.

The address-checked overload also verifies the sender against the explicitly
declared receive address:

```swift
let values = try DiagnosticDefinitionDecoder.decode(
    response: diagnosticPayload, from: observedResponseAddress,
    using: selectedDefinition)
```

The bytes-only `decode(response:using:)` overload supports offline interpretation
when routing metadata is unavailable. Its successful result does not establish
which ECU sent the payload, whether the request is supported, or whether the
formula is correct for the vehicle.

## Applicability, verification and conflicting definitions

Empty scope lists mean unknown, not universal support. Positive qualification
requires explicit, matching model year, ECU identifier and calibration
identifier constraints, plus matching protocol and known request/reply
addresses. If a model or market constraint is present, that must match too.
Matching uses exact, case-sensitive identifiers and does not infer a vehicle
generation from a year, address or similar calibration string.

| Catalog operation | Returned definitions |
|---|---|
| `candidates(for:)` | Entries with no known conflict, including unresolved applicability; for research and review |
| `matching(context:)` | All entries with complete matching positive scope; verification is not implied |
| `verifiedDefinitions(for:)` | Matching entries whose status is `verified` and whose evidence references are nonempty |

An unknown year, ECU or calibration therefore cannot return an automatically
qualified definition. Model attribution alone does not qualify a command.
OBDb `dbg` and `dbgfilter` fields describe debug conditions; they are not positive
support lists and must not be loaded into `modelYears` as if they were.

Verification is an explicit evidence-backed assertion supplied by a catalog
author. Neither a plausible decoded value nor a positive diagnostic response
updates it automatically. Evidence must justify the complete declared scope;
lists are conjunctions between dimensions and alternatives within each list.
When evidence applies only to specific ECU/calibration pairs, create separate
definitions for each pair rather than independent lists that would imply an
untested cross-product.

Definition IDs must identify the source/formula variant. Two definitions for the
same address and request may have different scalings, provenance and scope; both
remain in the catalog. Duplicate definition IDs are an error. If several verified
variants still match, the caller must expose and resolve that ambiguity using
evidence. These APIs neither pick the first variant nor average their values,
and they do not authorize or enable any live operation.

## Public source examples and attribution

The test definitions for the following examples are adapted from
[OBDb/Subaru-Forester, revision `dc607d172e52c4d575463457e0ff19828b982e0a`](https://github.com/OBDb/Subaru-Forester/blob/dc607d172e52c4d575463457e0ff19828b982e0a/signalsets/v3/default.json),
by OBDb contributors, under
[Creative Commons Attribution-ShareAlike 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
Changes consist of Swift representation and explicit candidate metadata. These
adapted source-definition examples and fixture data retain CC-BY-SA-4.0; the
separately written decoder follows the repository's code license.

| Request → reply | Request bytes | Signals represented |
|---|---|---|
| `753 → 75B` | `22 10 22` | Four distinct 8-bit pressure values, each divided by 5 psi; scaled zero is null |
| `753 → 75B` | `22 10 28` | Four consecutive unsigned 24-bit sensor identifiers |
| `7B0 → 7B8` | `22 10 29` | Signed 16-bit steering-wheel angle in degrees |
| `7A2 → 7AA` | `22 00 23` | Unsigned 16-bit fuel-rail pressure in kPa, retained separately from the merged variant below |

The formula-conflict test additionally cites
[SubieScope's merged catalog at `4a08db22e51de1ec46a7f752b84daebfe2552b65`](https://github.com/marvin-socialista/subiescope/blob/4a08db22e51de1ec46a7f752b84daebfe2552b65/Sources/SSMKit/Resources/ExtendedPIDs/subaru_mode22.json),
which scales the `7A2 / 0023` integer by 10. That file retains OBDb attribution
and CC-BY-SA-4.0 licensing, but does not pin its original per-model OBDb inputs.
The test preserves that provenance limitation. It demonstrates two different
decoded results without claiming that either formula is correct for a real ECU.

The pinned Forester source's 140 commands remain candidates for MY2017, not a
verified MY2017 support database. All payloads and ECU/calibration identities in
`DiagnosticDefinitionsTests.swift` are synthetic. There are no private captures,
VINs, owner identifiers or live responses in these tests.

## Verification

Run the focused offline tests on a supported Swift 6 toolchain (Swift 5 language
mode, as selected by `Package.swift`):

```sh
swift test --filter DiagnosticDefinitionsTests
```

The suite exercises four-pressure ordering and nulls, four 24-bit IDs, signed
steering angle, minimum/exact record lengths, incorrect response prefixes and
receive addresses, packed bits, endian/sign boundaries, invalid offsets and
scaling overflow, post-scaling null thresholds, formula conflicts, scope gaps,
evidence requirements and JSON round-tripping. A passing offline suite does not
verify a vehicle, a driver, a Mac build or SSM4 feature parity.
