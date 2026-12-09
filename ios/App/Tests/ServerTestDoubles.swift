// Test doubles for the server client and TLS: a scripted transport, answers, a made-up token and
// certificates, a fake trust evaluation, and running another program for the cross-checks.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

// MARK: - HTTP

/// Answers each request with the next scripted result and records every request. An optional hold
/// keeps a request waiting until `release()`.
final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    typealias Answer = Result<HTTPResponse, TransportFailure>
    private let lock = NSLock()
    private var answers: [@Sendable (HTTPRequest) -> Answer]
    private var _requests: [HTTPRequest] = []
    private var holds: [CheckedContinuation<Void, Never>] = []
    private var holding = false
    private var _inFlight = 0
    private var _maxInFlight = 0

    init(_ answers: [Answer] = []) { self.answers = answers.map { answer in { _ in answer } } }

    func then(_ answer: Answer) { lock.withLock { answers.append({ _ in answer }) } }
    func then(_ answer: @escaping @Sendable (HTTPRequest) -> Answer) { lock.withLock { answers.append(answer) } }

    var requests: [HTTPRequest] { lock.withLock { _requests } }
    var maxInFlight: Int { lock.withLock { _maxInFlight } }
    var waiting: Int { lock.withLock { holds.count } }

    func hold() { lock.withLock { holding = true } }

    func release() {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            holding = false
            defer { holds = [] }
            return holds
        }
        waiting.forEach { $0.resume() }
    }

    func send(_ request: HTTPRequest) async -> Result<HTTPResponse, TransportFailure> {
        lock.withLock {
            _requests.append(request)
            _inFlight += 1
            _maxInFlight = max(_maxInFlight, _inFlight)
        }
        let mustWait = lock.withLock { holding }
        if mustWait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = lock.withLock {
                    if holding {
                        holds.append(continuation)
                        return false
                    }
                    return true
                }
                if resumeNow { continuation.resume() }
            }
        }
        let answer: (@Sendable (HTTPRequest) -> Answer)? = lock.withLock {
            _inFlight -= 1
            return answers.isEmpty ? nil : answers.removeFirst()
        }
        guard let answer else {
            XCTFail("unexpected request \(request)")
            return .failure(.network)
        }
        return answer(request)
    }
}

func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Result<HTTPResponse, TransportFailure> {
    var all = headers
    all["Content-Type"] = "application/json"
    return .success(HTTPResponse(status: status, headers: all, body: Array(text.utf8)))
}

func plain(_ status: Int, _ text: String = "", headers: [String: String] = [:]) -> Result<HTTPResponse, TransportFailure> {
    .success(HTTPResponse(status: status, headers: headers, body: Array(text.utf8)))
}

func errorBody(_ status: Int, _ code: String, retryAfter: String? = nil) -> Result<HTTPResponse, TransportFailure> {
    json(status, "{\"detail\": \"fixed text\", \"code\": \"\(code)\"}",
         headers: retryAfter.map { ["Retry-After": $0] } ?? [:])
}

func stored(_ batchId: String, new: Int = 2, status: String = "stored") -> Result<HTTPResponse, TransportFailure> {
    json(200, """
    {"status": "\(status)", "batch_id": "\(batchId)", "received": 2, "new": \(new), "server_time_ms": 1800000000000,
     "ring": {"serial": "SYNTHETIC0001", "resume_cursor_ms": 0, "records_total": 2}}
    """)
}

/// A made-up token in the right form; never a real one.
let testTokenText = "cor1_0123abcd_" + String(repeating: "A", count: 21) + "-_" + String(repeating: "z", count: 20)
let testToken = DeviceToken(testTokenText)!
let testAddress = ServerAddress.parse("https://ring.example.test:27443")!

func testBatchId(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }

// MARK: - TLS

/// A trust evaluation as Security does it, reduced to sets: the chain ends at `chainRoot` and names
/// `certificateHosts`; the system trusts `systemRoots`. Anchors set with "only" replace the system roots,
/// without it they are added to them. It records every call.
final class FakeTrust: ServerTrustObject {
    enum Call: Equatable {
        case policy(String), anchors([[UInt8]]), anchorsOnly(Bool), evaluate
    }

    let chainRoot: [UInt8]
    let certificateHosts: Set<String>
    let systemRoots: [[UInt8]]
    var failSetting = false
    private(set) var calls: [Call] = []
    private var policyHost: String?
    private var anchors: [[UInt8]] = []
    private var anchorsOnly = false

    init(chainRoot: [UInt8], certificateHosts: Set<String>, systemRoots: [[UInt8]] = []) {
        self.chainRoot = chainRoot
        self.certificateHosts = certificateHosts
        self.systemRoots = systemRoots
    }

    func setSSLPolicy(host: String) -> Bool {
        calls.append(.policy(host))
        policyHost = host
        return !failSetting
    }

    func setAnchorCertificates(_ certificates: [[UInt8]]) -> Bool {
        calls.append(.anchors(certificates))
        anchors = certificates
        return !failSetting
    }

    func setAnchorCertificatesOnly(_ only: Bool) -> Bool {
        calls.append(.anchorsOnly(only))
        anchorsOnly = only
        return !failSetting
    }

    func evaluate() -> Bool {
        calls.append(.evaluate)
        let trusted = anchorsOnly ? anchors : anchors + systemRoots
        guard trusted.contains(chainRoot) else { return false }
        guard let policyHost else { return true }   // no SSL policy: any name passes
        return certificateHosts.contains(policyHost)
    }
}

final class FakeIdentity: ClientIdentity, @unchecked Sendable {
    let certificateDER: [UInt8]
    init(certificateDER: [UInt8]) { self.certificateDER = certificateDER }
}

// MARK: - Made-up certificates

/// DER with a definite length in the shortest form.
func derElement(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
    let count = content.count
    let length: [UInt8]
    switch count {
    case ..<0x80: length = [UInt8(count)]
    case ..<0x100: length = [0x81, UInt8(count)]
    case ..<0x10000: length = [0x82, UInt8(count >> 8), UInt8(count & 0xff)]
    default: length = [0x83, UInt8(count >> 16), UInt8((count >> 8) & 0xff), UInt8(count & 0xff)]
    }
    return [tag] + length + content
}

/// A certificate-shaped DER value (the X.509 field order, made-up content, no real key or signature).
/// `notAfter` is the time's text; `utc` picks UTCTime (tag 0x17) over GeneralizedTime (0x18).
func madeUpCertificate(notBefore: String = "260101000000Z", notAfter: String, notAfterUTC: Bool = true,
                       withVersion: Bool = true, subjectPadding: Int = 0, seed: UInt8 = 1) -> [UInt8] {
    func time(_ text: String, utc: Bool) -> [UInt8] { derElement(utc ? 0x17 : 0x18, Array(text.utf8)) }
    let algorithm = derElement(0x30, derElement(0x06, [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b])
        + [0x05, 0x00])
    let name = derElement(0x30, derElement(0x31, derElement(0x30, derElement(0x06, [0x55, 0x04, 0x03])
        + derElement(0x0c, Array("made-up test \(seed)".utf8) + [UInt8](repeating: 0x61, count: subjectPadding)))))
    let notBeforeIsUTC = notBefore.count == 13
    var tbs: [UInt8] = []
    if withVersion { tbs += derElement(0xa0, derElement(0x02, [0x02])) }
    tbs += derElement(0x02, [seed, 0x23, 0x45])
    tbs += algorithm
    tbs += name
    tbs += derElement(0x30, time(notBefore, utc: notBeforeIsUTC) + time(notAfter, utc: notAfterUTC))
    tbs += name
    tbs += derElement(0x30, algorithm + derElement(0x03, [0x00] + [UInt8](repeating: seed, count: 16)))
    return derElement(0x30, derElement(0x30, tbs) + algorithm + derElement(0x03, [0x00] + [UInt8](repeating: 0x5a, count: 32)))
}

// MARK: - Running another program (the cross-checks)

#if os(Linux) || os(macOS)
enum CrossCheck {
    /// <repo>, from this file's path: <repo>/ios/App/Tests/<file>.
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The backend's Python: RINGCORE_PYTHON (as for RingCore's cross-check), else <repo>/backend/venv/bin/python.
    static func python() -> String? {
        if let configured = ProcessInfo.processInfo.environment["RINGCORE_PYTHON"], !configured.isEmpty {
            return configured
        }
        let local = repo.appendingPathComponent("backend/venv/bin/python").path
        return FileManager.default.isExecutableFile(atPath: local) ? local : nil
    }

    static func executable(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        for directory in path.split(separator: ":") {
            let candidate = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Runs the program to its end and gives its exit status and its output (stdout and stderr together).
    static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil,
                    directory: URL? = nil, input: [UInt8]? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = directory }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        try process.run()
        if let input {
            stdin.fileHandleForWriting.write(Data(input))
            try stdin.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// A new private directory under the temporary directory; the caller removes it.
    static func scratchDirectory(_ prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
}
#endif
