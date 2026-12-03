import Foundation
import SSMKit

/// Spoken equivalents for readings that are also drawn as custom gauges and plots.
enum ReadingAccessibility {
    static func value(_ value: Double?, parameter: ParameterDefinition, conversion: Conversion?) -> String {
        guard let value, value.isFinite else { return "No reading" }
        if parameter.kind == .switchBit { return value == 0 ? "Off" : "On" }
        if parameter.hasForesterDiscreteReadout { return parameter.foresterDiscreteReadout(value) ?? "No reading" }
        return number(value, conversion: conversion)
    }

    static func range(_ extremes: ClosedRange<Double>?, conversion: Conversion?) -> String {
        guard let extremes else { return "No minimum or maximum recorded" }
        return "Minimum \(number(extremes.lowerBound, conversion: conversion)), maximum \(number(extremes.upperBound, conversion: conversion))"
    }

    private static func number(_ value: Double, conversion: Conversion?) -> String {
        let formatted = conversion?.formatted(value) ?? value.formatted()
        let units = conversion?.displayUnits ?? ""
        return units.isEmpty ? formatted : "\(formatted) \(units)"
    }
}
