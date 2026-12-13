import Foundation

public struct MonitorPair: Sendable, Encodable {
    public let channelID: String
    public let family: String
    public let did: String
    public let referenceID: String
    public let reference: String
    public let unit: String
    public let diagnostic: MonitorPoint
    public let broadcast: MonitorPoint
    public let offsetMicroseconds: Int
    public let diagnosticMinusCAN: Double
}

/// Decode only actual replies with a matching factory definition and a measured adapter timestamp.
/// Identity markers and rejections remain in the session record. They are never plotted as values.
struct MonitorModuleSignals {
    let traces: [MonitorSeries]
    var warnings: [String] = []
    private var fields: [String: (family: String, did: String)] = [:]

    init(events: [CANSessionSummary.Event], sets: [ForesterSJReadSet], start: Double, end: Double) {
        var channels: [String: MonitorChannel] = [:]
        var samples: [String: [MonitorPoint]] = [:]
        var labels: [String: [Int: String]] = [:]
        var skipped = 0
        var identified = Set<String>()
        for event in events {
            guard let family = event.ecuFamily,
                  let set = sets.first(where: { $0.family == family }),
                  event.txID == set.target.endpoint.requestID, event.rxID == set.target.endpoint.responseID else {
                if event.readSetStatus == "read" { skipped += 1 }
                continue
            }
            if event.readSetStatus == "identified" { identified.insert(family); continue }
            guard event.readSetStatus == "read" else { continue }
            guard identified.contains(family), let did = event.diagnosticIdentifier, let code = event.diagnosticCode,
                  let stamp = event.adapterTimeMicroseconds, !event.estimatedAdapterTime,
                  let payload = event.payload, let rx = event.rxID,
                  let read = set.reads.first(where: {
                      $0.definition.request == [0x22, UInt8(did >> 8), UInt8(truncatingIfNeeded: did)]
                  }),
                  let decoded = try? read.decodeSignals(.init(responseID: rx, payload: payload)) else {
                skipped += 1
                continue
            }
            let time = Double(stamp) / 1_000_000
            guard time >= start, time <= end else { skipped += 1; continue }
            for (signal, definition) in zip(decoded, read.definition.signals) {
                let title = decoded.count > 1 ? definition.name : read.definition.name
                let id = definition.enumeration.isEmpty
                    ? MonitorChannel.factoryKey(family: family, number: signal.signalID, name: title, unit: signal.unit)
                    : MonitorChannel.key("ssm4", family, code, signal.signalID, signal.unit)
                if !definition.enumeration.isEmpty {
                    labels[id] = Dictionary(uniqueKeysWithValues: definition.enumeration.map { (Int($0.key), $0.value) })
                }
                channels[id] = .init(id: id, name: title, unit: signal.unit, group: "SSM4 · \(family) · \(code)")
                fields[id] = (family, code)
                samples[id, default: []].append(.init(time: time - start, value: signal.value ?? .nan, line: event.id))
            }
        }
        traces = channels.values.sorted { ($0.group, $0.name) < ($1.group, $1.name) }.map {
            MonitorSeries(channel: $0, points: samples[$0.id] ?? [], labels: labels[$0.id] ?? [:])
        }
        if skipped > 0 {
            warnings.append(sets.isEmpty
                ? "Select the NA MY2017 SSM4 XML in Diagnostic Data and reopen to decode \(skipped) replies."
                : "\(skipped) replies lack a matching route, layout, identity or measured time in this capture.")
        }
    }

    // The velocity labels KPH and km/h represent the same units, as do degree and deg.
    // No rescaling of candidate fields, inferred timestamps or comparison between trips.
    private static let mapping: [String: (signal: String, diagnosticUnit: String, canUnit: String)] = [
        "12002/F40C": ("0x140/Engine_RPM", "rpm", "rpm"),
        "12002/F405": ("0x360/Coolant_Temp", "°C", "°C"),
        "12002/F45C": ("0x360/Oil_Temp", "°C", "°C"),
        "12022/10D2": ("0x368/CVTF_Temp", "°C", "°C"),
        "12052/1029": ("0x002/Steering_Angle", "deg", "degree"),
        "12052/1024": ("0x0D4/FR", "km/h", "KPH"),
        "12052/1025": ("0x0D4/FL", "km/h", "KPH"),
        "12052/1026": ("0x0D4/RR", "km/h", "KPH"),
        "12052/1027": ("0x0D4/RL", "km/h", "KPH")
    ]

    func pairs(references: [String: String], traces all: [MonitorSeries]) -> [MonitorPair] {
        var result: [MonitorPair] = []
        for trace in traces {
            guard let field = fields[trace.id],
                  let mapping = Self.mapping["\(field.family)/\(field.did)"],
                  trace.channel.unit == mapping.diagnosticUnit,
                  let id = references[mapping.signal], let can = all.first(where: { $0.id == id }),
                  can.channel.unit == mapping.canUnit else { continue }
            for point in trace.points {
                guard let nearby = can.nearest(to: point.time, within: 0.1) else { continue }
                result.append(.init(channelID: trace.id, family: field.family, did: field.did,
                                    referenceID: id, reference: mapping.signal, unit: trace.channel.unit,
                                    diagnostic: point, broadcast: nearby,
                                    offsetMicroseconds: Int(((nearby.time - point.time) * 1_000_000).rounded()),
                                    diagnosticMinusCAN: point.value - nearby.value))
            }
        }
        return result.sorted { $0.diagnostic.time < $1.diagnostic.time }
    }
}
