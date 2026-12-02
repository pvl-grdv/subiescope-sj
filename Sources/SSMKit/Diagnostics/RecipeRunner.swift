import Foundation

/// Drives a guided recipe: feeds samples into the current step, decides when the
/// step is done, and runs the analysis at the end. Not thread safe; the app uses
/// it from the main actor.
public final class RecipeRunner {
    public enum State: Sendable {
        case running
        case finished([Finding])
        case aborted
    }

    public let recipe: Recipe
    public let binding: RecipeBinding
    public let context: RecipeContext
    public private(set) var state: State = .running
    public private(set) var stepIndex = 0
    /// 0...1 progress of the current step's goal.
    public private(set) var progress: Double = 0
    /// Seconds since the current step started.
    public private(set) var stepElapsed: Double = 0
    public private(set) var latest: [String: Double] = [:]
    public private(set) var latestRow: DataSet.Row?
    public private(set) var stepData: [DataSet]
    public private(set) var stepCompleted: [Bool]
    /// Original sparse acquisitions in probe units, without carried values.
    public private(set) var allRows: [DataSet.Row] = []
    public var onStepChange: ((Int) -> Void)?

    private var stepStart: Double?
    private var collected: Double = 0
    private var holdStart: Double?
    private var lastT: Double?
    private var start: Date?
    private var coherent: CoherentSampleAccumulator
    private var lastContextExpiry: Date?
    private var lastGoalConditionPassed = false

    public init(recipe: Recipe, binding: RecipeBinding, context: RecipeContext = RecipeContext(),
                maximumMeasurementAge: TimeInterval = 5) {
        self.recipe = recipe
        self.binding = binding
        self.context = context
        coherent = CoherentSampleAccumulator(maximumAge: maximumMeasurementAge)
        stepData = Array(repeating: DataSet(), count: recipe.steps.count)
        stepCompleted = Array(repeating: false, count: recipe.steps.count)
    }

    public var currentStep: RecipeStep? {
        guard case .running = state, stepIndex < recipe.steps.count else { return nil }
        return recipe.steps[stepIndex]
    }

    public var isFinished: Bool {
        if case .running = state { return false }
        return true
    }

    /// Feeds one poll result (values keyed by parameter ID).
    public func ingest(time: Date, values: [String: Double]) {
        ingest(Sample(time: time, values: values, roundTrip: 0))
    }

    /// Raw acquisitions stay sparse; goals and analysis use only recent context.
    /// Per-value timestamps prevent an interleaved update from refreshing old RPM.
    public func ingest(_ sample: Sample) {
        guard case .running = state, stepIndex < recipe.steps.count else { return }
        let time = sample.time
        guard time.timeIntervalSinceReferenceDate.isFinite else { return }
        if start == nil { start = time }
        let t = time.timeIntervalSince(start!)
        if let lastT, t < lastT {
            // A clock rewind cannot prove uninterrupted observation of a goal.
            stepStart = nil
            holdStart = nil
            collected = 0
            self.lastT = nil
            lastContextExpiry = nil
            lastGoalConditionPassed = false
        }
        let snapshot = coherent.ingest(sample)
        let row = binding.row(t: t, values: snapshot.values,
                              measurementTimes: snapshot.measurementTimes.mapValues { $0.timeIntervalSince(start!) },
                              carriedIDs: snapshot.carriedIDs, maximumMeasurementAge: snapshot.maximumAge)
        latest = row.v
        latestRow = row
        let rawTimes = sample.values.mapValues { _ in time.timeIntervalSince(start!) }
            .merging(sample.measurementTimes.mapValues { $0.timeIntervalSince(start!) }) { _, measured in measured }
        allRows.append(binding.row(t: t, values: sample.values, measurementTimes: rawTimes))
        stepData[stepIndex].rows.append(row)
        if stepStart == nil { stepStart = t }
        stepElapsed = t - stepStart!
        let dt = lastT.map { Swift.max(0, Swift.min(1, t - $0)) } ?? 0
        let canBridge = lastT != nil && lastContextExpiry.map { time <= $0 } == true
        lastT = t
        // Conditions have arbitrary closures, so all required probes must be
        // present. In particular, missing RPM must not mean an engine-off value.
        let ready = binding.missingRequired.isEmpty && !row.v.isEmpty && binding.bound.allSatisfy { key, b in
            !b.probe.required || row[key] != nil
        }
        lastContextExpiry = row.measurementTimes.values.min().map {
            start!.addingTimeInterval($0 + coherent.maximumAge)
        }

        switch recipe.steps[stepIndex].goal {
        case .manual:
            progress = 0
        case .collect(let seconds, let whenever):
            let passed = ready && (whenever?.test(row) ?? true)
            if passed && lastGoalConditionPassed && canBridge { collected += dt }
            lastGoalConditionPassed = passed
            progress = Swift.min(1, collected / seconds)
            if collected >= seconds { finishStep(completed: true) }
        case .hold(let seconds, let condition):
            if ready && condition.test(row) {
                if !canBridge { holdStart = nil }
                if holdStart == nil { holdStart = t }
                progress = Swift.min(1, (t - holdStart!) / seconds)
                if t - holdStart! >= seconds { finishStep(completed: true) }
            } else {
                holdStart = nil
                progress = 0
            }
        case .until(let condition, let timeout):
            progress = Swift.min(1, stepElapsed / timeout)
            if ready && condition.test(row) {
                finishStep(completed: true)
            } else if stepElapsed >= timeout {
                finishStep(completed: false)
            }
        }
    }

    /// The user pressed Continue (manual steps) or Skip.
    public func advance(completed: Bool = true) {
        guard case .running = state else { return }
        finishStep(completed: completed)
    }

    public func abort() {
        state = .aborted
    }

    /// Analysis over the data gathered so far (for "finish early").
    public func analyzeNow() -> [Finding] {
        var analysis = Analysis(steps: stepData, stepCompleted: stepCompleted, available: binding.available, context: context)
        analysis.mixtureFromWideband = binding.mixtureFromWideband
        return recipe.findings(for: analysis)
    }

    private func finishStep(completed: Bool) {
        stepCompleted[stepIndex] = completed
        stepIndex += 1
        stepStart = nil
        collected = 0
        holdStart = nil
        lastT = nil
        lastContextExpiry = nil
        lastGoalConditionPassed = false
        progress = 0
        stepElapsed = 0
        if stepIndex >= recipe.steps.count {
            state = .finished(analyzeNow())
        }
        onStepChange?(stepIndex)
    }
}
