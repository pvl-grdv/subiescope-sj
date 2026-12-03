import Foundation

/// What was learned about the car and the adapter when connecting.
public struct OBDInfo: Equatable, Sendable {
    /// e.g. "ELM327 v2.3"
    public var adapter: String
    /// e.g. "ISO 15765-4 (CAN 11/500)"
    public var protocolName: String
    public var supportedPIDs: Set<UInt8>
    public var vin: String?
    /// Voltage the adapter measures on the OBD port.
    public var voltage: Double?
}

/// What the search for extended (Mode 22) values found on this car.
public struct ExtendedDiscovery: Equatable, Sendable {
    /// Where Subaru ECUs report their ROM ID, five bytes (Subaru Diesel Crew).
    static let romIDIdentifier: UInt16 = 0xF182

    /// IDs of the known values the car answered.
    public var ids: Set<String> = []
    /// The version of the ECU's software as hex, e.g. "5A04784207": the same ID the SSM protocol reports.
    public var romID: String?
    /// Identifiers the car lists as supported that SubieScope has no definition for, by ECU address ("7A2").
    public var unnamed: [String: [UInt16]] = [:]

    public init() {}

    public var unnamedCount: Int { unnamed.values.reduce(0) { $0 + $1.count } }

    public static func hex(_ identifiers: [UInt16]) -> String {
        identifiers.map { String(format: "%04X", $0) }.joined(separator: " ")
    }
}

/// Owns the adapter. Like `SSMSession`, all I/O runs on one serial queue and the
/// polling loop re-enqueues itself, so one-off jobs (reading codes) run between two polls.
public final class OBDSession: @unchecked Sendable {
    public let client: any OBDClient
    /// Legacy adapter access. Native OpenPort sessions do not have an ELM instance.
    public var elm: ELM327? { client as? ELM327 }
    public private(set) var info: OBDInfo?

    private let queue = DispatchQueue(label: "subiescope.obd.io", qos: .userInitiated)
    private var plan: OBDPlan?
    private var pollGeneration = 0
    private var consecutiveErrors = 0
    private var timeoutStreak = 0
    private var cycle = 0
    private var nativeNextDue: [UInt8: TimeInterval] = [:]
    private var factoryNextDue: [String: TimeInterval] = [:]
    private var groupFactoryReads = false
    private var factoryGroupingDeclined = false
    private var factorySupply = SSM4SupplyMonitor()
    private var unsupportedPIDs = Set<UInt8>()
    private var unsupportedFactoryIDs = Set<String>()
    private var reportUnavailable: (@Sendable (Set<String>) -> Void)?
    private var pollingPausedForBacklog = false
    private var reportPollingError: (@Sendable (Error, Bool) -> Void)?

    private var lastMeasurementTimes: [String: Date] = [:]
    private var lastReplies: [UInt8: [UInt8]] = [:]
    private var lastExtended: [String: [UInt8]] = [:]
    private var extendedMisses: [String: Int] = [:]
    private var skippedExtended: Set<String> = []
    private var missCounts: [UInt8: Int] = [:]
    private var statsStart = Date()
    private var statsSamples = 0

    /// Values this car keeps not answering. They are left out so they do not slow the others down.
    public private(set) var skippedPIDs: Set<UInt8> = []
    /// Called (on the I/O queue) when the set of skipped values grows.
    public var onSkip: (@Sendable (Set<UInt8>) -> Void)?

    public init(channel: ELMChannel) {
        self.client = ELM327(channel: channel)
    }

    public init(client: any OBDClient) { self.client = client }

    deinit { client.close() }

    public func connect() async throws -> OBDInfo {
        try await run { client in
            self.unsupportedPIDs.removeAll()
            self.unsupportedFactoryIDs.removeAll()
            try client.start()
            let supported: Set<UInt8>
            do {
                supported = try client.supportedPIDs()
            } catch {
                guard client.allowsAutomaticProbing else { throw error }
                // Some cars will not list what they support. Ask for the common values one by one instead.
                DiagnosticLog.shared.warning("obd", "No list of supported values (\(error.localizedDescription)); probing the common ones")
                let found = client.probePIDs([0x04, 0x05, 0x06, 0x07, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11])
                guard !found.isEmpty else { throw error }
                let info = OBDInfo(adapter: client.version, protocolName: client.protocolName, supportedPIDs: found,
                                   vin: (try? client.readVIN()).flatMap { $0 }, voltage: client.adapterVoltage())
                self.info = info
                return info
            }
            // The native client distinguishes a documented unsupported VIN response from a failed
            // adapter. Do not hide a timeout/crash and then begin polling a broken session.
            let vin: String?
            if client.stopPollingOnFirstFault { vin = try client.readVIN() }
            else { vin = (try? client.readVIN()).flatMap { $0 } }
            let info = OBDInfo(adapter: client.version, protocolName: client.protocolName, supportedPIDs: supported,
                               vin: vin, voltage: client.adapterVoltage())
            self.info = info
            return info
        }
    }

    public func run<T>(_ work: @escaping (any OBDClient) throws -> T) async throws -> T {
        let cancellation = OBDOperationCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    continuation.resume(with: Result {
                        guard !cancellation.isCancelled else { throw CancellationError() }
                        do { return try work(client) }
                        catch DiagnosticTransportError.preSendBacklog {
                            pausePollingForBacklog()
                            throw DiagnosticTransportError.preSendBacklog
                        }
                    })
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    public func close() {
        (client as? DiagnosticOBDClient)?.cancelPendingRequests()
        queue.async { [self] in
            pollGeneration += 1
            plan = nil
            reportPollingError = nil
            client.close()
        }
    }

    // MARK: Polling

    public func startPolling(items: [PollItem], allParameters: [String: ParameterDefinition],
                             factoryReads: [SSM4FactoryRead] = [],
                             conversionFor: @escaping (ParameterDefinition) -> Conversion? = { $0.conversions.first },
                             groupFactoryReads: Bool = false,
                             tolerateUnsupportedSelection: Bool = false,
                             resumeAfterBacklog: Bool = false,
                             onUnavailable: @escaping @Sendable (Set<String>) -> Void = { _ in },
                             onSample: @escaping @Sendable (Sample) -> Void,
                             onError: @escaping @Sendable (Error, _ fatal: Bool) -> Void) {
        queue.async { [self] in
            pollGeneration += 1
            reportPollingError = nil
            if resumeAfterBacklog { pollingPausedForBacklog = false }
            consecutiveErrors = 0
            timeoutStreak = 0
            cycle = 0
            nativeNextDue = [:]
            factoryNextDue = [:]
            self.groupFactoryReads = groupFactoryReads
            factorySupply = SSM4SupplyMonitor()
            lastReplies = [:]
            lastMeasurementTimes = [:]
            lastExtended = [:]
            extendedMisses = [:]
            skippedExtended = []
            missCounts = [:]
            skippedPIDs = []
            statsStart = Date()
            statsSamples = 0
            reportUnavailable = tolerateUnsupportedSelection && client is DiagnosticOBDClient ? onUnavailable : nil
            var newPlan = OBDPlan(items: items, allParameters: allParameters, factoryReads: factoryReads,
                                  conversionFor: conversionFor)
            if let reportUnavailable {
                newPlan.pids.removeAll { unsupportedPIDs.contains($0) }
                newPlan.factoryReads.removeAll { unsupportedFactoryIDs.contains($0.id) }
                let selected = Set(items.map { $0.parameter.id })
                let unavailable = newPlan.parameterIDs(using: unsupportedPIDs).union(unsupportedFactoryIDs).intersection(selected)
                if !unavailable.isEmpty { reportUnavailable(unavailable) }
            }
            guard client.allowsAutomaticProbing || newPlan.extended.isEmpty else {
                plan = nil
                onError(DiagnosticTransportError.invalidRequest("This selection contains legacy extended definitions without ECU qualification. Use standard live values or an explicit request in ECU Tools."), false)
                return
            }
            guard newPlan.factoryReads.isEmpty || client is DiagnosticOBDClient else {
                plan = nil
                onError(DiagnosticTransportError.invalidRequest("SSM4 factory logging requires native diagnostics."), false)
                return
            }
            guard !newPlan.pids.isEmpty || !newPlan.extended.isEmpty || !newPlan.factoryReads.isEmpty else {
                plan = nil
                return
            }
            guard !pollingPausedForBacklog else {
                onError(DiagnosticTransportError.preSendBacklog, false)
                return
            }
            plan = newPlan
            reportPollingError = onError
            let generation = pollGeneration
            queue.async { self.poll(generation: generation, onSample: onSample, onError: onError) }
        }
    }

    public func stopPolling() {
        queue.async { [self] in
            pollGeneration += 1
            plan = nil
            reportPollingError = nil
        }
    }

    /// Keep the receive channel open. A selection refresh must never retry a blocked write.
    private func pausePollingForBacklog() {
        guard plan != nil else { return }
        pollGeneration += 1
        plan = nil
        pollingPausedForBacklog = true
        reportPollingError?(DiagnosticTransportError.preSendBacklog, false)
        reportPollingError = nil
    }

    private func poll(generation: Int, onSample: @escaping @Sendable (Sample) -> Void,
                      onError: @escaping @Sendable (Error, Bool) -> Void) {
        guard generation == pollGeneration, let plan else { return }
        let started = Date()
        cycle += 1
        let active = plan.pids.filter { !skippedPIDs.contains($0) }
        // Fast-moving values every round, slow ones (temperatures, voltage) every eighth round.
        let fast = active.filter { !OBDParameters.slowPIDs.contains($0) }
        var due = fast.isEmpty || cycle % 8 == 1 ? active : fast
        var factory: SSM4FactoryRead?
        var factoryGroup: [SSM4FactoryRead] = []
        if client.stopPollingOnFirstFault {
            let nextPID = active.min(by: {
                let lhs = nativeNextDue[$0, default: 0], rhs = nativeNextDue[$1, default: 0]
                return lhs == rhs ? $0 < $1 : lhs < rhs
            })
            let nextFactory = plan.factoryReads.min(by: {
                let lhs = factoryNextDue[$0.id, default: 0], rhs = factoryNextDue[$1.id, default: 0]
                return lhs == rhs ? $0.id < $1.id : lhs < rhs
            })
            let pidTime = nextPID.map { nativeNextDue[$0, default: 0] } ?? .infinity
            let factoryTime = nextFactory.map { factoryNextDue[$0.id, default: 0] } ?? .infinity
            let now = ProcessInfo.processInfo.systemUptime
            let wait = min(pidTime, factoryTime) - now
            if wait.isFinite, wait > 0 {
                queue.asyncAfter(deadline: .now() + min(wait, 0.25)) {
                    self.poll(generation: generation, onSample: onSample, onError: onError)
                }
                return
            }
            // Publish each completed measurement. A large selection does not block UI updates until
            // every PID has been read, and one-off operations run between individual requests.
            factory = factoryTime < pidTime ? nextFactory : nil
            due = factory == nil ? nextPID.map { [$0] } ?? [] : []
            if groupFactoryReads, !factoryGroupingDeclined, factory?.groupedDID != nil {
                factoryGroup = plan.factoryReads.filter {
                    $0.groupedDID != nil && (factoryNextDue[$0.id] ?? 0) <= now
                }.sorted { $0.id < $1.id }
            }
        }
        do {
            if let factory, let native = client as? DiagnosticOBDClient {
                try factorySupply.check(native.identificationVoltage())
                let readings: (values: [String: Double], time: Date)
                let completed: [SSM4FactoryRead]
                if factoryGroup.count > 1 {
                    guard let grouped = try SSM4FactoryRead.sampleGroup(factoryGroup, using: native) else {
                        factoryGroupingDeclined = true
                        DiagnosticLog.shared.info("obd", "The ECM declined grouped factory reads. Returning to single readings.")
                        queue.async { self.poll(generation: generation, onSample: onSample, onError: onError) }
                        return
                    }
                    readings = grouped
                    completed = factoryGroup
                } else {
                    let single = try factory.sample(using: native)
                    readings = (single.value.map { [factory.id: $0] } ?? [:], single.time)
                    completed = [factory]
                }
                let nextDue = ProcessInfo.processInfo.systemUptime + 2
                var measurementTimes: [String: Date] = [:]
                for read in completed {
                    factoryNextDue[read.id] = nextDue
                    measurementTimes[read.id] = readings.time
                }
                statsSamples += 1
                onSample(Sample(time: readings.time, values: readings.values, roundTrip: Date().timeIntervalSince(started),
                                measurementTimes: measurementTimes))
                logStatsIfDue()
                queue.async { self.poll(generation: generation, onSample: onSample, onError: onError) }
                return
            }
            var gotSomething = false
            var freshReplies: [UInt8: [UInt8]] = [:]
            var freshExtended: [String: [UInt8]] = [:]
            var measurementTimes: [String: Date] = [:]
            if !due.isEmpty {
                let replies = try client.readPIDs(due)
                timeoutStreak = 0
                freshReplies = replies
                if let native = client as? DiagnosticOBDClient {
                    for entry in plan.entries where replies[entry.pid.pid] != nil {
                        measurementTimes[entry.parameterID] = native.lastMeasurementTimes[entry.pid.pid]
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    for pid in due { nativeNextDue[pid] = now + (OBDParameters.slowPIDs.contains(pid) ? 2 : 0.2) }
                }
                if !replies.isEmpty {
                    gotSomething = true
                    lastReplies.merge(replies) { _, new in new }
                    noteMisses(due: due, replies: replies)
                }
            }
            // Extended (Mode 22) values need a header change per ECU, so they are read every third round.
            if !plan.extended.isEmpty && (due.isEmpty || cycle % 3 == 0) {
                freshExtended = try readExtended(plan)
                gotSomething = !freshExtended.isEmpty || gotSomething
                for id in freshExtended.keys { measurementTimes[id] = Date() }
            }
            guard gotSomething || (!client.stopPollingOnFirstFault && !lastExtended.isEmpty) else { throw OBDError.noData }
            consecutiveErrors = 0
            statsSamples += 1
            lastMeasurementTimes.merge(measurementTimes) { _, new in new }
            let evaluated = plan.evaluate(lastReplies, extended: lastExtended)
            let values: [String: Double]
            if client.stopPollingOnFirstFault {
                let freshIDs = Set(measurementTimes.keys)
                var outputIDs = Set(plan.entries.filter { $0.output && freshReplies[$0.pid.pid] != nil }.map(\.parameterID))
                outputIDs.formUnion(freshExtended.keys)
                // Derived values are recomputed only when an input changes. Inputs older than five
                // seconds are excluded, instead of turning a stale cached reading into new data.
                for calc in plan.calculated {
                    let dependencies = Set(calc.bindings.values.map(\.id))
                    if !dependencies.isDisjoint(with: freshIDs), dependencies.allSatisfy({ id in
                        lastMeasurementTimes[id].map { Date().timeIntervalSince($0) <= 5 } ?? false
                    }) {
                        outputIDs.insert(calc.item.parameter.id)
                        measurementTimes[calc.item.parameter.id] = Date()
                    }
                }
                values = evaluated.filter { outputIDs.contains($0.key) && $0.value.isFinite }
            } else { values = evaluated }
            onSample(Sample(time: Date(), values: values, roundTrip: Date().timeIntervalSince(started),
                            measurementTimes: measurementTimes))
            logStatsIfDue()
        } catch DiagnosticTransportError.preSendBacklog {
            pausePollingForBacklog()
            return
        } catch {
            // These negative replies establish that this particular read is unsupported.
            // Keep unrelated gauges running, but never swallow a timeout or a transport fault.
            if let reportUnavailable, case let DiagnosticTransportError.negativeResponse(service, code) = error,
               [0x11, 0x12, 0x31].contains(code) {
                if service == 0x22, let factory, factoryGroup.count < 2 {
                    unsupportedFactoryIDs.insert(factory.id)
                    self.plan?.factoryReads.removeAll { $0.id == factory.id }
                    reportUnavailable([factory.id])
                } else if service == 0x01, let pid = due.first, due.count == 1 {
                    unsupportedPIDs.insert(pid)
                    self.plan?.pids.removeAll { $0 == pid }
                    lastReplies[pid] = nil
                    let ids = plan.parameterIDs(using: [pid])
                    for id in ids { lastMeasurementTimes[id] = nil }
                    reportUnavailable(ids)
                } else {
                    self.plan = nil
                    onError(error, true)
                    return
                }
                if let remaining = self.plan, !remaining.pids.isEmpty || !remaining.factoryReads.isEmpty {
                    queue.async { self.poll(generation: generation, onSample: onSample, onError: onError) }
                }
                return
            }
            consecutiveErrors += 1
            if case OBDError.timeout = error {
                timeoutStreak += 1
                if timeoutStreak == 2 { client.relaxTiming() }
            }
            let fatal = client.stopPollingOnFirstFault || consecutiveErrors >= 5 || (error as? OBDError) == .disconnected
            DiagnosticLog.shared.warning("obd", "Poll error \(consecutiveErrors): \(error.localizedDescription)\(fatal ? " (giving up)" : "")")
            onError(error, fatal)
            if fatal {
                pollGeneration += 1
                self.plan = nil
                return
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
        queue.async { self.poll(generation: generation, onSample: onSample, onError: onError) }
    }

    /// Reads the extended values, one ECU at a time. A value that stays silent three times is dropped.
    private func readExtended(_ plan: OBDPlan) throws -> [String: [UInt8]] {
        guard client.supportsExtended else { return [:] }
        var fresh: [String: [UInt8]] = [:]
        let wanted = plan.extended.filter { !skippedExtended.contains($0.id) }
        for (key, group) in Dictionary(grouping: wanted, by: { $0.header + ">" + $0.response }) {
            let parts = key.split(separator: ">").map(String.init)
            let answers = try client.readDIDs(header: parts[0], response: parts[1], dids: group.map(\.didValue))
            for pid in group {
                if let data = answers[pid.didValue] {
                    lastExtended[pid.id] = data
                    extendedMisses[pid.id] = 0
                    fresh[pid.id] = data
                } else {
                    extendedMisses[pid.id, default: 0] += 1
                    if extendedMisses[pid.id]! >= 3 {
                        skippedExtended.insert(pid.id)
                        lastExtended[pid.id] = nil
                        DiagnosticLog.shared.warning("obd", "Extended value not answered, skipping: \(pid.name) (\(pid.header) 22\(pid.did))")
                    }
                }
            }
        }
        return fresh
    }

    /// Asks the car which extended (Mode 22) values it answers. Takes a few seconds on a car that answers,
    /// and only a moment on one that does not speak Mode 22 at all.
    public func discoverExtended(catalog: [ExtendedPID] = ExtendedParameters.catalog) async throws -> ExtendedDiscovery {
        try await run { client in
            var found = ExtendedDiscovery()
            guard client.supportsExtended else { return found }
            guard client.allowsAutomaticProbing else {
                throw DiagnosticTransportError.invalidRequest("Native OpenPort uses explicit, ECU-qualified diagnostic requests; automatic catalog scanning is disabled.")
            }
            let groups = Dictionary(grouping: catalog, by: { $0.header + ">" + $0.response })
            for key in groups.keys.sorted() {
                let group = groups[key] ?? []
                let parts = key.split(separator: ">").map(String.init)
                // Identification first: an ECU that answers even that speaks Mode 22. The rest is visited spread
                // over the whole list, so a car that only answers a few scattered values is still noticed
                // within the first requests before the search would give up on a silent ECU.
                let dids = [ExtendedDiscovery.romIDIdentifier, 0xF190, 0xF187, 0xF194] + Self.spread(group.sorted { $0.didValue < $1.didValue }).map(\.didValue)
                let survey = try client.probeDIDs(header: parts[0], response: parts[1], dids: dids, giveUpAfter: 40)
                for pid in group where survey.answered[pid.didValue] != nil { found.ids.insert(pid.id) }
                if found.romID == nil, let rom = survey.answered[ExtendedDiscovery.romIDIdentifier], !rom.isEmpty {
                    let id = rom.map { String(format: "%02X", $0) }.joined()
                    found.romID = id
                    DiagnosticLog.shared.info("obd", "ROM ID from \(parts[0]): \(id)")
                }
                DiagnosticLog.shared.info("obd", "Extended values on \(parts[0]): \(group.filter { survey.answered[$0.didValue] != nil }.count) of \(group.count) answered")
                if let listed = survey.listed {
                    // Values the car has and SubieScope cannot name yet: worth having in a diagnostic report.
                    let unnamed = listed.subtracting(group.map(\.didValue)).sorted()
                    if !unnamed.isEmpty { found.unnamed[parts[0]] = unnamed }
                    DiagnosticLog.shared.info("obd", "ECU \(parts[0]) lists \(listed.count) identifiers as supported, \(unnamed.count) without a definition\(unnamed.isEmpty ? "" : ": " + ExtendedDiscovery.hex(unnamed))")
                }
            }
            return found
        }
    }

    /// The same items in an order that jumps around (a stride that shares no factor with the count), so any
    /// early stretch of the list samples the whole range.
    static func spread<T>(_ items: [T]) -> [T] {
        let n = items.count
        guard n > 2 else { return items }
        func sharesAFactor(_ a: Int, _ b: Int) -> Bool {
            var (a, b) = (a, b)
            while b != 0 { (a, b) = (b, a % b) }
            return a != 1
        }
        var stride = 13
        // Not only "the count is a multiple of the stride": 39 items and a stride of 15 share the 3, and
        // the walk would come back to the start after 13 items without having seen the other 26.
        while sharesAFactor(n, stride) { stride += 2 }
        return (0..<n).map { items[($0 * stride) % n] }
    }

    /// A value that stays silent for three rounds in a row is dropped from the rounds.
    private func noteMisses(due: [UInt8], replies: [UInt8: [UInt8]]) {
        var newlySkipped: Set<UInt8> = []
        for pid in due {
            if replies[pid] != nil {
                missCounts[pid] = 0
            } else {
                missCounts[pid, default: 0] += 1
                if missCounts[pid]! >= 3 { newlySkipped.insert(pid) }
            }
        }
        guard !newlySkipped.isEmpty else { return }
        skippedPIDs.formUnion(newlySkipped)
        for pid in newlySkipped { lastReplies[pid] = nil }
        DiagnosticLog.shared.warning("obd", "Not answered, skipping: \(newlySkipped.sorted().map { String(format: "%02X", $0) }.joined(separator: " "))")
        onSkip?(skippedPIDs)
    }

    /// Every half minute: how fast this adapter and car really are. Useful when someone reports "it is slow".
    private func logStatsIfDue() {
        let elapsed = Date().timeIntervalSince(statsStart)
        guard elapsed >= 30 else { return }
        DiagnosticLog.shared.info("obd", String(format: "Polling: %.1f samples/s, %.0f ms per request, %d values, batching %@, %@ timing, %d skipped",
                                                Double(statsSamples) / elapsed, client.averageRequestMilliseconds, plan?.pids.count ?? 0,
                                                client.batchingWorks ? "on" : "off", client.aggressiveTiming ? "fast" : "normal", skippedPIDs.count))
        statsStart = Date()
        statsSamples = 0
    }
}

/// The OBD-II values to read for a set of parameters, and how to turn replies into numbers.
struct OBDPlan {
    struct Entry {
        var pid: OBDPID
        var parameterID: String
        var conversion: Conversion
        var expression: Expression?
        var output: Bool
    }

    var pids: [UInt8] = []
    var entries: [Entry] = []
    /// Extended (Mode 22) values in the selection, each with the units it is shown in.
    var extended: [ExtendedPID] = []
    var extendedConversions: [String: (conversion: Conversion, expression: Expression?)] = [:]
    var factoryReads: [SSM4FactoryRead]
    var calculated: [(item: PollItem, expression: Expression?, bindings: [String: (id: String, units: String?)])] = []

    init(items: [PollItem], allParameters: [String: ParameterDefinition],
         factoryReads: [SSM4FactoryRead] = [],
         conversionFor: (ParameterDefinition) -> Conversion? = { $0.conversions.first }) {
        let selected = Set(items.map { $0.parameter.id })
        var seen: Set<String> = []
        self.factoryReads = factoryReads.filter { selected.contains($0.id) && seen.insert($0.id).inserted }
        func add(_ parameter: ParameterDefinition, _ conversion: Conversion, output: Bool) {
            guard let pid = OBDParameters.catalog.first(where: { $0.id == parameter.id }) else { return }
            if !pids.contains(pid.pid) { pids.append(pid.pid) }
            entries.append(Entry(pid: pid, parameterID: parameter.id, conversion: conversion,
                                 expression: try? Expression(conversion.expression), output: output))
        }
        for item in items where item.parameter.kind != .calculated {
            if let pid = ExtendedParameters.byID[item.parameter.id] {
                if extendedConversions[pid.id] == nil { extended.append(pid) }
                extendedConversions[pid.id] = (item.conversion, try? Expression(item.conversion.expression))
                continue
            }
            add(item.parameter, item.conversion, output: true)
        }
        for item in items where item.parameter.kind == .calculated {
            let expression = try? Expression(item.conversion.expression)
            var bindings: [String: (id: String, units: String?)] = [:]
            for variable in expression?.variables ?? [] {
                let binding = PollPlan.parseReference(variable)
                bindings[variable] = binding
                guard let dependency = allParameters[binding.id], dependency.kind != .calculated else { continue }
                let conversion = binding.units.flatMap { units in dependency.conversions.first { $0.units == units } }
                    ?? conversionFor(dependency)
                if let conversion, !entries.contains(where: { $0.parameterID == dependency.id && $0.conversion.units == conversion.units }) {
                    add(dependency, conversion, output: false)
                }
            }
            calculated.append((item, expression, bindings))
        }
    }

    func parameterIDs(using pids: Set<UInt8>) -> Set<String> {
        let inputs = Set(entries.filter { pids.contains($0.pid.pid) }.map(\.parameterID))
        let derived = calculated.filter { calc in calc.bindings.values.contains { inputs.contains($0.id) } }
        return inputs.union(derived.map { $0.item.parameter.id })
    }

    func evaluate(_ replies: [UInt8: [UInt8]], extended extendedReplies: [String: [UInt8]] = [:]) -> [String: Double] {
        var values: [String: Double] = [:]
        var byUnits: [String: Double] = [:]
        for pid in extended {
            guard let data = extendedReplies[pid.id], let raw = pid.raw(from: data), let entry = extendedConversions[pid.id] else { continue }
            values[pid.id] = entry.expression?.evaluate(x: raw) ?? raw
        }
        for entry in entries {
            guard let data = replies[entry.pid.pid], let raw = entry.pid.raw(from: data) else { continue }
            let value = entry.expression?.evaluate(x: raw) ?? raw
            byUnits[entry.parameterID + "|" + entry.conversion.units] = value
            if entry.output || byUnits[entry.parameterID] == nil { byUnits[entry.parameterID] = value }
            if entry.output { values[entry.parameterID] = value }
        }
        for calc in calculated {
            var vars: [String: Double] = [:]
            for (variable, binding) in calc.bindings {
                if let units = binding.units, let v = byUnits[binding.id + "|" + units] {
                    vars[variable] = v
                } else {
                    vars[variable] = byUnits[binding.id] ?? .nan
                }
            }
            values[calc.item.parameter.id] = calc.expression?.evaluate(vars) ?? .nan
        }
        return values
    }
}

/// Cancellation can skip a queued operation without touching a driver from another thread.
private final class OBDOperationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
