import Foundation

/// Standard data operations used by the existing UI. Implementations use ELM or native packets.
/// This is an OBD service client, not the underlying adapter's capability boundary.
public protocol OBDClient: AnyObject, OBDRequester {
    var traffic: ((ELMTrafficDirection, String) -> Void)? { get set }
    var version: String { get }
    var protocolName: String { get }
    var supportsExtended: Bool { get }
    var requestCount: Int { get }
    var averageRequestMilliseconds: Double { get }
    var batchingWorks: Bool { get }
    var aggressiveTiming: Bool { get }
    var allowsAutomaticProbing: Bool { get }
    var stopPollingOnFirstFault: Bool { get }
    func start() throws
    func close()
    func relaxTiming()
    func adapterVoltage() -> Double?
    func supportedPIDs() throws -> Set<UInt8>
    func probePIDs(_ pids: [UInt8]) -> Set<UInt8>
    func readPID(_ pid: UInt8, timeout: TimeInterval?) throws -> [UInt8]
    func readPIDs(_ pids: [UInt8]) throws -> [UInt8: [UInt8]]
    func readDIDs(header: String, response: String, dids: [UInt16]) throws -> [UInt16: [UInt8]]
    func probeDIDs(header: String, response: String, dids: [UInt16], giveUpAfter: Int) throws -> ELM327.DIDSurvey
    func readVIN() throws -> String?
    func readTroubleCodes() throws -> ELM327.TroubleCodes
    func clearTroubleCodes() throws
}

extension ELM327: OBDClient {
    public var allowsAutomaticProbing: Bool { true }
    public var stopPollingOnFirstFault: Bool { false }
    public func close() { channel.close() }
}

extension OBDClient {
    public func readPID(_ pid: UInt8) throws -> [UInt8] { try readPID(pid, timeout: nil) }
    public func probeDIDs(header: String, response: String, dids: [UInt16]) throws -> ELM327.DIDSurvey {
        try probeDIDs(header: header, response: response, dids: dids, giveUpAfter: 8)
    }
}
