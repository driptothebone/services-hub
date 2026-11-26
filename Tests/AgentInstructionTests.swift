import Foundation

// Settings › Agents hands an agent ONE block. It must carry the CLI path and
// the exact control workflow, so an agent never guesses at toggles.
@main
struct AgentInstructionTests {
    static func main() {
        var failures: [String] = []
        func expect(_ ok: Bool, _ msg: String) { if !ok { failures.append(msg) } }
        let text = AgentInstruction.text(cliPath: "/Apps/Services Hub.app/Contents/Helpers/services-hub")
        expect(text.contains("\"/Apps/Services Hub.app/Contents/Helpers/services-hub\""), "instruction names the quoted CLI path")
        expect(text.contains("--help") && text.contains("--json"), "instruction points at --help and --json")
        expect(text.contains("trust <id> --yes") && text.contains("Trust button") && !text.contains("no CLI trust command"),
               "instruction gives the CLI trust command (#31) and names the app's button")
        expect(text.contains("untrust <id> --yes"), "instruction says how to withdraw trust")
        expect(text.contains("~/.local/bin"), "instruction mentions the PATH link")
        expect(text.contains("control <id> on --yes"), "instruction gives the exact opt-in command")
        expect(text.contains("explicit OK"), "instruction requires the user's explicit OK before control")
        expect(text.contains("start <id>") && text.contains("stop <id>") && text.contains("control <id> off"), "instruction covers start, stop and revoke")
        expect(!text.contains("\n"), "instruction is one pasteable paragraph")
        if failures.isEmpty { print("AgentInstructionTests: ok") } else { failures.forEach { print("FAIL: \($0)") }; exit(1) }
    }
}
