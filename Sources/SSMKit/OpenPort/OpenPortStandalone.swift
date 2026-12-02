import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Prepares files for the OpenPort's firmware logger while the adapter is offline.
public enum OpenPortStandalone {
    private enum PreparationError: LocalizedError {
        case directoryRequired, profileMissing, configurationExists

        var errorDescription: String? {
            switch self {
            case .directoryRequired: return "Choose an existing folder for logcfg.txt."
            case .profileMissing: return "The bundled ADC-only profile is missing."
            case .configurationExists: return "This folder already contains logcfg.txt. Choose another folder or move the existing configuration first."
            }
        }
    }

    /// Creates logcfg.txt in the explicitly selected directory. Existing configurations are preserved.
    public static func prepareADC(in directory: URL) throws -> URL {
        var isDirectory: ObjCBool = false
        guard directory.isFileURL, FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw PreparationError.directoryRequired }
        guard let profile = SSMResources.bundle?.url(forResource: "logcfg", withExtension: "txt",
                                                     subdirectory: "adc-only") else {
            throw PreparationError.profileMissing
        }
        let data = try Data(contentsOf: profile)
        let destination = directory.appendingPathComponent("logcfg.txt")
        #if canImport(Darwin)
        // Publish a complete configuration without replacing a file created by another process.
        let temporary = directory.appendingPathComponent(".subiescope-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            switch errno {
            case EEXIST: throw PreparationError.configurationExists
            case ENOTSUP, EINVAL, ENOSYS:
                // Some removable filesystems cannot perform an exclusive rename.
                try FileManager.default.removeItem(at: temporary)
                try createConfiguration(data, at: destination)
            case let code: throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
        }
        #else
        try createConfiguration(data, at: destination)
        #endif
        return destination
    }

    static func createConfiguration(_ data: Data, at destination: URL) throws {
        do {
            try data.write(to: destination, options: .withoutOverwriting)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw PreparationError.configurationExists
        }
    }
}
