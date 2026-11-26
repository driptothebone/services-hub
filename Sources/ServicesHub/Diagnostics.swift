import Foundation

/// Append-only diagnostic logging shared by both apps. Each app passes its own
/// log path so the Voice app (dictation) and Services app (process management)
/// don't contend on one file.
enum Diagnostics {
    static func log(_ message: String, to path: String) {
        let line = "\(Date()): \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        PrivateFiles.appendDiagnostic(data, to: path)
    }
}
