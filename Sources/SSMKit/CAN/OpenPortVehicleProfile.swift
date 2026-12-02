import Foundation

package enum OpenPortVehicleProfile: String, CaseIterable, Sendable {
    case standardOBD, foresterSJ

    private static let legacyThermal = "forester2017Thermal"
    package static let preferenceKey = "openPortVehicleProfile"
    // A fresh layout namespace keeps both former layouts available during migration.
    package static let foresterLayoutSuffix = ".foresterSJ.unified"

    package init?(selection: String) {
        if selection.caseInsensitiveCompare(Self.legacyThermal) == .orderedSame {
            self = .foresterSJ
        } else if let profile = Self.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(selection) == .orderedSame }) {
            self = profile
        } else {
            return nil
        }
    }

    package var title: String { self == .foresterSJ ? "Forester SJ" : "General OBD-II" }

    package func load() throws -> CANProfile {
        switch self {
        case .standardOBD: throw CANImportError.invalidProfile("Select a vehicle profile to decode CAN broadcasts.")
        case .foresterSJ: return try .foresterSJ()
        }
    }

    /// Restore the chosen profile and copy its complete layout before canonicalizing its name.
    package static func restore(from defaults: UserDefaults, legacyPassiveAdapter: Bool) -> Self {
        let modern = defaults.string(forKey: preferenceKey)
        let legacy = defaults.string(forKey: "passiveCANProfile")
        let savedNames = (legacyPassiveAdapter ? [legacy, modern] : [modern, legacy]).compactMap { $0 }
        let saved = savedNames.first { Self(selection: $0) != nil }
        let selected = saved.flatMap(Self.init(selection:)) ?? (legacyPassiveAdapter ? .foresterSJ : .standardOBD)

        let keys = ["dashboardIDs", "loggedIDs", "unitChoice", "tileConfigs"]
        let target = ".obd" + foresterLayoutSuffix
        // Select one complete layout. Mixing keys from two formerly independent layouts
        // can pair a gauge with another layout's units or style.
        if !keys.contains(where: { defaults.object(forKey: $0 + target) != nil }) {
            let preferThermal = savedNames.first { Self(selection: $0) == .foresterSJ }?
                .caseInsensitiveCompare(legacyThermal) == .orderedSame
            let candidates = preferThermal ? [legacyThermal, foresterSJ.rawValue] : [foresterSJ.rawValue, legacyThermal]
            let suffixes = candidates.map { ".obd." + $0 }
            if let source = suffixes.first(where: { suffix in keys.contains { defaults.object(forKey: $0 + suffix) != nil } }) {
                for key in keys {
                    if let value = defaults.object(forKey: key + source) { defaults.set(value, forKey: key + target) }
                }
            }
        }
        defaults.set(selected.rawValue, forKey: preferenceKey)
        return selected
    }
}
