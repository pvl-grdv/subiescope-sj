import Foundation

/// Byte order of a diagnostic field. Bit offsets are always counted from the
/// most-significant bit of the first byte. Little-endian fields must occupy
/// whole bytes; this is deliberately not a DBC/Motorola start-bit convention.
public enum DiagnosticByteOrder: String, Codable, Sendable, Hashable {
    case bigEndian
    case littleEndian
}

/// The explicit formula `(signedOrUnsignedRaw * multiplier) / divisor + offset`.
/// This model does not execute arbitrary expressions supplied by a catalog.
public struct DiagnosticScaling: Codable, Sendable, Hashable {
    public let multiplier: Double
    public let divisor: Double
    public let offset: Double

    public init(multiplier: Double = 1, divisor: Double = 1, offset: Double = 0) {
        self.multiplier = multiplier
        self.divisor = divisor
        self.offset = offset
    }
}

/// Inclusive thresholds on the **scaled** value, not the encoded integer.
/// Null readings retain their raw integer but have no numeric value or enum
/// label. An importer for another format must explicitly translate its null
/// semantics instead of assuming that all formats use these thresholds.
public struct DiagnosticNullBounds: Codable, Sendable, Hashable {
    public let atOrBelow: Double?
    public let atOrAbove: Double?

    public init(atOrBelow: Double? = nil, atOrAbove: Double? = nil) {
        self.atOrBelow = atOrBelow
        self.atOrAbove = atOrAbove
    }

    fileprivate func contains(_ value: Double) -> Bool {
        if let lower = atOrBelow, value <= lower { return true }
        if let upper = atOrAbove, value >= upper { return true }
        return false
    }
}

/// One measurement within the data following a command's response prefix.
/// Widths 1...32 cover flags, packed status fields, and 8/16/24/32-bit numbers.
/// Larger fields, floating-point encodings and little-endian packed bits need
/// an explicit extension rather than silent truncation or guessed semantics.
public struct DiagnosticSignalDefinition: Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let byteOffset: Int
    public let bitOffset: Int
    public let bitWidth: Int
    public let signed: Bool
    public let byteOrder: DiagnosticByteOrder
    public let scaling: DiagnosticScaling
    public let unit: String
    public let minimum: Double?
    public let maximum: Double?
    public let nullBounds: DiagnosticNullBounds
    /// Optional labels indexed by the raw integer after sign extension.
    /// Unlisted values remain numeric; they are not mapped to a guessed label.
    public let enumeration: [Int64: String]

    public init(
        id: String, name: String, byteOffset: Int = 0, bitOffset: Int = 0,
        bitWidth: Int, signed: Bool = false, byteOrder: DiagnosticByteOrder = .bigEndian,
        scaling: DiagnosticScaling = .init(), unit: String = "scalar",
        minimum: Double? = nil, maximum: Double? = nil,
        nullBounds: DiagnosticNullBounds = .init(), enumeration: [Int64: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.byteOffset = byteOffset
        self.bitOffset = bitOffset
        self.bitWidth = bitWidth
        self.signed = signed
        self.byteOrder = byteOrder
        self.scaling = scaling
        self.unit = unit
        self.minimum = minimum
        self.maximum = maximum
        self.nullBounds = nullBounds
        self.enumeration = enumeration
    }

    fileprivate func validatedEndBit(definitionID: String) throws -> Int {
        func invalid(_ reason: String) -> DiagnosticDefinitionError {
            .invalidDefinition(definitionID: definitionID, reason: "Signal \(id): \(reason)")
        }
        guard !id.diagnosticIsBlank, !name.diagnosticIsBlank, !unit.diagnosticIsBlank else {
            throw invalid("ID, name and unit must not be empty.")
        }
        guard byteOffset >= 0, (0...7).contains(bitOffset), (1...32).contains(bitWidth) else {
            throw invalid("Expected a nonnegative byte offset, bit offset 0...7 and width 1...32.")
        }
        guard byteOrder != .littleEndian || (bitOffset == 0 && bitWidth % 8 == 0) else {
            throw invalid("Little-endian fields must be byte-aligned and occupy whole bytes.")
        }
        let (byteBits, multiplicationOverflow) = byteOffset.multipliedReportingOverflow(by: 8)
        let (start, startOverflow) = byteBits.addingReportingOverflow(bitOffset)
        let (end, endOverflow) = start.addingReportingOverflow(bitWidth)
        guard !multiplicationOverflow, !startOverflow, !endOverflow else {
            throw invalid("Bit offsets overflow the platform integer range.")
        }
        guard scaling.multiplier.isFinite, scaling.divisor.isFinite,
              scaling.offset.isFinite, scaling.divisor != 0 else {
            throw invalid("Scaling requires finite coefficients and a nonzero divisor.")
        }
        guard [minimum, maximum, nullBounds.atOrBelow, nullBounds.atOrAbove]
            .allSatisfy({ $0?.isFinite ?? true }) else {
            throw invalid("Value and null bounds must be finite when present.")
        }
        if let lower = minimum, let upper = maximum, lower > upper {
            throw invalid("Minimum exceeds maximum.")
        }
        if let lower = nullBounds.atOrBelow, let upper = nullBounds.atOrAbove, lower >= upper {
            throw invalid("Null bounds leave no possible non-null value.")
        }
        let rawMinimum: Int64 = signed ? -(Int64(1) << (bitWidth - 1)) : 0
        let rawMaximum: Int64 = signed ? (Int64(1) << (bitWidth - 1)) - 1 : (Int64(1) << bitWidth) - 1
        guard enumeration.allSatisfy({ rawMinimum...rawMaximum ~= $0.key && !$0.value.diagnosticIsBlank }) else {
            throw invalid("Enumeration values must fit the field and labels must not be empty.")
        }
        return end
    }
}

/// Attribution for the definition itself, separate from vehicle verification.
/// A missing revision is retained as unknown; a moving URL does not become a
/// pinned source simply because a definition was loaded successfully.
public struct DiagnosticSourceProvenance: Codable, Sendable, Hashable {
    public let sourceURL: String
    public let revision: String?
    public let license: String
    public let attribution: String
    public let notes: String?

    public init(sourceURL: String, revision: String? = nil, license: String,
                attribution: String, notes: String? = nil) {
        self.sourceURL = sourceURL
        self.revision = revision
        self.license = license
        self.attribution = attribution
        self.notes = notes
    }
}

/// Identity supplied by the caller, never guessed from a diagnostic address.
/// These identifiers need not contain a VIN. Missing data stays missing.
public struct DiagnosticECUContext: Codable, Sendable, Hashable {
    public let protocolName: String
    public let requestAddress: UInt32?
    public let responseAddress: UInt32?
    public let model: String?
    public let modelYear: Int?
    public let ecuIdentifier: String?
    public let calibrationIdentifier: String?
    public let market: String?

    public init(protocolName: String, requestAddress: UInt32? = nil, responseAddress: UInt32? = nil,
                model: String? = nil, modelYear: Int? = nil, ecuIdentifier: String? = nil,
                calibrationIdentifier: String? = nil, market: String? = nil) {
        self.protocolName = protocolName
        self.requestAddress = requestAddress
        self.responseAddress = responseAddress
        self.model = model
        self.modelYear = modelYear
        self.ecuIdentifier = ecuIdentifier
        self.calibrationIdentifier = calibrationIdentifier
        self.market = market
    }
}

public enum DiagnosticQualification: String, Codable, Sendable, Hashable {
    case matches
    case insufficientInformation
    case doesNotMatch
}

/// Positive scope only. Empty lists mean unspecified, not universal support.
/// Source debug filters belong in notes/source metadata, not modelYears.
/// Year, ECU and calibration must each have explicit positive constraints to
/// qualify a definition. Comparisons are exact and case-sensitive.
public struct DiagnosticApplicability: Codable, Sendable, Hashable {
    public let models: [String]
    public let modelYears: [Int]
    public let ecuIdentifiers: [String]
    public let calibrationIdentifiers: [String]
    public let markets: [String]
    public let notes: String?

    public init(models: [String] = [], modelYears: [Int] = [], ecuIdentifiers: [String] = [],
                calibrationIdentifiers: [String] = [], markets: [String] = [], notes: String? = nil) {
        self.models = models
        self.modelYears = modelYears
        self.ecuIdentifiers = ecuIdentifiers
        self.calibrationIdentifiers = calibrationIdentifiers
        self.markets = markets
        self.notes = notes
    }

    public func match(context: DiagnosticECUContext) -> DiagnosticQualification {
        var missing = modelYears.isEmpty || ecuIdentifiers.isEmpty || calibrationIdentifiers.isEmpty
        func accepts<T: Equatable>(_ constraints: [T], _ actual: T?) -> Bool {
            guard !constraints.isEmpty else { return true }
            guard let actual else { missing = true; return true }
            return constraints.contains(actual)
        }
        guard accepts(models, context.model.diagnosticNonblank),
              accepts(modelYears, context.modelYear),
              accepts(ecuIdentifiers, context.ecuIdentifier.diagnosticNonblank),
              accepts(calibrationIdentifiers, context.calibrationIdentifier.diagnosticNonblank),
              accepts(markets, context.market.diagnosticNonblank) else { return .doesNotMatch }
        return missing ? .insufficientInformation : .matches
    }
}

public enum DiagnosticVerificationStatus: String, Codable, Sendable, Hashable {
    case candidate
    case upstreamReported
    case verified
    case rejected
}

/// Verification is a recorded assertion supported by evidence references, not
/// something that decoding one plausible number establishes automatically.
public struct DiagnosticVerification: Codable, Sendable, Hashable {
    public let status: DiagnosticVerificationStatus
    public let evidenceReferences: [String]
    public let notes: String?

    public init(status: DiagnosticVerificationStatus = .candidate,
                evidenceReferences: [String] = [], notes: String? = nil) {
        self.status = status
        self.evidenceReferences = evidenceReferences
        self.notes = notes
    }
}

/// One request and its complete set of separately identified decoded signals.
/// IDs must include a source/variant identity; request bytes alone cannot be
/// used as an identity when different ECUs use competing formulas.
///
/// Request/response addresses are protocol metadata, not inferred aliases or
/// instructions to transmit. Prefix bytes are explicit so this model is not
/// restricted to one service or an ELM text protocol. The transport owns packet
/// framing, response routing and reassembly.
public struct DiagnosticCommandDefinition: Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let protocolName: String
    public let requestAddress: UInt32?
    public let responseAddress: UInt32?
    public let request: [UInt8]
    public let responsePrefix: [UInt8]
    public let signals: [DiagnosticSignalDefinition]
    /// Set only when the source establishes the exact data length. Otherwise
    /// the decoder requires the full signal span and permits uninterpreted
    /// trailing bytes, which may belong to additional ECU-specific fields.
    public let exactDataLength: Int?
    public let provenance: [DiagnosticSourceProvenance]
    public let applicability: DiagnosticApplicability
    public let verification: DiagnosticVerification

    public init(
        id: String, name: String, protocolName: String,
        requestAddress: UInt32? = nil, responseAddress: UInt32? = nil,
        request: [UInt8], responsePrefix: [UInt8], signals: [DiagnosticSignalDefinition],
        exactDataLength: Int? = nil, provenance: [DiagnosticSourceProvenance],
        applicability: DiagnosticApplicability = .init(), verification: DiagnosticVerification = .init()
    ) {
        self.id = id
        self.name = name
        self.protocolName = protocolName
        self.requestAddress = requestAddress
        self.responseAddress = responseAddress
        self.request = request
        self.responsePrefix = responsePrefix
        self.signals = signals
        self.exactDataLength = exactDataLength
        self.provenance = provenance
        self.applicability = applicability
        self.verification = verification
    }

    /// Validates decoded JSON as well as directly constructed definitions.
    public func validate() throws { _ = try minimumDataLength() }

    public func minimumDataLength() throws -> Int {
        func invalid(_ reason: String) -> DiagnosticDefinitionError {
            .invalidDefinition(definitionID: id, reason: reason)
        }
        guard !id.diagnosticIsBlank, !name.diagnosticIsBlank, !protocolName.diagnosticIsBlank,
              !request.isEmpty, !responsePrefix.isEmpty, !signals.isEmpty else {
            throw invalid("ID, name, protocol, request, response prefix and signals are required.")
        }
        guard !provenance.isEmpty, provenance.allSatisfy({
            !$0.sourceURL.diagnosticIsBlank && !$0.license.diagnosticIsBlank && !$0.attribution.diagnosticIsBlank
                && ($0.revision.map { !$0.diagnosticIsBlank } ?? true)
        }) else {
            throw invalid("Source URL, license and attribution are required; an unknown revision must be nil.")
        }
        let qualifiers = applicability.models + applicability.ecuIdentifiers
            + applicability.calibrationIdentifiers + applicability.markets
        guard qualifiers.allSatisfy({ !$0.diagnosticIsBlank }), applicability.modelYears.allSatisfy({ $0 > 0 }),
              verification.evidenceReferences.allSatisfy({ !$0.diagnosticIsBlank }) else {
            throw invalid("Scope and evidence entries must not be blank; model years must be positive.")
        }
        var seen: Set<String> = []
        var endBit = 0
        for signal in signals {
            guard seen.insert(signal.id).inserted else {
                throw DiagnosticDefinitionError.duplicateSignalID(definitionID: id, signalID: signal.id)
            }
            endBit = max(endBit, try signal.validatedEndBit(definitionID: id))
        }
        let (roundedEnd, overflow) = endBit.addingReportingOverflow(7)
        guard !overflow else { throw invalid("Data length overflows the platform integer range.") }
        let minimum = roundedEnd / 8
        if let exact = exactDataLength, exact < minimum {
            throw invalid("Exact data length is shorter than the defined signal span.")
        }
        return minimum
    }

    public func qualification(for context: DiagnosticECUContext) -> DiagnosticQualification {
        guard protocolName == context.protocolName else { return .doesNotMatch }
        if let expected = requestAddress, let actual = context.requestAddress, expected != actual { return .doesNotMatch }
        if let expected = responseAddress, let actual = context.responseAddress, expected != actual { return .doesNotMatch }
        let scope = applicability.match(context: context)
        guard scope != .doesNotMatch else { return .doesNotMatch }
        guard requestAddress != nil, responseAddress != nil,
              context.requestAddress != nil, context.responseAddress != nil else { return .insufficientInformation }
        return scope
    }
}

/// A catalog preserves order and every separately identified variant. It
/// rejects duplicate IDs rather than silently picking the first formula.
public struct DiagnosticDefinitionCatalog: Sendable {
    public let definitions: [DiagnosticCommandDefinition]

    public init(definitions: [DiagnosticCommandDefinition]) throws {
        var seen: Set<String> = []
        for definition in definitions {
            try definition.validate()
            guard seen.insert(definition.id).inserted else {
                throw DiagnosticDefinitionError.duplicateDefinitionID(definition.id)
            }
        }
        self.definitions = definitions
    }

    /// Research candidates, including entries with insufficient information.
    /// This is intentionally not a list of supported or enabled requests.
    public func candidates(for context: DiagnosticECUContext) -> [DiagnosticCommandDefinition] {
        definitions.filter { $0.qualification(for: context) != .doesNotMatch }
    }

    /// All fully scoped variants that match the supplied identity. More than
    /// one result can exist for the same request; the caller must not silently
    /// take the first one. Matching alone does not establish verification.
    public func matching(context: DiagnosticECUContext) -> [DiagnosticCommandDefinition] {
        definitions.filter { $0.qualification(for: context) == .matches }
    }

    /// Explicitly scoped, verified definitions with evidence. This method does
    /// not send or enable requests, resolve conflicts, or authorize a session.
    public func verifiedDefinitions(for context: DiagnosticECUContext) -> [DiagnosticCommandDefinition] {
        matching(context: context).filter {
            $0.verification.status == .verified && !$0.verification.evidenceReferences.isEmpty
        }
    }
}

public struct DiagnosticDecodedSignal: Sendable, Hashable {
    public let definitionID: String
    public let signalID: String
    public let rawValue: Int64
    /// Nil means an explicit null sentinel, never zero substituted for missing
    /// or malformed bytes. Decode errors fail the entire response instead.
    public let value: Double?
    public let unit: String
    public let enumerationLabel: String?
}

public enum DiagnosticDefinitionError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidDefinition(definitionID: String, reason: String)
    case duplicateDefinitionID(String)
    case duplicateSignalID(definitionID: String, signalID: String)
    case missingResponseAddress
    case unexpectedResponseAddress(expected: UInt32, actual: UInt32)
    case responsePrefixMismatch
    case insufficientData(expectedAtLeast: Int, actual: Int)
    case unexpectedDataLength(expected: Int, actual: Int)
    case nonFiniteValue(signalID: String)
    case valueOutOfRange(signalID: String, value: Double)

    public var description: String {
        switch self {
        case let .invalidDefinition(id, reason): return "Invalid diagnostic definition \(id): \(reason)"
        case let .duplicateDefinitionID(id): return "Duplicate diagnostic definition ID: \(id)"
        case let .duplicateSignalID(id, signal): return "Duplicate signal ID \(signal) in \(id)."
        case .missingResponseAddress: return "The definition has no explicit response address."
        case let .unexpectedResponseAddress(expected, actual):
            return "Expected response address \(String(expected, radix: 16)), received \(String(actual, radix: 16))."
        case .responsePrefixMismatch: return "Response does not begin with the exact positive response prefix."
        case let .insufficientData(expected, actual): return "Expected at least \(expected) data bytes, received \(actual)."
        case let .unexpectedDataLength(expected, actual): return "Expected exactly \(expected) data bytes, received \(actual)."
        case let .nonFiniteValue(signal): return "Scaling \(signal) produced a nonfinite value."
        case let .valueOutOfRange(signal, value): return "Scaled value \(value) is outside the declared range for \(signal)."
        }
    }
}

/// Pure offline decoding of reassembled diagnostic payloads. There is no
/// adapter, transport, discovery scan, polling, or live fixture data here.
public enum DiagnosticDefinitionDecoder {
    /// Also verifies routing when an observed ECU response address is supplied.
    /// An absent source receive address is an error; no `request + 8` fallback.
    public static func decode(response: [UInt8], from responseAddress: UInt32,
                              using definition: DiagnosticCommandDefinition) throws -> [DiagnosticDecodedSignal] {
        try definition.validate()
        guard let expected = definition.responseAddress else { throw DiagnosticDefinitionError.missingResponseAddress }
        guard expected == responseAddress else {
            throw DiagnosticDefinitionError.unexpectedResponseAddress(expected: expected, actual: responseAddress)
        }
        return try decode(response: response, using: definition)
    }

    /// Bytes-only offline interpretation. This cannot establish the sender's
    /// identity or vehicle support. Call the address-checked overload when the
    /// capture/session provides a receive address.
    public static func decode(response: [UInt8], using definition: DiagnosticCommandDefinition) throws -> [DiagnosticDecodedSignal] {
        let minimum = try definition.minimumDataLength()
        guard response.starts(with: definition.responsePrefix) else { throw DiagnosticDefinitionError.responsePrefixMismatch }
        let data = Array(response.dropFirst(definition.responsePrefix.count))
        guard data.count >= minimum else {
            throw DiagnosticDefinitionError.insufficientData(expectedAtLeast: minimum, actual: data.count)
        }
        if let exact = definition.exactDataLength, data.count != exact {
            throw DiagnosticDefinitionError.unexpectedDataLength(expected: exact, actual: data.count)
        }
        return try definition.signals.map { signal in
            let raw = rawValue(from: data, signal: signal)
            let scaled = Double(raw) * signal.scaling.multiplier / signal.scaling.divisor + signal.scaling.offset
            guard scaled.isFinite else { throw DiagnosticDefinitionError.nonFiniteValue(signalID: signal.id) }
            let isNull = signal.nullBounds.contains(scaled)
            if !isNull {
                if let minimum = signal.minimum, scaled < minimum {
                    throw DiagnosticDefinitionError.valueOutOfRange(signalID: signal.id, value: scaled)
                }
                if let maximum = signal.maximum, scaled > maximum {
                    throw DiagnosticDefinitionError.valueOutOfRange(signalID: signal.id, value: scaled)
                }
            }
            return DiagnosticDecodedSignal(
                definitionID: definition.id, signalID: signal.id, rawValue: raw,
                value: isNull ? nil : scaled, unit: signal.unit,
                enumerationLabel: isNull ? nil : signal.enumeration[raw])
        }
    }

    /// Called only after validating both field arithmetic and the whole span.
    private static func rawValue(from data: [UInt8], signal: DiagnosticSignalDefinition) -> Int64 {
        var raw: UInt64 = 0
        switch signal.byteOrder {
        case .bigEndian:
            let firstBit = signal.byteOffset * 8 + signal.bitOffset
            for position in 0..<signal.bitWidth {
                let bit = firstBit + position
                raw = (raw << 1) | UInt64((data[bit / 8] >> (7 - bit % 8)) & 1)
            }
        case .littleEndian:
            for byte in 0..<(signal.bitWidth / 8) {
                raw |= UInt64(data[signal.byteOffset + byte]) << (byte * 8)
            }
        }
        if signal.signed, raw & (UInt64(1) << (signal.bitWidth - 1)) != 0 {
            return Int64(raw) - Int64(UInt64(1) << signal.bitWidth)
        }
        return Int64(raw)
    }
}

private extension String {
    var diagnosticIsBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

private extension Optional where Wrapped == String {
    var diagnosticNonblank: String? {
        guard let value = self, !value.diagnosticIsBlank else { return nil }
        return value
    }
}
