// Asking for the phone's owner: Face ID, with the passcode as iOS's own fallback (policy `deviceOwnerAuthentication`).
// The real one, over LAContext, exists only on iOS (`swift test` on a Mac must never ask its owner); tests script the
// answers.

import RingCore

#if canImport(LocalAuthentication) && os(iOS)
import LocalAuthentication
#endif

/// That the owner passed, as the Keychain takes it (`LAOwnerProof`); it stands for one answer.
public protocol OwnerProof: AnyObject, Sendable {}

public enum OwnerCheck: Sendable {
    case passed(OwnerProof)
    /// This phone has no passcode, so nobody can be asked.
    case passcodeNotSet
    /// Cancelled, not recognised, or any other failure.
    case refused
}

public protocol OwnerAuthentication: Sendable {
    /// Whether this phone has a passcode. Never asks the owner.
    func passcodeIsSet() -> Bool
    /// Asks the owner, every time anew. `reason` is what iOS shows with a passcode or Touch ID.
    func ask(_ reason: String) async -> OwnerCheck
}

#if canImport(LocalAuthentication) && os(iOS)
/// `@unchecked`: the context is made and asked by `LAOwnerAuthentication`, then only handed to the Keychain.
final class LAOwnerProof: OwnerProof, @unchecked Sendable {
    let context: LAContext
    init(_ context: LAContext) { self.context = context }
}

public struct LAOwnerAuthentication: OwnerAuthentication {
    public init() {}

    public func passcodeIsSet() -> Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    public func ask(_ reason: String) async -> OwnerCheck {
        let proof = LAOwnerProof(LAContext())   // a new context: one that has passed would pass again unasked
        return await withCheckedContinuation { (answered: CheckedContinuation<OwnerCheck, Never>) in
            proof.context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { passed, error in
                if passed {
                    answered.resume(returning: .passed(proof))
                } else if let error = error as? LAError, error.code == .passcodeNotSet {
                    answered.resume(returning: .passcodeNotSet)
                } else {
                    answered.resume(returning: .refused)
                }
            }
        }
    }
}
#endif
