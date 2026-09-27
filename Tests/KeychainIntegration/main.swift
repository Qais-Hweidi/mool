import Foundation
import Security

// This probe requests an unsupported account. It never reads or changes credentials.
let denied = CommandLine.arguments.contains("--expect-denied")
let connection = NSXPCConnection(serviceName: MoolKeychainIdentity.service)
connection.remoteObjectInterface = NSXPCInterface(with: MoolKeychainServiceProtocol.self)
connection.resume()
let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler { error in
    print(denied ? "PASS: unauthorized client rejected" : "FAIL: authorized client rejected (\((error as NSError).code))")
    exit(denied ? 0 : 1)
}
guard let service = proxy as? MoolKeychainServiceProtocol else { exit(1) }
service.request("read", account: "__invalid_test_account__", data: nil) { data, status in
    let passed = !denied && status == errSecParam && data == nil
    print(passed ? "PASS: signed Mool reached the restricted service" : "FAIL: unexpected service access")
    exit(passed ? 0 : 1)
}
exit(1)
