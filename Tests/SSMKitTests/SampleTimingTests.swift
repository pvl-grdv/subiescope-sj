import Foundation
import Testing
@testable import SSMKit

struct SampleTimingTests {
    @Test func aLaterWidebandObservationDoesNotRelabelTheECUReading() {
        let ecuTime = Date(timeIntervalSince1970: 1_000)
        let gaugeTime = ecuTime.addingTimeInterval(0.2)
        var sample = Sample(time: ecuTime, values: ["rpm": 900], roundTrip: 0.1)
        sample.addMeasurement(id: "lambda", value: 1.01, measuredAt: gaugeTime)
        #expect(sample.time == gaugeTime)
        #expect(sample.measurementTimes == ["rpm": ecuTime, "lambda": gaugeTime])
        var accumulator = CoherentSampleAccumulator()
        let context = accumulator.ingest(sample)
        #expect(context.values == ["rpm": 900, "lambda": 1.01])
        #expect(context.updatedIDs == ["rpm", "lambda"])
    }

    @Test func explicitEarlierSourceTimesSurviveAugmentation() {
        let frame = Date(timeIntervalSince1970: 2_000)
        let earlier = frame.addingTimeInterval(-0.5)
        var sample = Sample(time: frame, values: ["rpm": 800, "coolant": 90], roundTrip: 0.2,
                            measurementTimes: ["coolant": earlier])
        sample.addMeasurement(id: "lambda", value: 1, measuredAt: frame.addingTimeInterval(0.1))
        #expect(sample.measurementTimes["rpm"] == frame)
        #expect(sample.measurementTimes["coolant"] == earlier)
        #expect(sample.roundTrip == 0.2)
    }
}
