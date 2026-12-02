import Foundation
import Testing
@testable import SSMKit

@Suite("SSM4 offline reference catalogs")
struct SSM4ReferenceCatalogTests {
    @Test func canonicalSourceIdentitySurvivesAliasesAndDistinguishesRetargeting() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let first = root.appendingPathComponent("first.json")
        let second = root.appendingPathComponent("second.json")
        let alias = root.appendingPathComponent("selected.json")
        try Data("{}".utf8).write(to: first)
        try Data("{}".utf8).write(to: second)
        try manager.createSymbolicLink(at: alias, withDestinationURL: first)

        let canonical = SSM4ReferenceCatalog.canonicalSourceURL
        let savedViaAlias = canonical(alias)
        let savedViaTarget = canonical(first)
        #expect(savedViaAlias == canonical(first))
        #expect(savedViaTarget == canonical(alias))
        #expect(savedViaAlias != canonical(second))

        try manager.removeItem(at: alias)
        try manager.createSymbolicLink(at: alias, withDestinationURL: second)
        #expect(canonical(alias) == canonical(second))
        #expect(savedViaAlias != canonical(alias))
        #expect(savedViaAlias == canonical(first))
    }

    @Test func preservesOfflineVariantIdentityFromVersionOneExports() throws {
        let json = """
        {"schema_version":1,"profile":"Fixture","ecus":[
          {"id":"x","system":"First","component_id":"C1","replacement_ids":["R1"],"dtm":[],"dtc":[]},
          {"id":"x","system":"Second","component_id":"C2","replacementIDs":["R2"],"dtm":[],"dtc":[]},
          {"id":"y","system":"Third","component_id":"","dtm":[],"dtc":[]}]}
        """
        let rows = try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: Data(json.utf8)).ecus
        #expect(rows.map(\.catalogComponentID) == ["C1", "C2", nil])
        #expect(rows.map(\.replacementIDs) == [["R1"], ["R2"], nil])
        #expect(rows.allSatisfy { $0.route == nil && $0.applicability == nil })
    }

    @Test func preservesRepeatedIdentifiersAndEmptyTables() throws {
        let json = """
        {"schema_version":1,"profile":"Test","ecus":[
          {"id":"abc","system":"Example","dtm":[
             {"channel_id":"1","pid":"123","label":"First","unit":"V","attributes":{"BytePos":"1"}},
             {"channel_id":"2","pid":"123","label":"Second","unit":"V"}],
           "dtc":[{"code":"X001","label":"Example"}]},
          {"id":"def","system":"Empty","dtm":[],"dtc":[]}]}
        """
        let catalog = try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: Data(json.utf8))
        #expect(catalog.profile == "Test")
        #expect(catalog.ecus.map(\.system) == ["Example", "Empty"])
        #expect(catalog.ecus[0].dtm.map(\.pid) == ["123", "123"])
        #expect(catalog.ecus[0].dtm[0].attributes?["BytePos"] == "1")
        #expect(catalog.ecus[0].dtc[0].code == "X001")
        #expect(catalog.ecus[1].dtm.isEmpty)
    }

    @Test func importsPatternAttributesFromCLICatalogs() throws {
        let json = """
        {"schema_version":1,"profile":"Test","ecus":[{
          "id":"abc","system":"Example","dtc":[],"dtm":[
            {"channel_id":"1","pid":"1000","label":"Demo","unit":"V",
             "patterns":[{"label":"Unavailable","Value":"FF","Str":"DEMO_UNAVAILABLE"},
                         {"label":"Ready","attributes":{"Value":"00"}}]}
          ]}]}
        """
        let catalog = try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: Data(json.utf8))
        let patterns = try #require(catalog.ecus.first?.dtm.first?.patterns)
        #expect(patterns.map(\.label) == ["Unavailable", "Ready"])
        #expect(patterns.map { $0.attributes["Value"] } == ["FF", "00"])
        #expect(patterns.first?.attributes["label"] == nil)
    }

    @Test func rejectsUnknownSchemaAndIncompatibleRows() {
        for json in [
            #"{"schema_version":2,"profile":"Test","ecus":[]}"#,
            #"{"schema_version":1,"profile":"Test","ecus":[{"id":"abc","system":"Example","dtm":[]}]}"#
        ] {
            #expect(throws: DecodingError.self) {
                try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: Data(json.utf8))
            }
        }
    }

    @Test func cvtFluidLevelInspectionUsesTheMatchingVariantAndItsDefinitions() throws {
        let catalog = try foresterCatalog()
        let procedure = try #require(catalog.serviceProcedures.first)

        #expect(catalog.serviceProcedures.count == 1)
        #expect(procedure.ecuID == "12022")
        #expect(procedure.parameters.map(\.channelID) == ["320"])
        #expect(procedure.parameters.map(\.pid) == ["$1000"])
        #expect(procedure.parameters.map(\.unit) == ["°C"])
        #expect(procedure.parameters.first?.attributes?["Offset"] == "-20")
        #expect(procedure.troubleCodes.map(\.code).sorted() == ["P0711", "P0712", "P0713"])
        #expect(procedure.missingChannelIDs.isEmpty)
        #expect(procedure.missingTroubleCodes.isEmpty)
    }

    @Test func serviceReferencesResolveTheCurrentIndexAndSkipAmbiguousVariants() throws {
        let catalog = try foresterCatalog()
        #expect(catalog.serviceProcedures.first?.ecuIndex == 1)
        let reordered = SSM4ReferenceCatalog(profile: catalog.profile, ecus: Array(catalog.ecus.reversed()))
        #expect(reordered.serviceProcedures.first?.ecuIndex == 0)
        let repeated = SSM4ReferenceCatalog(profile: catalog.profile, ecus: catalog.ecus + [catalog.ecus[1]])
        #expect(repeated.serviceProcedures.isEmpty)
    }

    @Test func reportsIncompleteDefinitionsAndScopesTheProcedureToTheExactProfileAndECU() throws {
        let incomplete = try foresterCatalog(channelID: "999", code: "P0700")
        let procedure = try #require(incomplete.serviceProcedures.first)
        #expect(procedure.parameters.isEmpty)
        #expect(procedure.missingChannelIDs == ["320"])
        #expect(procedure.troubleCodes.map(\.code).sorted() == ["P0712", "P0713"])
        #expect(procedure.missingTroubleCodes == ["P0711"])

        let otherProfile = try foresterCatalog(profile: "another-car")
        let otherCVT = try foresterCatalog(ecuID: "12029")
        #expect(otherProfile.serviceProcedures.isEmpty)
        #expect(otherCVT.serviceProcedures.isEmpty)
    }

    private func foresterCatalog(
        profile: String = "NA-Forester-17MY",
        ecuID: String = "12022",
        channelID: String = "320",
        code: String = "P0711"
    ) throws -> SSM4ReferenceCatalog {
        let json = """
        {"schema_version":1,"profile":"\(profile)","ecus":[
          {"id":"12028","system":"Transmission","dtm":[
             {"channel_id":"320","pid":"$0000","label":"Another variant","unit":"°C"}],
           "dtc":[{"code":"P0711","label":"Another variant"}]},
          {"id":"\(ecuID)","system":"Transmission","dtm":[
             {"channel_id":"\(channelID)","pid":"$1000","label":"Demo temperature","unit":"°C","attributes":{"Offset":"-20"}},
             {"channel_id":"400","pid":"$1001","label":"Demo speed","unit":"rpm"}],
           "dtc":[{"code":"\(code)","label":"Range/performance"},{"code":"P0712","label":"Circuit low"},
                  {"code":"P0713","label":"Circuit high"},{"code":"P0705","label":"Range switch"}]}]}
        """
        return try JSONDecoder().decode(SSM4ReferenceCatalog.self, from: Data(json.utf8))
    }
}
