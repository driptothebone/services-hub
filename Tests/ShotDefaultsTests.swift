import Foundation

@main
struct ShotDefaultsTests {
    static func main() {
        let defaults = ShotDefaults()
        defaults.register(defaults: ["flag": true, "theme": "standard"])
        precondition(defaults.bool(forKey: "flag"))
        defaults.set(false, forKey: "flag")
        precondition(!defaults.bool(forKey: "flag"))
        defaults.removeObject(forKey: "flag")
        precondition(defaults.bool(forKey: "flag"))
        defaults.set("retro", forKey: "theme")
        precondition(defaults.string(forKey: "theme") == "retro")
        defaults.set(42, forKey: "number")
        precondition(defaults.integer(forKey: "number") == 42)
        defaults.set(2.5, forKey: "number")
        precondition(defaults.double(forKey: "number") == 2.5)
        defaults.set(["id": "hash"], forKey: "map")
        precondition(defaults.dictionary(forKey: "map")?["id"] as? String == "hash")
        let second = ShotDefaults()
        precondition(second.object(forKey: "map") == nil)
        print("ShotDefaultsTests: PASS (8 checks; memory only)")
    }
}
