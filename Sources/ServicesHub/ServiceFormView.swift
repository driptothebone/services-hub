import SwiftUI

/// Sheet for creating or editing a service. Every field maps to `ServiceManifest`;
/// the live "Will run" preview is the security review (auto-trusted on save).
/// Laid out in the tic-tools kit's grouped rows (`ThemedSettingsGroup`), so it
/// wears Retro CRT or Standard like the rest of the app.
struct ServiceFormView: View {
    @EnvironmentObject var appState: ServicesAppState
    @ObservedObject var model: ServiceFormModel
    @State private var showJSON = false
    @State private var showAdvanced = false
    /// The sheet's height; the render harness passes a taller one to show
    /// every section at once.
    var sheetHeight: CGFloat = 600
    /// Read from storage, not `\.visualTheme`: this view installs the theme
    /// root itself, so the environment above it has no theme yet.
    @AppStorage(VisualTheme.defaultsKey) private var theme: VisualTheme = .defaultTheme

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !model.isEditing { templateSection.zIndex(6) }
                    identitySection.zIndex(5)
                    commandSection.zIndex(4)
                    controlSection
                    if model.observe == nil { lifecycleSection.zIndex(3) }
                    healthSection.zIndex(2)
                    previewSection.zIndex(1)
                }
                .padding(16)
            }
            Divider()
            footer
        }
        .frame(width: 480, height: sheetHeight)
        .themeRoot(brand: .servicesHub)
    }

    @ViewBuilder
    private var controlSection: some View {
        if model.observe != nil {
            ThemedSettingsGroup(title: String(localized: "Control permission")) {
                Text("Read-only item: there is no command, launchd job or switch to control, so it stays observe-only.")
                    .themedText(.caption)
                    .padding(.vertical, 7)
            }
        } else if let generation = model.originalGeneration,
           let service = appState.managed.first(where: { $0.generation == generation }) {
            ThemedSettingsGroup(title: String(localized: "Control permission")) {
                ThemedSettingsSwitchRow(title: String(localized: "Allow Services Hub to turn this on and off"), isOn: Binding(
                    get: { service.canControl },
                    set: { _ = appState.setControlAllowed(generation, allowed: $0) }
                ))
                .disabled(!service.trusted)
                Text("Off by default. Changes apply immediately. Allows process start/stop or requests to its owner. Turning permission off leaves it running. Edits reset this permission; trust first in the list.")
                    .themedText(.caption)
                    .padding(.vertical, 7)
            }
        } else {
            Text("New services are observe-only. After saving, use Edit to explicitly allow control.")
                .themedText(.caption)
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.isEditing ? String(localized: "Edit Service") : String(localized: "New Service"))
                    .themedText(.heading, standard: .headline)
                    .foregroundStyle(.primary)
                Text(model.isEditing ? model.id : String(localized: "Add a server, bot, or daemon"))
                    .themedText(.caption, standard: .caption2)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var templateSection: some View {
        ThemedSettingsGroup(title: String(localized: "Start from a template")) {
            HStack(spacing: 8) {
                ForEach(ServiceFormModel.Template.allCases) { t in
                    Button { model.apply(t) } label: {
                        VStack(spacing: 5) {
                            Image(systemName: t.systemImage).font(.title3)
                            Text(t.title).font(.caption2)
                            Text(t.blurb).font(.system(size: 9)).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.themed)
                    .opaqueCRTButton()
                }
            }
            .padding(.vertical, 7)
        }
    }

    private var identitySection: some View {
        ThemedSettingsGroup(title: String(localized: "What is it")) {
            fieldRow(String(localized: "Name")) {
                TextField("Name", text: $model.name)
                    .onChange(of: model.name) { model.nameChanged() }
            }
            fieldRow(String(localized: "Identifier")) {
                TextField("Identifier", text: Binding(
                    get: { model.id },
                    set: { model.idEditedManually($0) }
                ), prompt: Text("com.example.my-service"))
                    .font(.system(.body, design: .monospaced))
            }
            .help("Stable unique key — filled in from the name; only change it if you need a specific id.")
            fieldRow(String(localized: "Group")) {
                TextField("Group", text: $model.category, prompt: Text("optional — which card it appears on"))
            }
            .help("Services with the same group share a card; leave blank to group automatically.")
            fieldRow(String(localized: "Address to open")) {
                TextField("Address to open", text: $model.openURL,
                          prompt: Text(model.build().defaultBrowserURL?.absoluteString ?? String(localized: "optional — https://example.com/")))
            }
            .help("Optional HTTP(S) address for Open in Browser. Leave blank to use the health URL’s origin or the TCP port on loopback.")
            if let error = model.openURLValidationError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .themedText(.caption)
                    .foregroundStyle(StatusTone.warning.color(in: theme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 7)
            }
        }
    }

    private var commandSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ThemedSettingsGroup(title: String(localized: "What it runs")) {
                if model.observe != nil {
                    Label("Watched read-only — Services Hub never runs, stops or signals it, and it can't be opted into control. To control it, add it again as a service with a program or launchd job.",
                          systemImage: "eye")
                        .themedText(.caption)
                        .padding(.vertical, 7)
                } else if let sw = model.switchControl {
                    Label("A shared switch — toggling writes \(sw.stateFile) and the owning app reacts. No process is run; there is no command to edit here.",
                          systemImage: "switch.2")
                        .themedText(.caption)
                        .padding(.vertical, 7)
                } else if let job = model.launchdJob {
                    Label("Managed through launchd — job “\(job.label)”. Start and stop go through launchctl; there is no command to edit here.",
                          systemImage: "building.columns")
                        .themedText(.caption)
                        .padding(.vertical, 7)
                } else {
                    execCommandFields
                }
            }
            if !model.hasNoCommand {
                Text("A program plus its arguments — never a shell command string. Secrets (API keys, bot tokens) live in the macOS Keychain, not in the service file.")
                    .themedText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
        .onAppear {
            if !model.cwd.isEmpty || !model.envText.isEmpty || !model.secretsText.isEmpty
                || !model.storedSecretNames.isEmpty {
                showAdvanced = true
            }
        }
    }

    @ViewBuilder
    private var execCommandFields: some View {
            fieldRow(String(localized: "Program")) {
                TextField("Program", text: $model.command, prompt: Text("/opt/homebrew/bin/python3"))
                    .font(.system(.body, design: .monospaced))
            }
            .help("Full path to the executable itself — not a shell command line.")
            editorField(String(localized: "Arguments — one per line"), text: $model.argsText, height: 56)
            ThemedSectionHeader(String(localized: "More options"), summary: String(localized: "folder, environment, secrets"), isExpanded: $showAdvanced)
            if showAdvanced {
                fieldRow(String(localized: "Run in folder")) {
                    TextField("Run in folder", text: $model.cwd, prompt: Text("optional — ~/path/to/project"))
                        .font(.system(.body, design: .monospaced))
                }
                editorField(String(localized: "Environment — KEY=VALUE, one per line"), text: $model.envText, height: 44)
                editorField(String(localized: "Secrets — NAME=value, kept in the Keychain (not the file)"), text: $model.secretsText, height: 44)
                if !model.storedSecretNames.isEmpty {
                    Label("In Keychain: \(model.storedSecretNames.joined(separator: ", ")) — leave blank to keep; NAME= to remove",
                          systemImage: "key.fill")
                        .themedText(.caption, standard: .caption2)
                        .padding(.bottom, 7)
                }
            }
    }

    /// launchd and Hermes checks are offered only where the item has them:
    /// a launchd job, or an opened `hermes-profile` manifest (#27).
    private var healthCheckOptions: [(value: HealthCheck.Kind, label: String)] {
        var options: [(value: HealthCheck.Kind, label: String)] = [
            (HealthCheck.Kind.tcp, String(localized: "Listening on a TCP port")),
            (HealthCheck.Kind.http, String(localized: "HTTP endpoint")),
            (HealthCheck.Kind.pgrep, String(localized: "Running process (pgrep)")),
            (HealthCheck.Kind.pidfile, String(localized: "PID file")),
        ]
        if model.launchdJob != nil {
            options.append((HealthCheck.Kind.launchd, String(localized: "launchd reports it running")))
        }
        if model.offersHermesProfile {
            options.append((HealthCheck.Kind.hermesProfile, String(localized: "Hermes gateway serves the profile")))
        }
        return options
    }

    private var healthSection: some View {
        ThemedSettingsGroup(title: String(localized: "How to tell it's running")) {
            ThemedSettingsControlRow(title: String(localized: "Check")) {
                ThemedMenuPicker(String(localized: "Check"), selection: $model.healthType, options: healthCheckOptions)
            }
            .zIndex(1)
            switch model.healthType {
            case .tcp:
                fieldRow(String(localized: "Host")) { TextField("Host", text: $model.host, prompt: Text("127.0.0.1")) }
                fieldRow(String(localized: "Port")) { TextField("Port", text: $model.portText, prompt: Text("8000")) }
            case .http:
                fieldRow(String(localized: "URL")) { TextField("URL", text: $model.url, prompt: Text("http://127.0.0.1:8000/health")) }
                fieldRow(String(localized: "Expected status")) {
                    TextField("Expected status", text: $model.expectStatusText, prompt: Text("200"))
                }
            case .pgrep:
                editorField(String(localized: "Match patterns — one per line"), text: $model.patternsText, height: 44)
                ThemedSettingsSwitchRow(title: String(localized: "All patterns must match"), isOn: $model.requireAll)
            case .pidfile:
                fieldRow(String(localized: "PID file path")) {
                    TextField("PID file path", text: $model.pidfilePath, prompt: Text("/tmp/my-service.pid"))
                }
            case .launchd:
                Text("Up while launchd reports a running process for its job (read-only).")
                    .themedText(.caption)
                    .padding(.vertical, 7)
            case .hermesProfile:
                fieldRow(String(localized: "Hermes profile")) {
                    TextField("Hermes profile", text: $model.hermesProfile, prompt: Text(verbatim: "default"))
                }
                Text("Up while the Hermes gateway's state file says it serves this profile (read-only).")
                    .themedText(.caption)
                    .padding(.vertical, 7)
            }
        }
    }

    private var lifecycleSection: some View {
        ThemedSettingsGroup(title: String(localized: "Who owns it")) {
            ThemedSettingsControlRow(title: String(localized: "Owner")) {
                ThemedMenuPicker(String(localized: "Owner"), selection: $model.mode, options: [
                    (ServiceMode.supervised, String(localized: "Services Hub keeps it running (supervised)")),
                    (ServiceMode.cooperative, String(localized: "Something else owns it (cooperative)")),
                ])
                .controlSize(.small)
            }
            .zIndex(2)
            if model.mode == .supervised {
                ThemedSettingsSwitchRow(title: String(localized: "Start automatically when Services Hub launches"), isOn: $model.autostart)
                ThemedSettingsControlRow(title: String(localized: "If it stops")) {
                    ThemedMenuPicker(String(localized: "If it stops"), selection: $model.restart, options: [
                        ("no", String(localized: "Leave it stopped")),
                        ("on-failure", String(localized: "Restart on failure")),
                        ("always", String(localized: "Always keep running")),
                    ])
                }
                .zIndex(1)
            }
            Text(model.mode == .supervised
                 ? String(localized: "The switch is persistent: Services Hub starts, stops, and respawns this service to match it.")
                 : String(localized: "The switch mirrors what's actually running and sends one-time start/stop requests — right for services an agent, launchd, or another app manages."))
                .themedText(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 7)
        }
    }

    private var previewSection: some View {
        ThemedSettingsGroup(title: String(localized: "Will run")) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.commandPreview.isEmpty ? "—" : model.commandPreview)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ThemedSectionHeader(String(localized: "Show manifest JSON"), isExpanded: $showJSON)
                if showJSON {
                    Text(jsonPreview)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.vertical, 7)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let err = model.validationError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(StatusTone.warning.color(in: theme))
                    .lineLimit(2)
            }
            Spacer()
            Button("Cancel") {
                appState.presentingForm = false
                appState.formModel = nil
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(.themed)
            .opaqueCRTButton()
            Button(model.isEditing ? String(localized: "Save") : String(localized: "Save & Trust")) {
                appState.saveFromForm(model)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.themedProminent)
            .opaqueCRTButton()
            .disabled(!model.isValid)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// One labelled text field: the label left (kit row label), the themed
    /// field filling the right-hand column.
    private func fieldRow<Field: View>(_ title: String, @ViewBuilder field: () -> Field) -> some View {
        let field = field()
        return ThemedSettingsControlRow(title: title) {
            field
                .labelsHidden()
                .textFieldStyle(.themed)
                .frame(width: 270)
        }
    }

    /// A multi-line editor in the field's look: Retro square panel on the
    /// control hairline, Standard the soft rounded well it always had.
    @ViewBuilder
    private func editorField(_ label: String, text: Binding<String>, height: CGFloat) -> some View {
        let retro = theme.isRetro
        let shape = RoundedRectangle(cornerRadius: retro ? 0 : 5, style: .continuous)
        VStack(alignment: .leading, spacing: 3) {
            Text(label).themedText(.caption)
            TextEditor(text: text)
                .font(.system(.caption, design: .monospaced))
                .frame(height: height)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(shape.fill(retro ? CRTPalette.panel : Color.primary.opacity(0.05)))
                .overlay(shape.strokeBorder(retro ? CRTPalette.controlLine : Color.clear, lineWidth: 1))
        }
        .padding(.vertical, 7)
    }

    private var jsonPreview: String {
        guard model.isValid else { return String(localized: "Fill in the required fields to preview the manifest.") }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        guard let data = try? enc.encode(model.build()), let s = String(data: data, encoding: .utf8) else {
            return "—"
        }
        return s
    }
}
