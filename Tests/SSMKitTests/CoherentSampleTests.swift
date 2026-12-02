import Foundation
import Testing
@testable import SSMKit

@Suite("Bounded context for sparse measurements")
struct CoherentSampleTests {
    private func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    private func sample(_ seconds: Double, _ values: [String: Double],
                        measuredAt: [String: Double] = [:]) -> Sample {
        Sample(time: date(seconds), values: values, roundTrip: 0,
               measurementTimes: measuredAt.mapValues(date))
    }

    @Test func retainsSourceTimesAndExpiresAtTheMeasurementAge() {
        var accumulator = CoherentSampleAccumulator(maximumAge: 5)
        _ = accumulator.ingest(sample(10, ["rpm": 800]))
        let next = accumulator.ingest(sample(10.2, ["battery": 14.2]))
        #expect(next.values == ["rpm": 800, "battery": 14.2])
        #expect(next.measurementTimes["rpm"] == date(10))
        #expect(next.updatedIDs == ["battery"])
        #expect(next.carriedIDs == ["rpm"])
        #expect(next.maximumAge == 5)
        #expect(accumulator.snapshot(at: date(15)).values["rpm"] == 800)
        let expired = accumulator.snapshot(at: date(15.01))
        #expect(expired.values["rpm"] == nil)
        #expect(expired.values["battery"] == 14.2)
        #expect(expired.updatedIDs.isEmpty)
    }

    @Test func lateAndRepeatedObservationsDoNotBecomeNewMeasurements() {
        var accumulator = CoherentSampleAccumulator()
        _ = accumulator.ingest(sample(10, ["rpm": 800]))
        let duplicate = accumulator.ingest(sample(10.1, ["rpm": 999], measuredAt: ["rpm": 10]))
        #expect(duplicate.values["rpm"] == 800)
        #expect(duplicate.updatedIDs.isEmpty)
        let older = accumulator.ingest(sample(10.2, ["rpm": 400], measuredAt: ["rpm": 9]))
        #expect(older.values["rpm"] == 800)
        #expect(older.measurementTimes["rpm"] == date(10))
        let lateNew = accumulator.ingest(sample(11, ["rpm": 850], measuredAt: ["rpm": 10.5]))
        #expect(lateNew.values["rpm"] == 850)
        #expect(lateNew.measurementTimes["rpm"] == date(10.5))
        #expect(lateNew.updatedIDs == ["rpm"])
        #expect(accumulator.snapshot(at: date(15.6)).values.isEmpty)
    }

    @Test func rejectsFutureAndExpiredObservationsAndInvalidatesNonfiniteValues() {
        var accumulator = CoherentSampleAccumulator()
        let invalidTimes = accumulator.ingest(sample(10, ["future": 1, "old": 2],
                                                    measuredAt: ["future": 11, "old": 4]))
        #expect(invalidTimes.values.isEmpty)
        _ = accumulator.ingest(sample(11, ["rpm": 800]))
        let invalid = accumulator.ingest(sample(11.1, ["rpm": .nan]))
        #expect(invalid.values["rpm"] == nil)
        #expect(invalid.measurementTimes["rpm"] == nil)
        let replay = accumulator.ingest(sample(11.2, ["rpm": 800], measuredAt: ["rpm": 11]))
        #expect(replay.values["rpm"] == nil)
        let recovered = accumulator.ingest(sample(11.3, ["rpm": 850]))
        #expect(recovered.values["rpm"] == 850)
    }

    @Test func rewindingTimeStartsANewContext() {
        var accumulator = CoherentSampleAccumulator()
        _ = accumulator.ingest(sample(10, ["rpm": 800]))
        let rewound = accumulator.ingest(sample(9, ["battery": 14]))
        #expect(rewound.values == ["battery": 14])
        #expect(rewound.carriedIDs.isEmpty)
        accumulator.reset()
        #expect(accumulator.snapshot(at: date(9)).values.isEmpty)
    }

    @Test func zeroAgeOnlyKeepsMeasurementsAtTheCurrentTime() {
        var accumulator = CoherentSampleAccumulator(maximumAge: 0)
        _ = accumulator.ingest(sample(1, ["rpm": 800]))
        let next = accumulator.ingest(sample(1.1, ["battery": 14]))
        #expect(next.values == ["battery": 14])
    }

    @Test func statisticsCountEachObservationOnceWhileConditionsCanUseContext() {
        let rows = [
            DataSet.Row(t: 0, v: ["rpm": 800, "battery": 12],
                        measurementTimes: ["rpm": 0, "battery": 0], maximumMeasurementAge: 5),
            DataSet.Row(t: 1, v: ["rpm": 850, "battery": 12],
                        measurementTimes: ["rpm": 1, "battery": 0], carriedKeys: ["battery"], maximumMeasurementAge: 5),
            DataSet.Row(t: 2, v: ["rpm": 850, "battery": 14],
                        measurementTimes: ["rpm": 1, "battery": 2], carriedKeys: ["rpm"], maximumMeasurementAge: 5)
        ]
        let data = DataSet(rows: rows).filter { ($0["rpm"] ?? 0) > 500 }
        #expect(data.values("battery") == [12, 14])
        #expect(data.mean("battery") == 13)
        #expect(data.values("rpm") == [800, 850])
        #expect(data.rows[1]["battery"] == 12)
        #expect(data.rows[1].isCoherentSnapshot)
        #expect(!DataSet.Row(t: 0, v: ["rpm": 800]).isCoherentSnapshot)
    }
}

@Suite("Recipes with interleaved native PID samples")
struct SparseRecipeTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func fixture(_ id: String, supported: Set<UInt8>, goal: StepGoal? = nil,
                         keys: Set<String>? = nil) -> (Recipe, RecipeBinding) {
        var recipe = RecipeCatalog.recipe(id: id)!
        if let keys { recipe.probes = recipe.probes.filter { keys.contains($0.key) } }
        if let goal { recipe.steps = [RecipeStep("Test", "Synthetic measurements", goal: goal)] }
        return (recipe, RecipeBinding(recipe: recipe, parameters: OBDParameters.parameters(supported: supported)))
    }

    private func sample(_ t: Double, _ values: [String: Double], binding: RecipeBinding) -> Sample {
        var byID: [String: Double] = [:]
        for (key, value) in values { byID[binding.bound[key]!.parameter.id] = value }
        return Sample(time: start.addingTimeInterval(t), values: byID, roundTrip: 0)
    }

    @Test func chargingRPMHoldContinuesAcrossBatteryUpdatesWithoutFillingRawRows() {
        let (recipe, binding) = fixture("charging", supported: [0x0C, 0x42])
        let runner = RecipeRunner(recipe: recipe, binding: binding)
        runner.advance() // Actual charging recipe's ten-second idle hold.
        for i in 0...50 {
            let values: [String: Double] = i.isMultiple(of: 2) ? ["rpm": 800] : ["battery": 14.2]
            runner.ingest(sample(Double(i) / 5, values, binding: binding))
        }
        #expect(runner.stepIndex == 1)
        #expect(runner.progress > 0.9)
        #expect(runner.latest["rpm"] == 800)
        #expect(runner.latest["battery"] == 14.2)
        #expect(runner.allRows.allSatisfy { $0.v.count == 1 && $0.carriedKeys.isEmpty })
        #expect(runner.stepData[1].rows.last?.carriedKeys == ["battery"])
        #expect(runner.stepData[1].values("battery").count == 25)
        runner.ingest(sample(10.2, ["battery": 14.2], binding: binding))
        #expect(runner.stepIndex == 2)
    }

    @Test func throttleAndRPMConditionUsesBoundedContext() {
        let condition = Condition("RPM and throttle") { ($0["rpm"] ?? 0) >= 3_000 && ($0["throttle"] ?? 0) >= 85 }
        let (recipe, binding) = fixture("pull", supported: [0x0C, 0x11],
                                        goal: .until(condition, timeout: 5), keys: ["rpm", "throttle"])
        let runner = RecipeRunner(recipe: recipe, binding: binding)
        runner.ingest(sample(0, ["rpm": 3_500], binding: binding))
        #expect(!runner.isFinished)
        runner.ingest(sample(0.2, ["throttle": 90], binding: binding))
        #expect(runner.isFinished)
        #expect(runner.stepCompleted == [true])
        #expect(runner.stepData[0].rows.last?.measurementTimes["rpm"] == 0)
        #expect(runner.stepData[0].rows.last?.carriedKeys == ["rpm"])
    }

    @Test func staleRPMInterruptsTheHoldAndCannotBeRefreshedByBatterySamples() {
        let condition = Condition("Running") { ($0["rpm"] ?? 0) > 500 }
        let (recipe, binding) = fixture("charging", supported: [0x0C, 0x42], goal: .hold(seconds: 10, condition))
        let runner = RecipeRunner(recipe: recipe, binding: binding)
        runner.ingest(sample(0, ["rpm": 800, "battery": 14], binding: binding))
        for t in 1...6 { runner.ingest(sample(Double(t), ["battery": 14], binding: binding)) }
        #expect(runner.latest["rpm"] == nil)
        #expect(runner.progress == 0)
        runner.ingest(sample(6.2, ["rpm": 800], binding: binding))
        #expect(runner.progress == 0)
        #expect(!runner.isFinished)
        // A new valid measurement after an unobserved gap must not prove the hold through the gap.
        runner.ingest(sample(20, ["rpm": 800, "battery": 14], binding: binding))
        #expect(runner.progress == 0)
        #expect(!runner.isFinished)
    }

    @Test func missingRPMDoesNotCountAsAnEngineOffReading() {
        let (recipe, binding) = fixture("charging", supported: [0x0C, 0x42])
        let runner = RecipeRunner(recipe: recipe, binding: binding)
        for t in 0...10 { runner.ingest(sample(Double(t), ["battery": 12.5], binding: binding)) }
        #expect(runner.stepIndex == 0)
        #expect(runner.progress == 0)
    }

    @Test func recordedSparseLogUsesContextButPreservesRawHolesAndObservationCounts() {
        let log = RecordedLog.parse("""
        Time (msec),Engine Speed (rpm),Battery Voltage (V)
        0,800,
        200,,12
        400,850,
        600,900,
        800,,14
        6000,,13
        """)
        let recipe = RecipeCatalog.recipe(id: "charging")!
        let (data, available, _) = RecipeBinding.dataSet(for: recipe, log: log)
        #expect(available == ["rpm", "battery"])
        #expect(data.rows[1]["rpm"] == 800)
        #expect(data.rows[1].measurementTimes["rpm"] == 0)
        #expect(data.rows[1].carriedKeys == ["rpm"])
        #expect(data.rows[1].isCoherentSnapshot)
        #expect(data.rows[5]["rpm"] == nil)
        #expect(data.filter { ($0["rpm"] ?? 0) > 500 }.values("battery") == [12, 14])
        #expect(log.values[0][1].isNaN)
        #expect(log.values[1][0].isNaN)
    }
}
