import Foundation
import SSMKit

enum ReadSetsCommand {
    private static let help = """
    usage: subiescope-cli read-sets list --source PATH [--family FAMILY] [--json]
           subiescope-cli read-sets capture --source PATH (--family FAMILY | --all)
               --output BASE --confirm-parked

    --source accepts a decoded regional SSM4 folder or its VehicleSystem.xml.
    Capture uses the North American MY2017 Forester SJ profile on one OpenPort.
    Confirm the vehicle is parked before running. The capture writes BASE.can.log
    and BASE.events.jsonl. Ctrl-C stops the capture and saves the recorded prefix.
    """

    private struct InputError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private enum Action: String { case list, capture }

    private struct Options {
        let action: Action
        let source: URL
        let family: String?
        let output: URL?
        let json: Bool

        init(_ arguments: [String]) throws {
            var remaining = arguments[...]
            guard let command = remaining.popFirst(), let action = Action(rawValue: command) else {
                throw InputError(help)
            }
            let allowed = action == .list ? ["--source", "--family", "--json"]
                : ["--source", "--family", "--output", "--all", "--confirm-parked"]
            var flags: [String: String] = [:]
            while let flag = remaining.popFirst() {
                guard allowed.contains(flag) else { throw InputError("unknown \(command) option: \(flag)") }
                guard flags[flag] == nil else { throw InputError("duplicate option: \(flag)") }
                switch flag {
                case "--source", "--family", "--output":
                    guard let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                        throw InputError("\(flag) needs a value")
                    }
                    flags[flag] = value
                default:
                    flags[flag] = ""
                }
            }
            guard let path = flags["--source"] else { throw InputError("read-sets needs --source PATH") }
            if action == .capture {
                guard flags["--confirm-parked"] != nil else { throw InputError("capture needs --confirm-parked") }
                guard (flags["--family"] != nil) != (flags["--all"] != nil) else {
                    throw InputError("capture needs exactly one of --family FAMILY or --all")
                }
                guard flags["--output"] != nil else { throw InputError("capture needs --output BASE") }
            }
            self.action = action
            source = URL(fileURLWithPath: path)
            family = flags["--family"]
            output = flags["--output"].map { URL(fileURLWithPath: $0).standardizedFileURL }
            json = flags["--json"] != nil
        }
    }

    private struct ListedSet: Encodable {
        let family: String
        let title: String
        let endpoint: DiagnosticEndpoint
        let reads: [DiagnosticCommandDefinition]

        init(_ set: ForesterSJReadSet) {
            family = set.family
            title = set.title
            endpoint = set.target.endpoint
            reads = set.reads.map(\.definition)
        }

        var text: String {
            let route = String(format: "%03X → %03X", endpoint.requestID, endpoint.responseID)
            let fields = reads.map { read in
                let request = read.request.map { String(format: "%02X", $0) }.joined(separator: " ")
                return "  \(request) \(read.name)"
            }
            return (["\(family) · \(title) · \(route)"] + fields).joined(separator: "\n")
        }
    }

    static func run(_ arguments: [String]) throws -> Int32 {
        if arguments.isEmpty || arguments == ["help"] || arguments.last == "--help" {
            print(help)
            return 0
        }
        let options = try Options(arguments)
        let installation = try SSM4Installation(sourceURL: options.source)
        guard let profile = installation.preferredProfile else {
            throw InputError("no selectable profile in the SSM4 installation")
        }
        let catalog = try installation.catalog(for: profile.id)
        guard catalog.profile == "NA-Forester-17MY" else {
            throw InputError("read-sets requires the North American MY2017 Forester SJ XML profile")
        }
        let sets = catalog.foresterSJReadSets.filter { options.family == nil || $0.family == options.family }
        guard !sets.isEmpty else {
            throw InputError(options.family.map { "no qualified set for family \($0) in the selected XML" }
                ?? "no qualified read sets in the selected XML")
        }
        switch options.action {
        case .list:
            let rows = sets.map(ListedSet.init)
            if options.json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(rows), as: UTF8.self))
            } else {
                for row in rows { print(row.text) }
            }
            return 0
        case .capture:
            guard let base = options.output else { throw InputError("capture needs --output BASE") }
            guard options.family != nil || sets.count == 15 else {
                throw InputError("--all requires all 15 qualified sets; use --family for an available set")
            }
            return try capture(sets, at: base) { vin in
                installation.profiles(matchingVIN: vin).contains { $0.id == profile.id }
            }
        }
    }

    private static func capture(_ sets: [ForesterSJReadSet], at base: URL,
                                matchesVIN: (String) -> Bool) throws -> Int32 {
        #if os(macOS)
        for suffix in ["can.log", "events.jsonl"] {
            let path = base.appendingPathExtension(suffix).path
            if FileManager.default.fileExists(atPath: path) { throw InputError("recording already exists at \(path)") }
        }
        let transport = try J2534DiagnosticTransport.bundled(mixedCAN: true)
        let client = DiagnosticOBDClient(transport: transport, paceFromCompletion: true)

        let cancellation = ForesterSJReadCapture.Cancellation()
        let previous = signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler {
            cancellation.cancel()
            client.cancelPendingRequests()
        }
        interrupt.activate()
        defer {
            client.close()
            interrupt.cancel()
            _ = signal(SIGINT, previous)
        }

        do {
            try client.start()
        } catch is CancellationError {
            return 130
        }
        let recording = try transport.startMixedCapture(at: base)
        print("CAN: \(recording.framesURL.path)")
        print("Events: \(recording.eventsURL.path)")
        var skipped = 0
        var unsupported = 0
        do {
            try ForesterSJReadCapture.run(sets: sets, client: client, capture: recording, matchesVIN: matchesVIN,
                                          cancellation: cancellation) { result in
                if result.status == "skipped" { skipped += 1 }
                if result.status == "unsupported" { unsupported += 1 }
                let did = result.did.map { String(format: " %04X", $0) } ?? ""
                print("\(result.family)\(did) · \(result.status) · \(result.text)")
            }
        } catch is CancellationError {
            try transport.stopMixedCapture()
            print("Capture stopped. Saved the recorded prefix.")
            return 130
        } catch {
            try? transport.stopMixedCapture(fault: error.localizedDescription)
            throw error
        }
        try transport.stopMixedCapture()
        print("Capture saved. \(sets.count - skipped)/\(sets.count) modules identified; \(unsupported) unsupported readings.")
        return skipped == 0 ? 0 : 2
        #else
        throw InputError("read-sets capture requires the native macOS OpenPort backend")
        #endif
    }
}
