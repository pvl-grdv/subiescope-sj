import SSMKit
import SwiftUI

struct SSM4ProcedureReferenceView: View {
    @Environment(AppModel.self) private var model
    @Environment(DiagnosticWorkspace.self) private var workspace
    let reference: SSM4ReferenceCatalog.ServiceProcedureReference
    let selection: SSM4ReferenceSource.Selection

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(reference.title).font(.title2).fontWeight(.semibold)
                    Text("\(reference.system) · ECU \(reference.ecuID) · \(selection.catalog.profile)")
                        .foregroundStyle(.secondary)
                    Text("Offline reference · \(selection.url.lastPathComponent)")
                        .help(selection.url.path)
                        .foregroundStyle(.secondary)
                }
                GroupBox("Parameters") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(reference.parameters.enumerated()), id: \.offset) { _, parameter in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(parameter.label)
                                Text("Channel \(parameter.channelID) · \(parameter.pid) · \(parameter.unit)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if selection.installation != nil {
                            Text("For live readings, identify this block in Blocks using OpenPort 2.0.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !reference.missingChannelIDs.isEmpty {
                            Text("Missing channel definitions: \(reference.missingChannelIDs.joined(separator: ", "))")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GroupBox("Related Trouble Code Definitions") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(reference.troubleCodes.enumerated()), id: \.offset) { _, code in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(code.code).monospaced()
                                Text(code.label)
                            }
                        }
                        if !reference.missingTroubleCodes.isEmpty {
                            Text("Missing trouble code definitions: \(reference.missingTroubleCodes.joined(separator: ", "))")
                                .foregroundStyle(.secondary)
                        }
                        Button("Open Code Reference") {
                            workspace.selectCodeBlock(reference.ecuIndex, in: selection)
                            workspace.showCodeCatalog = true
                            model.section = .diagnostics
                        }
                        .disabled(reference.troubleCodes.isEmpty)
                        .help(reference.troubleCodes.isEmpty ? "This reference has no matching trouble code definitions."
                              : "Look up trouble codes for this variant.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
    }
}
