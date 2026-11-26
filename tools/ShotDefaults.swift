import Foundation

/// Fixture preferences stay in memory. No suite, persistent-domain writes or
/// cleanup of any user's preferences, including when SwiftUI writes AppStorage.
final class ShotDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    private var registration: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] ?? registration[key] }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = NSNumber(value: value) }
    override func set(_ value: Int, forKey key: String) { values[key] = NSNumber(value: value) }
    override func set(_ value: Double, forKey key: String) { values[key] = NSNumber(value: value) }
    override func set(_ value: Float, forKey key: String) { values[key] = NSNumber(value: value) }
    override func removeObject(forKey key: String) { values[key] = nil }
    override func register(defaults values: [String: Any]) { registration.merge(values) { _, new in new } }
}
