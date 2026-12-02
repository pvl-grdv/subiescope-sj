import Foundation
import Testing
@testable import SSMKit

@Suite struct SSM4InstallationTests {
    @Test func importsVehicleVariantsWithoutProjectsOrJSON() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let db = root.appendingPathComponent("SUBARU/NA/DB")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func write(_ name: String, _ xml: String) throws {
            try xml.write(to: db.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try write("VehicleSystem.xml", """
            <VehicleSystemTable>
              <Vehicle Id="2000" PubNo="Demo" Comment="Demo vehicle">
                <VinCode VinMask="$00,$00,$00,$FF,$00,$00,$00,$00,$00,$FF"
                         VinPtn="$00,$00,$00,$53,$00,$00,$00,$00,$00,$48" LogicalType="2" Condition="1" />
                <System Id="3" Name="TM">
                  <Ecu Id="31001" ComponentId="1011" DataMonitorDb="31001_DTM.xml" DtcDb="31001_DTC.xml">
                    <Replace Id="F_Mode">
                      <CommSupport Sid="$22" Pid="$F100" DataMask="$FF" DataPtn="$AA" Condition="1" />
                    </Replace>
                  </Ecu>
                  <Ecu Id="31002" ComponentId="1012" DataMonitorDb="31001_DTM.xml" DtcDb="31001_DTC.xml" />
                </System>
              </Vehicle>
              <Vehicle Id="2000" PubNo="Demo" Comment="Demo vehicle alternate">
                <System Id="3" Name="TM"><Ecu Id="31002" ComponentId="1012" /></System>
              </Vehicle>
            </VehicleSystemTable>
            """)
        try write("M_English.xml", """
            <DiagWordsTable>
              <CData DicId="TM">Transmission</CData>
              <CData DicId="ATF">Demo temperature</CData>
              <CData DicId="TEMP_CODE">Temperature sensor</CData>
            </DiagWordsTable>
            """)
        try write("Component.xml", """
            <ComponentTable>
              <Component Id="1011" CommandDll="CMD_FhiCan.dll" ParameterId="101">
                <EcuAddress Id="$751" /><ToolAddress Id="$759" />
              </Component>
              <Component Id="1012" CommandDll="CMD_FhiCan.dll" ParameterId="108" N_TA="$03">
                <EcuAddress Id="$752" /><ToolAddress Id="$75A" />
              </Component>
            </ComponentTable>
            """)
        try write("Parameter.xml", """
            <ParameterTable>
              <Parameter Id="101" DataRate="500000" ProtocolId="$06" ConnectFlag="$00000000" TxFlag="$00000040" />
              <Parameter Id="108" DataRate="500000" ProtocolId="$06" ConnectFlag="$00000000" TxFlag="$000000C0" />
            </ParameterTable>
            """)
        try write("31001_DTM.xml", """
            <DataMonitorTable EcuId="31001">
              <Pid PidId="1" PidNo="$1000" SignalName="ATF" Unit="°C" Offset="-20">
                <CommSupport Sid="$22" Pid="$F100" DataMask="$FF" DataPtn="$AA" Condition="1" />
                <Pattern Data="$FF" Str="ATF" />
              </Pid>
            </DataMonitorTable>
            """)
        try write("31001_DTC.xml", """
            <DtcTable EcuId="31001"><Dtc DtcDisp="P0100" DtcName="TEMP_CODE" /></DtcTable>
            """)

        let installation = try SSM4Installation(directory: root)
        #expect(installation.profiles.count == 2)
        #expect(Set(installation.profiles.map(\.id)).count == 2)
        let profile = try #require(installation.preferredProfile)
        #expect(profile.region == "NA")
        #expect(installation.profiles(matchingVIN: "JF2SJ0000H0000000").map(\.id) == [profile.id])
        #expect(installation.profiles(matchingVIN: "JF2SK0000J0000000").isEmpty)
        let catalog = try installation.catalog(for: profile.id)
        #expect(catalog.profile == "NA · Demo vehicle")
        #expect(catalog.ecus.map(\.system) == ["Transmission", "Transmission"])
        #expect(catalog.ecus.map { $0.route?.requestID } == [0x751, 0x752])
        #expect(catalog.ecus.map { $0.route?.responseID } == [0x759, 0x75A])
        #expect(catalog.ecus.map { $0.route?.parameterID } == ["101", "108"])
        #expect(catalog.ecus.map { $0.route?.usesAdditionalAddressByte } == [false, true])
        #expect(catalog.ecus.first?.route?.bitRate == 500_000)
        #expect(catalog.ecus.first?.conditions.first?.attributes["Pid"] == "$F100")
        #expect(catalog.ecus.first?.dtm.first?.conditions?.first?.attributes["DataMask"] == "$FF")
        #expect(catalog.ecus.first?.dtm.first?.patterns?.first?.label == "Demo temperature")
        #expect(catalog.ecus.map { $0.dtm.first?.attributes?["Offset"] } == ["-20", "-20"])
        #expect(catalog.ecus.map { $0.dtc.first?.label } == ["Temperature sensor", "Temperature sensor"])
        #expect(try SSM4Installation(directory: db).profiles == installation.profiles)
        #expect(try SSM4Installation(sourceURL: db.appendingPathComponent("VehicleSystem.xml")).profiles
                == installation.profiles)
        #expect(throws: SSM4Installation.ImportError.self) {
            _ = try SSM4Installation(sourceURL: db.appendingPathComponent("31001_DTM.xml"))
        }

        // An absent or partial translated dictionary must preserve the base catalog.
        let fallback = try installation.catalog(for: profile.id, language: .russian)
        #expect(fallback.ecus.first?.dtm.first?.label == "Demo temperature")
        try write("M_Russian.xml", """
            <DiagWordsTable>
              <CData DicId="ATF">Температура жидкости</CData>
              <CData DicId="TEMP_CODE"> </CData>
            </DiagWordsTable>
            """)
        let localized = try installation.catalog(for: profile.id, language: .russian)
        #expect(localized.ecus.first?.dtm.first?.label == "Температура жидкости")
        #expect(localized.ecus.first?.dtm.first?.patterns?.first?.label == "Температура жидкости")
        #expect(localized.ecus.first?.route?.requestID == catalog.ecus.first?.route?.requestID)
        #expect(localized.ecus.first?.dtm.first?.attributes == catalog.ecus.first?.dtm.first?.attributes)
        #expect(localized.ecus.first?.system == "Transmission")
        #expect(localized.ecus.first?.dtc.first?.label == "Temperature sensor")

        try write("31001_DTM.xml", "<Invalid/>")
        #expect(throws: SSM4Installation.ImportError.self) {
            try installation.catalog(for: profile.id)
        }
    }

    @Test func opensLocalFactoryXMLWhenSupplied() throws {
        guard let path = ProcessInfo.processInfo.environment["SSM4_TEST_SOURCE"] else { return }
        let installation = try SSM4Installation(sourceURL: URL(fileURLWithPath: path))
        let profile = try #require(installation.preferredProfile)
        let catalog = try installation.catalog(for: profile.id)
        #expect(catalog.ecus.count == profile.ecuCount)
        #expect(catalog.ecus.contains { !$0.dtm.isEmpty })
        #expect(catalog.ecus.contains { !$0.dtc.isEmpty })
        if catalog.profile == "NA-Forester-17MY" {
            let reads = catalog.ecus.flatMap { ecu in
                ecu.dtm.compactMap { catalog.factoryRead(for: ecu, parameter: $0) }
            }
            #expect(reads.count == 6)
            #expect(Set(reads.map { $0.definition.signals[0].unit }) == ["°C", "%", "V", "A"])
        }
    }

    @Test func chargingGaugeRejectsAnUnexpectedCurrentScale() throws {
        func currentRow(divisor: Int) throws -> SSM4ReferenceCatalog.Parameter {
            let json = """
                {
                  "channel_id": "725", "pid": "$1322", "label": "Test current", "unit": "A",
                  "attributes": {
                    "ByteLength": "4", "BytePos": "1", "BitPos": "7", "BitSize": "32",
                    "Endian": "0", "Sign": "0", "Significant": "1", "ConvMethod": "2",
                    "LsbMul": "10", "LsbDiv": "\(divisor)", "Offset": "-20000"
                  },
                  "conditions": [], "patterns": [], "variableScaling": []
                }
                """
            return try JSONDecoder().decode(SSM4ReferenceCatalog.Parameter.self, from: Data(json.utf8))
        }
        let read = try #require(SSM4ChargingCheck.gaugeRead(for: try currentRow(divisor: 1000)))
        let decoded = try DiagnosticDefinitionDecoder.decode(
            response: [0x62, 0x13, 0x22, 0x00, 0x1E, 0x7E, 0xA4], from: 0x7E8, using: read.definition)
        let value = try #require(decoded.first?.value)
        #expect(abs(value + 1.5) < 0.000001)
        let conversion = try #require(read.loggerParameter.conversions.first)
        #expect(conversion.formatted(value) == "-1.50")
        #expect(conversion.gaugeMin == -150)
        #expect(conversion.gaugeMax == 150)
        #expect(SSM4ChargingCheck.gaugeRead(for: try currentRow(divisor: 100)) == nil)
    }

    @Test func foresterChargingRowsUseTheEngineRouteAndLocalDefinitions() throws {
        guard let source = ProcessInfo.processInfo.environment["SSM4_TEST_SOURCE"] else { return }
        let installation = try SSM4Installation(sourceURL: URL(fileURLWithPath: source))
        let profile = try #require(installation.preferredProfile)
        let catalog = try installation.catalog(for: profile.id)
        let check = try #require(catalog.chargingCheck)
        #expect(check.target.endpoint == .engine)
        #expect(check.channels.map(\.id) == [0x1135, 0x1136, 0x1137, 0x10B2, 0x1321, 0x1322, 0x1323, 0x1324])
        let engine = try #require(catalog.ecus.first { $0.id == "12002" })
        let liveReads = engine.dtm.compactMap { catalog.factoryRead(for: engine, parameter: $0) }
        #expect(liveReads.map(\.definition.request) == [[0x22, 0x10, 0xB2], [0x22, 0x13, 0x21], [0x22, 0x13, 0x22]])
        let charge = try #require(check.channels.last)
        let sample = charge.interpret(.init(responseID: 0x7E8, payload: [0x62, 0x13, 0x24, 0x02, 0xED]))
        if case .value(let signal) = sample { #expect(signal.value == 74.9) }
        else { Issue.record("Expected a valid state of charge") }
        let mode = check.channels[2].interpret(.init(responseID: 0x7E8, payload: [0x62, 0x11, 0x37, 0x01]))
        if case .value(let signal) = mode { #expect(signal.enumerationLabel == "ExHigh") }
        else { Issue.record("Expected the alternator mode label from the factory dictionary") }
        let rejected = charge.interpret(.init(responseID: 0x7E8, payload: [0x7F, 0x22, 0x31]))
        if case .rejected(0x31) = rejected {} else { Issue.record("Expected the ECU's rejection code") }
        let invalidPackets: [[UInt8]] = [[0x62, 0x13, 0x24, 0x02], [0x62, 0x13, 0x24, 0xFF, 0xFF],
                                         [0x62, 0x13, 0x21, 0x02, 0xED]]
        for packet in invalidPackets {
            let result = charge.interpret(.init(responseID: 0x7E8, payload: packet))
            if case .invalidReply = result {} else { Issue.record("Expected an invalid reply") }
        }
    }

    @Test func chargingSnapshotKeepsVoltageSourcesAndLegacyRowsSeparate() throws {
        let engine = SSM4ChargingCheck.engineVoltage
        let reply = DiagnosticReply(responseID: 0x7E8, payload: [0x41, 0x42, 0x35, 0xB6])
        let voltage = try #require(engine.voltageMeasurement(from: engine.interpret(reply)))
        let port = try #require(SSM4ChargingCheck.VoltageSource.openPort.measurement(12.375))
        let original = [
            DiagnosticSnapshot.Row(label: "Old localized label", value: "13,8 V"),
            .init(label: "ECM supply", value: "13.750 V", measurement: voltage),
            .init(label: "OpenPort supply", value: "12.375 V", measurement: port)
        ]
        let restored = try JSONDecoder().decode([DiagnosticSnapshot.Row].self, from: JSONEncoder().encode(original))
        let measurements = restored.compactMap(\.measurement)
        #expect(restored == original)
        #expect(SSM4ChargingCheck.VoltageSource.engineECU.value(in: measurements) == 13.750)
        #expect(SSM4ChargingCheck.VoltageSource.openPort.value(in: measurements) == 12.375)
        #expect(SSM4ChargingCheck.VoltageSource.batteryTerminals.value(in: measurements) == nil)
        #expect(engine.voltageMeasurement(from: .rejected(0x31)) == nil)
        #expect(SSM4ChargingCheck.VoltageSource.openPort.measurement(.nan) == nil)
    }

    @Test func chargingCheckUsesStandardECMSupplyVoltage() {
        let channel = SSM4ChargingCheck.engineVoltage
        #expect(channel.definition.request == [0x01, 0x42])
        let reply = DiagnosticReply(responseID: 0x7E8, payload: [0x41, 0x42, 0x35, 0xB6])
        if case .value(let signal) = channel.interpret(reply) { #expect(signal.value == 13.750) }
        else { Issue.record("Expected a valid standard ECM supply voltage") }
    }
}
