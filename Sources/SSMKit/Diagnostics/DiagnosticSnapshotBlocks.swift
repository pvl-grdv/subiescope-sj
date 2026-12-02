import Foundation

public extension DiagnosticSnapshot {
    /// The block recorded by a diagnostic operation. IDs apply within the selected snapshot.
    struct Block: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }

        public static let engine = Block(id: "engine", name: "Engine")
        public static let unassigned = Block(id: "unassigned", name: "Unassigned results")

        public init(endpoint: DiagnosticEndpoint, name: String? = nil) {
            let tx = String(endpoint.requestID, radix: 16, uppercase: true)
            let rx = String(endpoint.responseID, radix: 16, uppercase: true)
            let width = endpoint.extendedID ? "-extended" : ""
            let speed = endpoint.baudRate == 500_000 ? "" : "-\(endpoint.baudRate)"
            self.init(id: "can-\(tx)-\(rx)\(width)\(speed)", name: name ?? "CAN \(tx) → \(rx)")
        }
    }

    struct BlockResult: Encodable, Equatable, Sendable, Identifiable {
        public let id: String
        public fileprivate(set) var name: String
        public fileprivate(set) var reports: [Report]
    }

    /// A read-only projection. In a multi-block report each row appears once, in its own group.
    var blockResults: [BlockResult] {
        var groups: [String: BlockResult] = [:]
        let legacy = LegacySnapshotBlocks(reports)
        for report in reports {
            let owner = report.block ?? legacy.block(for: report)
            var rows: [String: [Row]] = [:]
            var blocks: [String: Block] = [:]
            for row in report.rows {
                let block = row.block ?? owner ?? legacy.identificationBlock(for: row, in: report) ?? .unassigned
                rows[block.id, default: []].append(row)
                blocks[block.id] = block
            }
            if report.rows.isEmpty {
                let block = owner ?? .unassigned
                blocks[block.id] = block
            }
            for (id, block) in blocks {
                let slice = Report(id: report.id, section: report.section, title: report.title, capturedAt: report.capturedAt,
                                   rows: rows[id] ?? [], note: report.note, block: block)
                if groups[id] == nil {
                    groups[id] = BlockResult(id: id, name: block.name, reports: [])
                } else if let existing = groups[id]?.name, let route = LegacySnapshotBlocks.routeLabel(existing),
                          id == route.id || id.hasPrefix(route.id + "-") {
                    // An identification or factory read may supply a name after a route-only report.
                    groups[id]?.name = block.name
                }
                groups[id]?.reports.append(slice)
            }
        }
        return groups.values.sorted { left, right in
            if left.id == Block.unassigned.id { return false }
            if right.id == Block.unassigned.id { return true }
            return left.id < right.id
        }
    }
}

/// Only recognizes stable writer IDs and the route/variant fields emitted by the older identification writer.
/// Never consults the current catalog, module titles, translated labels, trouble codes, or vehicle defaults.
private struct LegacySnapshotBlocks {
    typealias Block = DiagnosticSnapshot.Block
    typealias Report = DiagnosticSnapshot.Report
    typealias Row = DiagnosticSnapshot.Row

    private var identified: [String: [String: Block]] = [:]

    init(_ reports: [Report]) {
        for report in reports where report.section == .modules && report.id == "ecu-identification" {
            for row in report.rows {
                guard let detail = row.detail else { continue }
                let parts = detail.components(separatedBy: " · ECU ")
                guard parts.count == 2, Self.isDecimalID(parts[1]), let route = Self.route(parts[0]) else { continue }
                let block = row.block ?? Block(id: route.id, name: row.label)
                identified[parts[1], default: [:]][block.id] = block
            }
        }
    }

    func identificationBlock(for row: Row, in report: Report) -> Block? {
        guard report.section == .modules, report.id == "ecu-identification", let detail = row.detail else { return nil }
        let parts = detail.components(separatedBy: " · ECU ")
        guard let field = parts.first, let route = Self.route(field) else { return nil }
        if parts.count == 2, Self.isDecimalID(parts[1]), !row.label.isEmpty {
            return Block(id: route.id, name: row.label)
        }
        return route
    }

    func block(for report: Report) -> Block? {
        if report.section == .codes {
            if ["engine-obd", "engine-ssm"].contains(report.id) { return .engine }
            if report.id.hasPrefix("module-") { return Self.route(String(report.id.dropFirst("module-".count))) }
        }
        guard report.section == .modules else { return nil }
        let ecuID: String
        if report.id.hasPrefix("software-") {
            ecuID = String(report.id.dropFirst("software-".count))
        } else {
            let fields = report.id.components(separatedBy: ".")
            guard fields.count == 5, fields.prefix(3).elementsEqual(["ssm4", "na", "forester17my"]),
                  Self.isDecimalID(fields[4]) else { return nil }
            ecuID = fields[3]
        }
        guard Self.isDecimalID(ecuID) else { return nil }
        if let matches = identified[ecuID], matches.count == 1 { return matches.values.first }
        return Block(id: "ecu-\(ecuID)", name: "ECU \(ecuID)")
    }

    private static func isDecimalID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func routeLabel(_ name: String) -> Block? {
        guard name.hasPrefix("CAN ") else { return nil }
        return route(String(name.dropFirst(4)))
    }

    private static func route(_ text: String) -> Block? {
        let parts = text.components(separatedBy: " → ")
        guard parts.count == 2, let tx = UInt32(parts[0], radix: 16), let rx = UInt32(parts[1], radix: 16),
              tx <= 0x1FFF_FFFF, rx <= 0x1FFF_FFFF, tx != rx,
              String(tx, radix: 16, uppercase: true) == parts[0],
              String(rx, radix: 16, uppercase: true) == parts[1] else { return nil }
        // Legacy module reports recorded only the two identifiers.
        return Block(id: "can-\(parts[0])-\(parts[1])", name: "CAN \(text)")
    }
}

public extension DiagnosticSnapshot.Report {
    static func moduleCodes(_ report: UDSTroubleCodeReport, endpoint: DiagnosticEndpoint) -> Self {
        let rows = report.records.map {
            DiagnosticSnapshot.Row(label: String(format: "%06X", $0.code),
                                   value: String(format: "Status 0x%02X", $0.status))
        }
        let note = rows.isEmpty ? "No records for the requested status mask." :
            String(format: "Status availability 0x%02X", report.statusAvailabilityMask)
        return moduleCodeReport(endpoint: endpoint, capturedAt: report.reply.receivedAt, rows: rows, note: note)
    }

    static func moduleCodeFailure(_ failure: DiagnosticTransportError, endpoint: DiagnosticEndpoint,
                                  capturedAt: Date = Date()) -> Self {
        let outcome: String
        switch failure {
        case .preSendBacklog: outcome = "Request not sent"
        case .timeout: outcome = "Read timed out"
        case .disconnected: outcome = "Connection lost"
        case .negativeResponse(0x19, 0x11), .negativeResponse(0x19, 0x12): outcome = "Function not supported"
        case .negativeResponse: outcome = "Request rejected"
        default: outcome = "Read failed"
        }
        return moduleCodeReport(endpoint: endpoint, capturedAt: capturedAt,
                                rows: [.init(label: "Trouble-code read", value: outcome)], note: failure.localizedDescription)
    }

    private static func moduleCodeReport(endpoint: DiagnosticEndpoint, capturedAt: Date,
                                         rows: [DiagnosticSnapshot.Row], note: String) -> Self {
        let request = String(endpoint.requestID, radix: 16, uppercase: true)
        let response = String(endpoint.responseID, radix: 16, uppercase: true)
        let route = "\(request) → \(response)"
        return Self(id: "module-\(route)", section: .codes, title: "Module codes · \(route)", capturedAt: capturedAt,
                    rows: rows, note: note, block: .init(endpoint: endpoint))
    }
}
