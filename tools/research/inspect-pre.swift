// Offline check of the outer header written by SSM4 28.6.0 for ADA-033.
import Foundation

struct PREHeader: Encodable {
    let ssmid: String
    let payloadBytes: UInt32
    let fileBytes: UInt64
}

enum InspectionError: String, Error {
    case usage = "Usage: inspect-pre FILE"
    case shortHeader = "Incomplete 256-byte PRE header"
    case signature = "Unknown file signature"
    case headerWord = "Unsupported PRE header field at offset 6"
    case length = "Declared PRE payload length differs from file length"
}

func inspectPRE(at url: URL) throws -> PREHeader {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let size = try file.seekToEnd()
    try file.seek(toOffset: 0)
    let header = try file.read(upToCount: 256) ?? Data()
    guard header.count == 256, size >= 256 else { throw InspectionError.shortHeader }
    guard header.prefix(3).elementsEqual("PRE".utf8) else { throw InspectionError.signature }
    guard header[6] == 1, header[7] == 0 else { throw InspectionError.headerWord }
    let payloadSize = header[12..<16].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    guard UInt64(payloadSize) == size - 256 else { throw InspectionError.length }
    let ssmid = header[16..<19].map { String(format: "%02X", $0) }.joined()
    return PREHeader(ssmid: ssmid, payloadBytes: payloadSize, fileBytes: size)
}

do {
    guard CommandLine.arguments.count == 2 else { throw InspectionError.usage }
    let result = try inspectPRE(at: URL(fileURLWithPath: CommandLine.arguments[1]))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(result), as: UTF8.self))
} catch {
    let message = (error as? InspectionError)?.rawValue ?? error.localizedDescription
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
