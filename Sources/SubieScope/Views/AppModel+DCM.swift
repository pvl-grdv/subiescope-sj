import Foundation
import SSMKit

extension AppModel {
    @MainActor func readDCMFactoryMode(selection: SSM4ReferenceSource.Selection,
                                       onReport: @escaping @MainActor (DiagnosticSnapshot.Report) -> Void) async throws {
        let sourceID = selection.id
        guard sourceID == ssm4Source.selection?.id, var check = selection.catalog.dcmFactoryModeCheck,
              ssm4Source.matchesVIN(obdInfo?.vin),
              let session = obdSession, let client = session.client as? DiagnosticOBDClient,
              client.transport is J2534DiagnosticTransport else {
            throw DiagnosticTransportError.unavailable("Select the matching Forester profile and connect with OpenPort 2.0.")
        }
        let generation = connectionGeneration
        func validate() throws {
            try Task.checkCancellation()
            guard connection.isConnected, connectionGeneration == generation, session === obdSession,
                  sourceID == ssm4Source.selection?.id, !ssm4Source.isLoading, !isRecording,
                  !diagnosticWorkspace.isShowingSaved else { throw CancellationError() }
        }
        var supply = SSM4SupplyMonitor(activity: "DCM read")
        let endpoint = check.target.endpoint
        do {
            while let request = check.nextRequest {
                try validate()
                let voltage = try await session.run { _ in try client.identificationVoltage() }
                try validate()
                try supply.check(voltage)
                let reply = try await session.run { _ in
                    try client.request(request, endpoint: endpoint, timeout: client.requestTimeout)
                }
                try validate()
                onReport(check.receive(reply))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try validate()
            onReport(check.stopped(error.localizedDescription))
            handleNativeFault(error, session: session, generation: generation)
            throw error
        }
    }
}
