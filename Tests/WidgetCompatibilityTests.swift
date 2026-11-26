import Foundation

@main
struct WidgetCompatibilityTests {
    static func main() throws {
        let legacyJSON = #"{"updatedAt":0,"rows":[{"id":"a","name":"A","state":"running"},{"id":"b","name":"B","state":"off"}]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let legacy = try decoder.decode(ServiceStatusSnapshot.self, from: Data(legacyJSON.utf8))
        guard legacy.rows.count == 2 else { fatalError("legacy widget snapshot no longer decodes") }

        let futureJSON = #"{"updatedAt":0,"rows":[{"id":"a","name":"A","state":"pausing"}]}"#
        let future = try decoder.decode(ServiceStatusSnapshot.self, from: Data(futureJSON.utf8))
        guard future.rows.first?.state == .off else {
            fatalError("unknown future widget state should preserve the snapshot with a safe fallback")
        }

        let stopping = ServiceStatusSnapshot(
            updatedAt: Date(timeIntervalSince1970: 0),
            rows: [.init(id: "a", name: "A", state: .stopping, fault: nil)]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let wire = String(decoding: try encoder.encode(stopping), as: UTF8.self)
        guard !wire.contains("\"stopping\"") else {
            fatalError("new app emitted a widget state that the previous widget cannot decode")
        }
        let fresh = Date(timeIntervalSince1970: 1_000)
        let snapshot = ServiceStatusSnapshot(updatedAt: fresh, rows: [])
        precondition(!snapshot.isStale(at: fresh), "fresh snapshot is live")
        precondition(!snapshot.isStale(at: fresh.addingTimeInterval(299)), "snapshot before timeout remains live")
        precondition(snapshot.isStale(at: fresh.addingTimeInterval(300)), "snapshot becomes stale at five minutes")
        precondition(snapshot.isStale(at: fresh.addingTimeInterval(900)), "app quit cannot leave live status forever")
        precondition(snapshot.isStale(at: fresh.addingTimeInterval(-1)), "future-dated snapshot fails closed")
        print("WidgetCompatibilityTests: PASS (8 checks)")
    }
}