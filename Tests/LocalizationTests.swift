import Foundation

/// Runs in an isolated fixture bundle, not the real app. AppleLanguages is
/// supplied per process so Foundation's cached bundle selection is exercised.
@main
struct LocalizationTests {
    static func main() {
        let french = CommandLine.arguments[1] == "fr"
        precondition(Bundle.main.preferredLocalizations.first == (french ? "fr" : "en"))
        precondition(String(localized: "Settings") == (french ? "Réglages" : "Settings"))
        let running = 2, total = 3
        precondition(String(localized: "\(running) of \(total) running") ==
                     (french ? "2 sur 3 actifs" : "2 of 3 running"))
        let name = "api-server"
        precondition(String(localized: "Actions for \(name)") ==
                     (french ? "Actions pour api-server" : "Actions for api-server"))
        precondition(String(localized: "No services") == (french ? "Aucun service" : "No services"))
        precondition(String(localized: "Add to my list…") == (french ? "Ajouter à ma liste…" : "Add to my list…"))
        precondition(String(localized: "Configured services") == (french ? "Services configurés" : "Configured services"))
        precondition(String(localized: "Refresh") == (french ? "Actualiser" : "Refresh"))
        precondition(String(localized: "Scanning…") == (french ? "Recherche en cours…" : "Scanning…"))
        precondition(String(localized: "Refresh: scan this Mac and re-check every item") ==
                     (french ? "Actualiser : rechercher sur ce Mac et revérifier chaque élément"
                             : "Refresh: scan this Mac and re-check every item"))
        precondition(String(localized: "Unknown key") == "Unknown key")
        print("LocalizationTests: PASS (\(Bundle.main.preferredLocalizations), strings + interpolation + fallback)")
    }
}
