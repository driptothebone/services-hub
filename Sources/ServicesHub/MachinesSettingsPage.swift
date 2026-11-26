import SwiftUI

/// Settings › Machines (#28 phase 3): other computers running
/// `services-hub serve`. Add one by address and the token its
/// `services-hub pair` printed; remove one to forget it and its token.
struct MachinesSettingsPage: View {
    @EnvironmentObject var appState: ServicesAppState
    @State private var name = ""
    @State private var address = ""
    @State private var port = String(ControlRequest.defaultMachinePort)
    @State private var token = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ThemedSettingsGroup(title: String(localized: "Paired machines")) {
                if appState.remoteMachines.isEmpty {
                    Text("No machines yet. A paired machine shows up as its own group in the popover and the window, read-only.")
                        .themedText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 7)
                }
                ForEach(Array(appState.remoteMachines.enumerated()), id: \.element.id) { index, state in
                    if index > 0 { Divider() }
                    ThemedSettingsControlRow(title: state.machine.name, detail: detail(state)) {
                        Button(String(localized: "Remove")) { remove(state.machine) }
                            .buttonStyle(.themed)
                            .opaqueCRTButton()
                            .controlSize(.small)
                    }
                }
            }
            ThemedSettingsGroup(title: String(localized: "Add a machine")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("On the other machine, run services-hub pair --name \"This Mac\" --yes and then services-hub serve --tailscale (or --lan). Enter its address and paste the token it printed. The token is stored only on this Mac (0600) and never shown again.")
                        .themedText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField(String(localized: "Name"), text: $name, prompt: Text(verbatim: "Build box"))
                        .textFieldStyle(.themed)
                    HStack(spacing: 8) {
                        TextField(String(localized: "Address"), text: $address, prompt: Text(verbatim: "100.64.0.12"))
                            .textFieldStyle(.themed)
                        TextField(String(localized: "Port"), text: $port, prompt: Text(verbatim: "7788"))
                            .textFieldStyle(.themed)
                            .frame(width: 80)
                    }
                    SecureField(String(localized: "Pairing token"), text: $token, prompt: Text(verbatim: "shp_…"))
                        .textFieldStyle(.themed)
                    HStack(spacing: 8) {
                        if let problem {
                            StatusIndicator(.warning)
                            Text(problem).themedText(.caption).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(String(localized: "Add Machine"), action: add)
                            .buttonStyle(.themedProminent)
                            .opaqueCRTButton()
                            .disabled(name.isEmpty || address.isEmpty || token.isEmpty)
                    }
                }
                .padding(.vertical, 7)
            }
        }
    }

    private func detail(_ state: RemoteMachineState) -> String {
        let host = state.machine.address.contains(":") ? "[\(state.machine.address)]" : state.machine.address
        return "\(host):\(state.machine.port) · " + RemoteMachinesSection.statusLabel(state)
    }

    private func add() {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let portNumber = Int(port.trimmingCharacters(in: .whitespaces)), (1...65_535).contains(portNumber) else {
            problem = String(localized: "The port must be a number from 1 to 65535.")
            return
        }
        do {
            try appState.addMachine(name: name.trimmingCharacters(in: .whitespaces), address: address.trimmingCharacters(in: .whitespaces),
                                    port: portNumber, token: trimmed)
            // The token leaves the form once it is stored.
            name = ""; address = ""; token = ""; port = String(ControlRequest.defaultMachinePort)
            problem = nil
        } catch let failure as MachineStore.Failure {
            token = ""
            switch failure {
            case .invalidName: problem = String(localized: "Use a short plain name that starts with a letter.")
            case .invalidAddress: problem = String(localized: "Use the machine's IP address on this network or on Tailscale (for example 100.64.0.12).")
            case .invalidToken: problem = String(localized: "That is not a pairing token. Copy the whole shp_… line that pair printed.")
            case .duplicate: problem = String(localized: "A machine with that name is already paired.")
            case .tooMany: problem = String(localized: "At most 32 machines can be paired.")
            default: problem = String(localized: "Could not save the machine list.")
            }
        } catch {
            token = ""
            problem = String(localized: "Could not save the machine list.")
        }
    }

    private func remove(_ machine: PairedMachine) {
        do { try appState.removeMachine(machine.id); problem = nil } catch {
            problem = String(localized: "Could not save the machine list.")
        }
    }
}
