import Foundation
import Security

// This adapter never calls Security.framework: failure cases must not touch login Keychain.
private final class FakeKeychain: ServiceKeychain {
    var items: [String: Data] = [:]
    var failAdd = false
    var failUpdate = false
    var deletions = 0
    func account(_ query: [String: Any]) -> String { query[kSecAttrAccount as String] as! String }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        guard items[account(query)] != nil else { return errSecItemNotFound }
        guard !failUpdate else { return errSecAuthFailed }
        items[account(query)] = attributes[kSecValueData as String] as? Data
        return errSecSuccess
    }
    func add(_ query: [String: Any]) -> OSStatus {
        if failAdd { return errSecAuthFailed }
        if items[account(query)] != nil { return errSecDuplicateItem }
        items[account(query)] = query[kSecValueData as String] as? Data
        return errSecSuccess
    }
    func copy(_ query: [String: Any]) -> (OSStatus, CFTypeRef?) {
        if query[kSecReturnAttributes as String] as? Bool == true {
            return (errSecSuccess, items.keys.map { [kSecAttrAccount as String: $0] } as CFArray)
        }
        guard let data = items[account(query)] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, data as CFData)
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        deletions += 1
        items[account(query)] = nil
        return errSecSuccess
    }
}

@main
struct SecretSafetyTests {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    static func main() {
        let fake = FakeKeychain()
        fake.items["old::TOKEN"] = Data("original".utf8)
        fake.failAdd = true; fake.failUpdate = true
        expect(!ServiceSecrets.set(id: "old", name: "TOKEN", value: "replacement", keychain: fake), "failed replacement reports failure")
        expect(ServiceSecrets.get(id: "old", name: "TOKEN", keychain: fake) == "original", "failed replacement retains previous secret")
        ServiceSecrets.migrate(from: "old", to: "new", keychain: fake)
        expect(ServiceSecrets.get(id: "old", name: "TOKEN", keychain: fake) == "original", "failed migration retains source secret")
        expect(fake.deletions == 0, "no delete on replacement or failed migration")
        fake.failUpdate = false
        expect(ServiceSecrets.set(id: "old", name: "TOKEN", value: "updated", keychain: fake), "existing item updates even when add is unavailable")
        fake.failAdd = false
        ServiceSecrets.migrate(from: "old", to: "new", keychain: fake)
        expect(ServiceSecrets.get(id: "new", name: "TOKEN", keychain: fake) == "updated", "successful migration stores destination")
        expect(ServiceSecrets.get(id: "old", name: "TOKEN", keychain: fake) == nil, "source deleted only after destination stored")
        print("SecretSafetyTests: PASS (7 checks; fake Keychain only)")
    }
}
