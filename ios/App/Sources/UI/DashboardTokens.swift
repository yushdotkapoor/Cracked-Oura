// The dashboard token on the phone: one item only the owner opens, which holds the token together with the connection
// it was issued over. The token is given out for that connection only.

import Foundation
import RingCore

public struct KeychainDashboardTokens: DashboardTokenStore {
    public static let service = "dashboard-token"
    /// Shown by iOS when it asks for the passcode.
    static let reason = "Show your dashboard"

    struct OwnerRefused: Error {}

    private let keychain: ProtectedKeychain
    private let owner: OwnerAuthentication
    private let digest: RingDigest

    init(keychain: ProtectedKeychain, owner: OwnerAuthentication, digest: RingDigest) {
        self.keychain = keychain
        self.owner = owner
        self.digest = digest
    }

    #if canImport(Security) && canImport(LocalAuthentication) && os(iOS)
    /// Over the real Keychain and Face ID.
    public init() { self.init(keychain: SecProtectedKeychain(), owner: LAOwnerAuthentication(), digest: CryptoKitDigest()) }
    #endif

    public func canStore() -> Bool { owner.passcodeIsSet() }

    /// The account is the device name, so a token of another name is found, and deleted, without asking the owner.
    public func hasToken(for connection: DashboardConnection) throws -> Bool {
        if try keychain.contains(service: Self.service, account: connection.device) { return true }
        try keychain.deleteAll(service: Self.service)
        return false
    }

    /// The rest of the connection is sealed with the token, so it is compared once the owner has passed.
    public func read(for connection: DashboardConnection) async throws -> DashboardToken? {
        guard case .passed(let proof) = await owner.ask(Self.reason) else { throw OwnerRefused() }
        guard let data = try keychain.read(service: Self.service, account: connection.device, proof: proof) else { return nil }
        let binding = binding(to: connection)
        guard data.starts(with: binding), let token = DashboardToken(String(decoding: data.dropFirst(binding.count), as: UTF8.self))
        else {
            try keychain.deleteAll(service: Self.service)
            return nil
        }
        return token
    }

    public func store(_ token: DashboardToken, for connection: DashboardConnection) throws {
        try keychain.deleteAll(service: Self.service)
        try keychain.add(service: Self.service, account: connection.device, data: binding(to: connection) + Array(token.value.utf8))
    }

    /// 32 bytes that name the address with its port, the server's CA, the client certificate and the device name. Each
    /// is hashed first, so that no two sets of values run together into the same bytes.
    func binding(to connection: DashboardConnection) -> [UInt8] {
        digest.sha256([Array(connection.device.utf8), Array(connection.address.baseURL.utf8), connection.caDER, connection.certificateDER]
            .flatMap(digest.sha256))
    }
}
