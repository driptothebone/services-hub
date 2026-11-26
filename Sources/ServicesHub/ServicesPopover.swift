import SwiftUI

/// App-local opaque floor under the kit's translucent Retro button fills.
/// Standard keeps the native style; the vendored suite kit stays unchanged.
struct OpaqueCRTButtonBacking: ViewModifier {
    @Environment(\.visualTheme) private var theme

    func body(content: Content) -> some View {
        content.background {
            if theme.isRetro { CRTPalette.floor }
        }
    }
}

extension View {
    func opaqueCRTButton() -> some View { modifier(OpaqueCRTButtonBacking()) }
}

/// Refresh button with a small "scanning" indicator (#28). The popover and
/// window show the last results at once; this says a background scan is on.
struct RefreshControl: View {
    @EnvironmentObject var appState: ServicesAppState

    var body: some View {
        HStack(spacing: 6) {
            Button { appState.refreshNow() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.themed)
                .opaqueCRTButton()
                .controlSize(.small)
                .disabled(appState.discoveryInProgress)
                .help(String(localized: "Refresh: scan this Mac and re-check every item"))
                .accessibilityLabel(String(localized: "Refresh"))
                // Draw the spinner outside the header's layout, 6 pt left of Refresh.
                .overlay(alignment: .leading) {
                    HStack {
                        if appState.discoveryInProgress {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
                                .accessibilityLabel(String(localized: "Scanning…"))
                        }
                    }
                    .fixedSize()
                    .allowsHitTesting(false)
                    // The conditional child doesn't forward an alignment guide.
                    .alignmentGuide(.leading) { $0[.trailing] + 6 }
                }
        }
    }
}

/// Services app popover: server-process toggles. Themed like the window; the
/// CRT refresh sweep stays off here (small surfaces stay still).
struct ServicesPopover: View {
    @EnvironmentObject var appState: ServicesAppState

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(spacing: 12) {
                    ServicesSection()
                }
                .padding(16)
            }
            .scrollIndicators(.hidden)

            Divider()
            footer
        }
        .frame(width: 320)
        .themeRoot(brand: .servicesHub, allowsSweep: false)
    }

    private var header: some View {
        HStack(spacing: 8) {
            ThemedBrandHeader(brand: .servicesHub) { TicToolsPixelLogo() }
            Spacer()
            RefreshControl()
            // The app's real Settings (in the dashboard window): opening it
            // closes this popover first, then activates the app.
            TicToolsSettingsButton(help: String(localized: "Settings")) { appState.openSettings() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var footer: some View {
        HStack {
            TicToolsFooterLink(String(localized: "Dashboard"), help: String(localized: "Open the Services Hub dashboard")) {
                appState.openMainWindow?()
            }
            Spacer()
            TicToolsFooterLink(String(localized: "Quit")) { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}
