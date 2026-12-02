import Foundation
import Testing
@testable import SSMKit

@Suite("Causal response timing with bounded context")
struct CoherentResponseTimingTests {
    private func sample(_ t: Double, _ values: [String: Double], measured: [String: Double] = [:]) -> Sample {
        Sample(time: Date(timeIntervalSinceReferenceDate: t), values: values, roundTrip: 0,
               measurementTimes: measured.mapValues { Date(timeIntervalSinceReferenceDate: $0) })
    }

    private func data(_ samples: [Sample]) -> DataSet {
        var accumulator = CoherentSampleAccumulator()
        return DataSet(rows: samples.map { sample in
            let snapshot = accumulator.ingest(sample)
            return DataSet.Row(t: sample.time.timeIntervalSinceReferenceDate, v: snapshot.values,
                               measurementTimes: snapshot.measurementTimes.mapValues(\.timeIntervalSinceReferenceDate),
                               carriedKeys: snapshot.carriedIDs, maximumMeasurementAge: snapshot.maximumAge)
        })
    }

    @Test func aLeanValueBeforeTheThrottleClosesIsNotAQuickResponse() {
        let readings = data([sample(0, ["lambda": 1.3]), sample(0.2, ["throttle": 30]), sample(0.4, ["throttle": 0])])
        let findings = Checks.frontSensorResponse(readings)
        #expect(!findings.contains { $0.title == "Sensor responds quickly" || $0.title == "Sensor responds slowly" })
    }

    @Test func responseUsesTheNewLambdaSourceTimeEvenWhenNoThrottleArrivesWithIt() throws {
        let readings = data([sample(0, ["lambda": 1.3]), sample(0.2, ["throttle": 30]), sample(0.4, ["throttle": 0]),
                             sample(1, ["lambda": 1.4], measured: ["lambda": 0.9])])
        let response = try #require(Checks.frontSensorResponse(readings).first { $0.title == "Sensor responds quickly" })
        #expect(response.measured == "0.50 s")
    }

    @Test func aLatePreEdgeObservationAndACarriedClosingEdgeDoNotProveAResponse() {
        let late = data([sample(0, ["lambda": 1.0]), sample(0.2, ["throttle": 30]), sample(0.4, ["throttle": 0]),
                         sample(0.8, ["lambda": 1.3], measured: ["lambda": 0.3])])
        #expect(!Checks.frontSensorResponse(late).contains { $0.title.hasPrefix("Sensor responds") })

        // Filtering can remove the actual close observation while retaining
        // later rows that carry its value. Those later rows are not new edges.
        let filtered = data([sample(0, ["lambda": 1.0]), sample(0.2, ["throttle": 30]), sample(0.4, ["throttle": 0]),
                             sample(0.6, ["lambda": 1.3])]).filter { $0.t != 0.4 }
        #expect(!Checks.frontSensorResponse(filtered).contains { $0.title.hasPrefix("Sensor responds") })
    }

    @Test func pedalResponseRequiresFreshPostPressThrottleAndMixture() throws {
        let readings = data([
            sample(0, ["rpm": 2_000, "coolant": 90, "pedal": 0, "throttle": 0, "lambda": 1.3]),
            sample(0.2, ["pedal": 40]),
            sample(0.3, ["throttle": 40], measured: ["throttle": 0.25]),
            sample(0.4, ["lambda": 1.4], measured: ["lambda": 0.1]),
            sample(0.6, ["throttle": 42])
        ])
        let recipe = try #require(RecipeCatalog.recipe(id: "throttle-response"))
        let findings = recipe.analyze(Analysis(log: readings, available: ["rpm", "coolant", "pedal", "throttle", "lambda"], context: RecipeContext()))
        let response = try #require(findings.first { $0.title == "Throttle follows the pedal quickly" })
        #expect(response.measured?.contains("0.25 s") == true)
        #expect(!findings.contains { $0.title == "Mixture dips lean when pressing the pedal" || $0.title == "No lean dip on tip-in" })
    }
}
