import Foundation
import Security

@objc public protocol MoolKeychainServiceProtocol {
    func request(_ operation: String, account: String, data: Data?,
                 reply: @escaping @Sendable (Data?, Int32) -> Void)
}

public enum MoolKeychainIdentity {
    public static let application = "com.hweidiqais.mool"
    public static let service = "com.hweidiqais.mool.keychain"

    /// Trust the counterpart's identifier with exactly our own signing authority.
    /// Works for the local certificate and Developer ID, without accepting arbitrary apps.
    public static func requirement(for identifier: String) throws -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text,
              let ownIdentifier = Bundle.main.bundleIdentifier else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecCSUnsigned))
        }
        let current = text as String
        let marker = "identifier \"\(ownIdentifier)\""
        guard current.contains(marker), current.contains("certificate") else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecCSUnsigned))
        }
        return current.replacingOccurrences(of: marker, with: "identifier \"\(identifier)\"")
    }
}
