import Foundation

/// One complete instruction for an agent: where the CLI is, what is safe, and
/// the exact control workflow, so an agent never guesses at toggles.
enum AgentInstruction {
    static func text(cliPath: String) -> String {
        "Services Hub has a CLI at \"\(cliPath)\" (also linked as services-hub in ~/.local/bin). Run it with --help and add --json for machine-readable output. "
            + "scan, list, show, status and doctor only read. add/import, add --scan <key>, edit, rename and hide only change monitoring and never start or stop anything. "
            + "To let Services Hub turn a service on and off takes two steps, each only with my explicit OK: trust <id> --yes (the app's Trust button), "
            + "then control <id> on --yes. After that, start <id> and stop <id> work; control <id> off revokes control and untrust <id> --yes withdraws trust."
    }
}
