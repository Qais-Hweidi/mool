import Foundation
import MoolKeychainProtocol
import Security

/// Keep this service's binary and Info.plist stable across ordinary app updates.
/// Local signing certificates receive a build-specific Keychain partition ID.
final class KeychainService: NSObject, MoolKeychainServiceProtocol, NSXPCListenerDelegate {
    private let queue = DispatchQueue(label: "com.hweidiqais.mool.keychain")

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid(),
              let requirement = try? MoolKeychainIdentity.requirement(for: MoolKeychainIdentity.application) else {
            return false
        }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: MoolKeychainServiceProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func request(_ operation: String, account: String, data: Data?,
                 reply: @escaping @Sendable (Data?, Int32) -> Void) {
        // The service cannot be used to read unrelated Keychain entries.
        guard ["credentials", "client", "upload"].contains(account) else {
            reply(nil, errSecParam)
            return
        }
        queue.async {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.hweidiqais.mool.youtube",
                kSecAttrAccount as String: account,
            ]
            switch operation {
            case "read":
                var request = query
                request[kSecReturnData as String] = true
                request[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: CFTypeRef?
                let status = SecItemCopyMatching(request as CFDictionary, &result)
                reply(result as? Data, status)
            case "save":
                guard let data else { reply(nil, errSecParam); return }
                var status = SecItemUpdate(query as CFDictionary,
                    [kSecValueData as String: data] as CFDictionary)
                if status == errSecItemNotFound {
                    var item = query
                    item[kSecValueData as String] = data
                    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    status = SecItemAdd(item as CFDictionary, nil)
                }
                reply(nil, status)
            case "delete":
                reply(nil, SecItemDelete(query as CFDictionary))
            default:
                reply(nil, errSecParam)
            }
        }
    }
}

let service = KeychainService()
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
