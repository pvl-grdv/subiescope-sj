import Foundation

/// How SubieScope talks to the car. Both plug into the same OBD port under the dashboard.
enum ConnectionMode: String, CaseIterable, Identifiable {
    /// Legacy Subaru SSM over a compatible cable and ECU definition.
    case ssm
    /// Standard engine OBD-II over native OpenPort CAN or an ELM-compatible adapter.
    case obd

    var id: String { rawValue }

    /// Stored under this key when a person picks a mode, so first launch can ask.
    static var hasChosen: Bool { UserDefaults.standard.string(forKey: "connectionMode") != nil }

    static var saved: ConnectionMode {
        ConnectionMode(rawValue: UserDefaults.standard.string(forKey: "connectionMode") ?? "") ?? .ssm
    }

    /// Gauges and logged parameters are remembered separately for each mode.
    var keySuffix: String { self == .obd ? ".obd" : "" }

    var title: String {
        switch self {
        case .ssm: return "Subaru SSM"
        case .obd: return "OBD-II"
        }
    }

    var hardware: String {
        switch self {
        case .ssm: return "USB cable (VAG KKL, FTDI chip)"
        case .obd: return "OpenPort 2.0 or an ELM327 adapter"
        }
    }

    var symbol: String {
        switch self {
        case .ssm: return "cable.connector"
        case .obd: return "wave.3.right"
        }
    }

    var deviceNoun: String { self == .ssm ? "cable" : "adapter" }
}

/// The plain-language explanation shown when choosing a mode.
enum ModeGuide {
    struct Row: Identifiable {
        var id: String { model }
        var model: String
        var years: String
        var note: String
    }

    static let ssmBestFor = "Older Subarus with a supported legacy SSM ECU and matching parameter definitions."
    static let obdBestFor = "Standard engine diagnostics on compatible cars, including newer Subarus. OpenPort uses the initial 500 kbit/s, 11-bit CAN engine profile."

    static let ssmGets = [
        "Subaru values supported by the ECU and its definitions, which may include knock correction, IAM, boost target, AVCS and A/F sensor readings",
        "Troubleshooting tests and virtual dyno when the required readings are available",
        "Polling speed depends on the ECU, cable and selected readings",
        "Subaru trouble codes with explanations, and clearing the ECU memory",
    ]
    static let ssmNeeds = "A VAG KKL 409.1 USB cable with an FTDI chip (about €10 to 15). No driver needed."

    static let obdGets = [
        "Standard engine readings reported by the connected ECU, such as rpm, speed, coolant temperature, throttle and fuel trims",
        "Trouble codes (confirmed and pending) with explanations, clearing them, and the VIN",
        "Logging to CSV, and the tests that only need standard values",
        "Native OpenPort CAN on macOS, or ELM327 over supported Bluetooth, USB and Wi-Fi connections",
    ]
    static let obdMissing = [
        "The native engine profile does not provide complete SSM4 coverage, ABS, SRS or body-module diagnostics",
        "Subaru-specific readings require verified definitions for the exact ECU; the native profile does not scan for undocumented identifiers",
        "Available readings and polling rate depend on the ECU and adapter; a faster adapter does not add ECU support",
    ]
    static let obdNeeds = "On macOS, a Tactrix OpenPort 2.0 with the bundled native driver and a compatible CAN engine ECU. Connect exactly one OpenPort at a time. ELM327 adapters remain available over Bluetooth LE, USB or Wi-Fi; USB and Wi-Fi support is experimental. Bluetooth Classic is not supported on macOS."

    static let ssmModels: [Row] = [
        Row(model: "Impreza, WRX, WRX STI (GC/GF, GD/GG, GE/GH/GR/GV)", years: "1999 to 2014", note: "Best choice"),
        Row(model: "Legacy, Liberty, Outback (BE/BH, BL/BP)", years: "1999 to 2009", note: "Best choice"),
        Row(model: "Legacy, Liberty, Outback (BM/BR)", years: "2010 to 2014", note: "Most models"),
        Row(model: "Forester (SF, SG, SH), Baja, Tribeca", years: "1999 to 2014", note: "Best choice"),
    ]
    static let obdModels: [Row] = [
        Row(model: "WRX / WRX STI (VA)", years: "2014 and newer", note: "OBD-II only: these cars have no SSM on the K-line"),
        Row(model: "Levorg, XV / Crosstrek, Forester (SJ and newer), Impreza (GJ/GK, GT)", years: "2012 and newer", note: "OBD-II only"),
        Row(model: "Outback, Legacy (BN/BS and newer), Ascent", years: "2015 and newer", note: "OBD-II only"),
        Row(model: "BRZ, GR86 (Toyota-built ECU)", years: "All years", note: "OBD-II only"),
        Row(model: "Older Subarus and other brands", years: "2008 and newer", note: "Works, but Subarus up to 2014 do more with SSM"),
    ]

    /// Where the connection type can be changed later: the Mac has a menu bar, Windows has not.
    private static var switchPlace: String {
        #if os(Windows)
        return "Settings"
        #else
        return "the Car menu"
        #endif
    }

    static let notSure = "Not sure? Cars up to about 2014 (older shape of the WRX and STI): pick Subaru SSM. Anything newer: pick OBD-II. Both connect to the same port under the dashboard, so you can switch any time in \(switchPlace)."
}
