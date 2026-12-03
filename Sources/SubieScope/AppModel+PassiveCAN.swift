import Foundation
import SSMKit

extension AppModel {
    func startForesterDashboard(profile selection: PassiveCANProfile, generation: UInt64) async throws {
        let profile = try selection.load()
        let transport = try J2534DiagnosticTransport.bundled(mixedCAN: true)
        let session = OBDSession(client: DiagnosticOBDClient(transport: transport, paceFromCompletion: true))
        log("Opening OpenPort 2.0 for \(selection.title) at 500 kbit/s")
        attachOBDSession(session, generation: generation)
        let volts = try await session.run { client in
            try client.start()
            return client.adapterVoltage()
        }
        guard generation == connectionGeneration, session === obdSession, !Task.isCancelled else {
            session.close()
            return
        }
        guard let volts else { throw DiagnosticTransportError.unavailable("OpenPort could not read adapter supply.") }
        var supply = SSM4SupplyMonitor(activity: "OpenPort")
        try supply.check(volts)
        activePassiveProfile = selection
        mixedCANTransport = transport
        applyOBDParameters()
        resetLive()
        section = .dashboard
        connection = .connected
        startWideband()
        startPolling()
        let initialSupply = supply
        passiveDashboardTask = Task.detached { [weak self] in
            do {
                var dashboard = try ForesterCANDashboard(profile: profile)
                var supply = initialSupply
                var nextSupplyCheck = ProcessInfo.processInfo.systemUptime + 5
                var nextUpdate: TimeInterval = 0
                let wallClockOrigin = Date().addingTimeInterval(-ProcessInfo.processInfo.systemUptime)
                while !Task.isCancelled {
                    let frames = try transport.readDashboardCAN()
                    let now = ProcessInfo.processInfo.systemUptime
                    let observations = frames.map { frame in
                        let time = frame.receivedUptime ?? now
                        return (time: time, readings: dashboard.ingest(frame, at: time))
                    }
                    let update = now >= nextUpdate
                    if update { nextUpdate = now + 0.05 }
                    if update || !observations.isEmpty {
                        let snapshot = update ? dashboard.snapshot(at: now) : nil
                        guard await self?.receivePassiveCAN(observations, frames: frames, snapshot: snapshot, profile: selection,
                                                            wallClockOrigin: wallClockOrigin, generation: generation) == true else { return }
                    }
                    if now >= nextSupplyCheck, let volts = try transport.dashboardSupplyVoltageIfIdle() {
                        try supply.check(volts)
                        nextSupplyCheck = now + 5
                    }
                    // Some drivers return immediately when the bus is quiet.
                    if frames.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.passiveDashboardFailed(error, generation: generation)
            }
        }
    }

    private func receivePassiveCAN(_ observations: [(time: TimeInterval, readings: ForesterThermalReadings)],
                                   frames: [CANFrame],
                                   snapshot: ForesterThermalReadings?, profile: PassiveCANProfile,
                                   wallClockOrigin: Date, generation: UInt64) -> Bool {
        guard generation == connectionGeneration, connection.isConnected else { return false }
        for frame in frames where OpenPortMixedCapture.comparisonIDs.contains(frame.messageID) {
            comparisonCANFrames[frame.messageID] = frame
        }
        recordPassiveObservations(observations, profile: profile, wallClockOrigin: wallClockOrigin)
        let channels = profile.channels
        let requested = Set(dashboardIDs).union(isRecording ? loggedIDs : [])
        let recipe = recipeRun.flatMap { $0.isRunning ? $0 : nil }
        let recipeItems = recipe?.binding.pollItems ?? []
        for observation in observations {
            let time = wallClockOrigin.addingTimeInterval(observation.time)
            var recipeValues: [String: Double] = [:]
            for channel in channels {
                let id = channel.id
                if let recipeItem = recipeItems.first(where: { $0.parameter.id == id }) {
                    recipeValues[id] = channel.value(in: observation.readings, units: recipeItem.conversion.units)
                }
                guard requested.contains(id), let parameter = parametersByID[id],
                      let value = channel.value(in: observation.readings, units: conversion(for: parameter)?.units),
                      latestMeasurementTimes[id].map({ $0 <= time }) ?? true else { continue }
                latestMeasurementTimes[id] = time
                appendLivePoint(id: id, value: value, at: time)
            }
            if let recipe, recipe.isRunning, !recipeValues.isEmpty,
               recipe.ingest(Sample(time: time, values: recipeValues, roundTrip: 0)) {
                recipeStepChanged(recipe)
            }
        }
        guard let snapshot else { return true }
        let now = Date()
        if requested.contains(AEMWideband.parameterID) || recipe?.binding.widebandConversion != nil {
            var sample = Sample(time: now, values: [:], roundTrip: 0)
            addWideband(to: &sample)
            if !sample.values.isEmpty { ingest(sample, diagnostic: false) }
        }
        for channel in channels {
            let id = channel.id
            let units = parametersByID[id].flatMap { conversion(for: $0)?.units }
            let value = requested.contains(id) ? channel.value(in: snapshot, units: units) : nil
            if latest[id] != value { latest[id] = value }
        }
        return true
    }

    private func passiveDashboardFailed(_ error: Error, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        pollFailed(error, fatal: true)
    }

    func comparisonCANFrame(_ id: UInt32) -> CANFrame? {
        guard let frame = comparisonCANFrames[id], let time = frame.receivedUptime,
              (0...ForesterCANDashboard.maximumAge).contains(ProcessInfo.processInfo.systemUptime - time) else { return nil }
        return frame
    }
}
