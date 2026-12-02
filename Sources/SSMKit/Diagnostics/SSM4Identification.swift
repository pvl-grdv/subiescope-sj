import Foundation

struct SSM4IdentityPattern: Decodable, Sendable {
    let mask: [UInt8]
    let value: [UInt8]

    func matches(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 3, mask.count == bytes.count, value.count == bytes.count else { return false }
        return bytes.indices.allSatisfy { bytes[$0] & mask[$0] == value[$0] & mask[$0] }
    }
}

/// A single supported physical route in the selected local SSM4 profile.
public struct SSM4IdentificationTarget: Identifiable, Sendable {
    public struct Selection: Sendable {
        public let candidates: [Int]
        public let tableIndex: Int
        /// A factory SSMID mask matched the single remaining variant.
        public let exactVariant: Bool
    }

    struct Candidate: Sendable {
        let index: Int
        let parameters: String?
        let codes: String?
        let patterns: [SSM4IdentityPattern]
    }

    public let endpoint: DiagnosticEndpoint
    let candidates: [Candidate]
    public var id: DiagnosticEndpoint { endpoint }
    public var candidateIndices: [Int] { candidates.map(\.index) }

    public func select(ssmID: [UInt8]) -> Selection? {
        guard ssmID.count == 3 else { return nil }
        let matching = candidates.filter { candidate in
            candidate.patterns.isEmpty || candidate.patterns.contains { $0.matches(ssmID) }
        }
        guard let first = matching.first, first.parameters != nil || first.codes != nil,
              matching.allSatisfy({ $0.parameters == first.parameters && $0.codes == first.codes }) else { return nil }
        return Selection(candidates: matching.map(\.index), tableIndex: first.index,
                         exactVariant: matching.count == 1 && !first.patterns.isEmpty)
    }

    public func identify(reply: DiagnosticReply?) throws -> SSM4IdentificationResult {
        guard let reply else { return .noReply }
        do {
            let bytes = try DiagnosticResponse.data(in: reply, endpoint: endpoint,
                                                    requestService: 0x22, positivePrefix: [0x62, 0xF1, 0])
            guard bytes.count == 3 else {
                throw DiagnosticTransportError.malformed("An SSMID response must contain exactly three data bytes.")
            }
            return .identified(ssmID: bytes, selection: select(ssmID: bytes))
        } catch DiagnosticTransportError.negativeResponse(_, let code) {
            return .rejected(code)
        }
    }

    static func hexBytes(_ input: String) -> [UInt8]? {
        let digits = Array(input.utf8)
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: digits.count, by: 2) {
            let pair = String(decoding: digits[index..<(index + 2)], as: UTF8.self)
            guard pair.allSatisfy(\.isHexDigit), let byte = UInt8(pair, radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }
}

public enum SSM4IdentificationResult: Sendable {
    case identified(ssmID: [UInt8], selection: SSM4IdentificationTarget.Selection?)
    case noReply
    case rejected(UInt8)
}

extension SSM4ReferenceCatalog {
    public var identificationTargets: [SSM4IdentificationTarget] {
        guard profile == "NA-Forester-17MY" else { return [] }
        var groups: [DiagnosticEndpoint: [SSM4IdentificationTarget.Candidate]] = [:]
        for (index, ecu) in ecus.enumerated() {
            // A secondary system qualified through an external ECU (e.g. the
            // brake vacuum pump) cannot be identified by this route's SSMID.
            guard ecu.identityNeedsExternalCheck != true else { continue }
            guard let route = ecu.route, route.handler == "CMD_FhiCan.dll", route.protocolID == 6,
                  route.bitRate == 500_000, route.connectFlags == 0, route.transmitFlags == 0x40,
                  route.additionalAddress == nil,
                  let request = route.requestID, let response = route.responseID else { continue }
            let endpoint = DiagnosticEndpoint(requestID: request, responseID: response)
            guard (try? endpoint.validate()) != nil else { continue }
            groups[endpoint, default: []].append(.init(
                index: index, parameters: ecu.sourceTables?["DataMonitorDb"],
                codes: ecu.sourceTables?["DtcDb"], patterns: ecu.identityPatterns ?? []
            ))
        }
        return groups.map { SSM4IdentificationTarget(endpoint: $0.key, candidates: $0.value) }.sorted {
            if $0.endpoint == .engine { return $1.endpoint != .engine }
            if $1.endpoint == .engine { return false }
            if $0.endpoint.requestID == $1.endpoint.requestID { return $0.endpoint.responseID < $1.endpoint.responseID }
            return $0.endpoint.requestID < $1.endpoint.requestID
        }
    }
}
