import Foundation
import SSMKit

protocol CatalogRow: Encodable {
    var text: String { get }
}

struct CatalogCANComparison: CatalogRow {
    let id: String
    let title: String
    let ecuID: String
    let endpoint: DiagnosticEndpoint
    let reads: [DiagnosticCommandDefinition]
    let passiveFrameIDs: [UInt32]
    let passiveSource: String

    init(_ comparison: ForesterSJComparison) {
        id = comparison.kind.rawValue
        title = comparison.kind.title
        ecuID = comparison.ecuID
        endpoint = comparison.target.endpoint
        reads = comparison.reads.map(\.definition)
        passiveFrameIDs = comparison.kind.passiveFrameIDs
        passiveSource = comparison.kind.passiveSourceDescription
    }

    var text: String {
        let route = String(format: "%03X → %03X", endpoint.requestID, endpoint.responseID)
        let fields = reads.map { read in
            let request = read.request.map { String(format: "%02X", $0) }.joined(separator: " ")
            let unit = read.signals.first?.unit ?? ""
            return "\(request) \(read.name) (\(unit))"
        }
        return (["\(title) · ECU \(ecuID) · \(route)", passiveSource] + fields).joined(separator: "\n")
    }
}

struct CatalogProfile: CatalogRow {
    let id: String
    let title: String
    let ecuCount: Int
    var region: String?
    var vehicleID: String?
    var publication: String?

    var text: String { "\(id)\t\(title)\t\(ecuCount) ECU variants" }

    static func identifier(_ profile: SSM4Installation.Profile) -> String {
        // Some regional installations reuse both the vehicle and publication IDs for different years.
        profile.identityComponents
            .map { $0.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F") }
            .joined(separator: "/")
    }
}

extension CatalogProfile {
    init(_ profile: SSM4Installation.Profile) {
        self.init(id: Self.identifier(profile), title: profile.title, ecuCount: profile.ecuCount,
                  region: profile.region, vehicleID: profile.vehicleID, publication: profile.publication)
    }
}

private func applicabilityText(_ conditions: [SSM4Installation.Condition]?) -> String {
    guard let conditions else { return "conditions unspecified" }
    guard !conditions.isEmpty else { return "no conditions declared" }
    return conditions.map { condition in
        var fields = condition.attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        if let replacement = condition.replacementID { fields.insert("replacement=\(replacement)", at: 0) }
        return fields.joined(separator: ", ")
    }.joined(separator: " | ")
}

struct CatalogECU: CatalogRow {
    let id: String
    let system: String
    let componentID: String?
    let parameterCount: Int
    let codeCount: Int
    let conditions: [SSM4Installation.Condition]?
    let replacementIDs: [String]?

    init(_ ecu: SSM4ReferenceCatalog.ECU) {
        id = ecu.id
        system = ecu.system
        componentID = ecu.catalogComponentID
        parameterCount = ecu.dtm.count
        codeCount = ecu.dtc.count
        conditions = ecu.applicability
        replacementIDs = ecu.replacementIDs
    }

    var text: String {
        var fields = [id, system]
        if let componentID { fields.append("component \(componentID)") }
        fields += ["\(parameterCount) parameters", "\(codeCount) codes", applicabilityText(conditions)]
        if let replacementIDs, !replacementIDs.isEmpty { fields.append("replacements \(replacementIDs.joined(separator: ", "))") }
        return fields.joined(separator: "\t")
    }
}

struct CatalogParameter: CatalogRow {
    let ecuID: String
    let componentID: String?
    let channelID: String
    let pid: String
    let label: String
    let unit: String
    let conditions: [SSM4Installation.Condition]?
    let exportedSupportCheckCount: Int?

    init(ecu: SSM4ReferenceCatalog.ECU, parameter: SSM4ReferenceCatalog.Parameter) {
        ecuID = ecu.id
        componentID = ecu.catalogComponentID
        channelID = parameter.channelID
        pid = parameter.pid
        label = parameter.label
        unit = parameter.unit
        conditions = parameter.conditions
        exportedSupportCheckCount = parameter.exportedSupportCheckCount
    }

    var text: String {
        var fields = [ecuID, componentID ?? "", channelID, pid, label, unit, applicabilityText(conditions)]
        if let count = exportedSupportCheckCount { fields.append("exported support checks: \(count)") }
        return fields.joined(separator: "\t")
    }
}

struct CatalogCode: CatalogRow {
    let ecuID: String
    let componentID: String?
    let code: String
    let label: String
    let conditions: [SSM4Installation.Condition]?

    init(ecu: SSM4ReferenceCatalog.ECU, code: SSM4ReferenceCatalog.TroubleCode) {
        ecuID = ecu.id
        componentID = ecu.catalogComponentID
        self.code = code.code
        label = code.label
        conditions = code.conditions
    }

    var text: String { [ecuID, componentID ?? "", code, label, applicabilityText(conditions)].joined(separator: "\t") }
}

struct CatalogProcedure: CatalogRow {
    let id: String
    let title: String
    let ecuID: String
    let componentID: String?
    let system: String
    let channelIDs: [String]
    let codes: [String]
    let missingChannelIDs: [String]
    let missingTroubleCodes: [String]
    let conditions: [SSM4Installation.Condition]?

    init(ecu: SSM4ReferenceCatalog.ECU, reference: SSM4ReferenceCatalog.ServiceProcedureReference) {
        id = reference.id
        title = reference.title
        ecuID = ecu.id
        componentID = ecu.catalogComponentID
        system = ecu.system
        channelIDs = reference.parameters.map(\.channelID)
        codes = reference.troubleCodes.map(\.code)
        missingChannelIDs = reference.missingChannelIDs
        missingTroubleCodes = reference.missingTroubleCodes
        conditions = ecu.applicability
    }

    var text: String {
        var fields = [ecuID, componentID ?? "", id, title, "channels \(channelIDs.joined(separator: ", "))",
                      "codes \(codes.joined(separator: ", "))", applicabilityText(conditions)]
        if !missingChannelIDs.isEmpty { fields.append("missing channels \(missingChannelIDs.joined(separator: ", "))") }
        if !missingTroubleCodes.isEmpty { fields.append("missing codes \(missingTroubleCodes.joined(separator: ", "))") }
        return fields.joined(separator: "\t")
    }
}
