import Foundation

public enum DiagnosticCandidateGroup: String, Codable, Sendable, CaseIterable, Identifiable {
    case cvtAWD
    case abs
    case tpms

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .cvtAWD: return "CVT / AWD"
        case .abs: return "ABS"
        case .tpms: return "TPMS"
        }
    }

    fileprivate var route: DiagnosticEndpoint {
        switch self {
        case .cvtAWD: return .init(requestID: 0x7A3, responseID: 0x7AB)
        case .abs: return .init(requestID: 0x7B0, responseID: 0x7B8)
        case .tpms: return .init(requestID: 0x753, responseID: 0x75B)
        }
    }
}

public enum DiagnosticCandidateUsage: String, Codable, Sendable {
    case liveRead
    case identificationRead
}

/// The original debug condition, not a positive model-year applicability list.
public struct DiagnosticCandidateYearFilter: Codable, Sendable, Hashable {
    public let from: Int?
    public let to: Int?
    public let years: [Int]?
}

/// A source definition presented for an explicit read. Source transport hints
/// are retained as evidence only; loading or selecting this value performs no
/// vehicle I/O, discovery, ELM configuration or automatic polling.
public struct DiagnosticResearchCandidate: Decodable, Sendable, Identifiable {
    public let group: DiagnosticCandidateGroup
    public let usage: DiagnosticCandidateUsage
    public let sourceDebug: Bool?
    public let sourceDebugFilter: DiagnosticCandidateYearFilter?
    public let sourceFrequency: Double
    public let sourceTimeout: String?
    public let sourceFlowControlMode1: Bool?
    public let definition: DiagnosticCommandDefinition

    public var id: String { definition.id }
    public var allowsMonitoring: Bool { usage == .liveRead }
}

public enum DiagnosticCandidateCatalogError: Error, LocalizedError, Equatable {
    case missingResource
    case invalidCatalog(String)

    public var errorDescription: String? {
        switch self {
        case .missingResource: return "The bundled Forester research catalog is unavailable."
        case .invalidCatalog(let reason): return "The research catalog could not be loaded: \(reason)"
        }
    }
}

/// A bounded, independent source catalog. It never enters the legacy merged
/// ExtendedPID registry and never turns a positive response into verification.
public struct DiagnosticCandidateCatalog: Sendable {
    public let name: String
    /// The research question's year, not an assertion that these commands work.
    public let reviewedModelYear: Int
    public let source: DiagnosticSourceProvenance
    public let entries: [DiagnosticResearchCandidate]

    private struct Document: Decodable {
        let schemaVersion: Int
        let name: String
        let reviewedModelYear: Int
        let source: DiagnosticSourceProvenance
        let entries: [DiagnosticResearchCandidate]
    }

    public init(data: Data) throws {
        guard data.count <= 1_048_576 else {
            throw DiagnosticCandidateCatalogError.invalidCatalog("The file exceeds 1 MB.")
        }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.schemaVersion == 1, document.reviewedModelYear > 0,
              !document.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !document.entries.isEmpty else {
            throw DiagnosticCandidateCatalogError.invalidCatalog("Unsupported schema or missing catalog information.")
        }
        _ = try DiagnosticDefinitionCatalog(definitions: document.entries.map(\.definition))
        for entry in document.entries {
            let definition = entry.definition
            let endpoint = try definition.mode22ReadEndpoint()
            guard endpoint == entry.group.route,
                  definition.protocolName == "uds-on-isotp",
                  definition.provenance.contains(document.source),
                  definition.verification.status == .candidate,
                  definition.applicability.modelYears.isEmpty,
                  definition.applicability.ecuIdentifiers.isEmpty,
                  definition.applicability.calibrationIdentifiers.isEmpty,
                  entry.sourceFrequency.isFinite, entry.sourceFrequency > 0,
                  entry.sourceDebug == true || entry.sourceDebugFilter != nil else {
                throw DiagnosticCandidateCatalogError.invalidCatalog("Expected explicitly addressed, unqualified research candidates.")
            }
            let isSensorIdentification = endpoint.requestID == 0x753 && definition.request == [0x22, 0x10, 0x28]
            guard (entry.usage == .identificationRead) == isSensorIdentification else {
                throw DiagnosticCandidateCatalogError.invalidCatalog("TPMS identifiers must remain a read-once entry.")
            }
        }
        name = document.name
        reviewedModelYear = document.reviewedModelYear
        source = document.source
        entries = document.entries
    }

    public func entries(in group: DiagnosticCandidateGroup) -> [DiagnosticResearchCandidate] {
        entries.filter { $0.group == group }
    }

    public static func bundledForester() throws -> DiagnosticCandidateCatalog {
        guard let url = SSMResources.bundle?.url(forResource: "forester-research", withExtension: "json",
                                                subdirectory: "DiagnosticCandidates") else {
            throw DiagnosticCandidateCatalogError.missingResource
        }
        return try DiagnosticCandidateCatalog(data: Data(contentsOf: url))
    }
}

extension DiagnosticCommandDefinition {
    /// The route used by ECU Tools for one Mode 22 definition. Validate before
    /// populating locked address fields, so an invalid import cannot also feed
    /// the independent module-DTC action. No adapter operation occurs here.
    public func mode22ReadEndpoint(baudRate: UInt32 = 500_000,
                                  extendedID: Bool = false) throws -> DiagnosticEndpoint {
        try validate()
        guard request.count == 3, request[0] == 0x22,
              responsePrefix == [0x62, request[1], request[2]],
              let tx = requestAddress, let rx = responseAddress else {
            throw DiagnosticTransportError.invalidRequest(
                "ECU Tools selects one explicit Mode 22 read definition with both CAN addresses and its exact reply prefix.")
        }
        let endpoint = DiagnosticEndpoint(requestID: tx, responseID: rx,
                                          baudRate: baudRate, extendedID: extendedID)
        try endpoint.validate()
        return endpoint
    }
}
