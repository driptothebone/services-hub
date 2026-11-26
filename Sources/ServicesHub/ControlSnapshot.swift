import Foundation

/// An explicit allowlist DTO. No manifest, launchd label, fault text, argv, env,
/// source path, healthcheck URL or secret-store object ever crosses the control
/// boundary. The display name does (the CLI must name what it lists), unless it
/// is credential-shaped.
struct ControlServiceSnapshot {
    let id: String?
    let mode: String
    let kind: String
    let trusted: Bool
    let wanted: Bool?
    let running: Bool
    let fault: Bool
    let pending: String?
    let observedAt: Date?
    var controlAllowed: Bool = false
    var portInUseByOther: Bool = false
    var name: String? = nil
    var hidden = false
    /// none (observe-only) | exec | launchd | switch.
    var controlChannel = "exec"
    /// The automatic view's section (#28) and the owner's star.
    var section: String? = nil
    var favorite = false
    /// Untrusted rows matter only when there is something trust would unlock.
    var needsReview: Bool { !trusted && controlChannel != "none" }

    private var safeName: String? { name.flatMap { ControlSafety.safeLabel($0) ? $0 : nil } }

    func value(now: Date) -> ControlValue {
        .object([
            "id": id.map(ControlValue.string) ?? .null,
            "idReason": id == nil ? .string("withheld_unsafe_identifier") : .null,
            "name": safeName.map(ControlValue.string) ?? .null,
            "nameReason": safeName == nil ? .string("withheld_unsafe_name") : .null,
            "hidden": .bool(hidden), "controlChannel": .string(controlChannel),
            "mode": .string(mode), "kind": .string(kind), "enabled": .bool(true),
            "controlAllowed": .bool(controlAllowed),
            "section": section.map(ControlValue.string) ?? .null, "favorite": .bool(favorite),
            "status": observedAt == nil ? .string("unknown") : .string(portInUseByOther ? "port_in_use_by_other" : running ? "running" : "stopped"),
            "trusted": .bool(trusted), "wanted": wanted.map(ControlValue.bool) ?? .null,
            "wantedReason": wanted == nil ? .string("cooperative_has_no_persistent_intent") : .null,
            "running": observedAt == nil ? .null : .bool(running),
            "fault": fault ? .string("reported_by_app_details_withheld") : .null,
            "pendingAction": pending.map(ControlValue.string) ?? .null,
            "observedAt": observedAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "observation": .string(observedAt.map { now.timeIntervalSince($0) > 10 ? "stale" : "recent" } ?? "not_yet_observed")
        ])
    }
}

struct ControlSnapshot {
    let services: [ControlServiceSnapshot]
    /// `list` only: the automatic view's groups and when it was last scanned.
    var sections: ControlValue? = nil
    var lastScanAt: Date? = nil
    /// `list` only: manual mode, the owner's folders and picks (#28 phase 2).
    var myList: ControlValue? = nil
    func reply(_ request: ControlRequest, now: Date = Date()) -> ControlEnvelope {
        if let local = request.localReply() { return local }
        let result: ControlValue
        switch request.command {
        case "status":
            result = .object(["appRunning": .bool(true), "enabled": .int(services.count),
                              "observedRunning": .int(services.filter { $0.observedAt != nil && $0.running }.count),
                              "unobserved": .int(services.filter { $0.observedAt == nil }.count),
                              "faults": .int(services.filter(\.fault).count),
                              "hidden": .int(services.filter(\.hidden).count),
                              "snapshotAt": .string(ISO8601DateFormatter().string(from: now))])
        case "list":
            var fields: [String: ControlValue] = ["services": .array(services.map { $0.value(now: now) })]
            if let sections {
                fields["sections"] = sections
                fields["lastScanAt"] = lastScanAt.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null
            }
            if let myList { fields["myList"] = myList }
            result = .object(fields)
        case "show":
            guard let service = services.first(where: { $0.id == request.id }) else {
                return .failure(request.command, ControlFailure(code: "not_found", message: "No enabled service with that public identifier. Review the app for withheld identifiers.", exit: 6))
            }
            result = .object(["service": service.value(now: now)])
        case "doctor":
            let stale = services.filter { $0.observedAt.map { now.timeIntervalSince($0) > 10 } ?? true }.count
            result = .object([
                "appRunning": .bool(true), "controlSocket": .string("owner_only_peer_verified"),
                "untrusted": .int(services.filter(\.needsReview).count),
                "faults": .int(services.filter(\.fault).count), "staleOrUnobserved": .int(stale),
                "withheldIdentifiers": .int(services.filter { $0.id == nil }.count),
                "healthy": .bool(stale == 0 && !services.contains { $0.needsReview || $0.fault }),
                "checks": .string("Existing app observations only; no new service probes, repairs or secret reads."),
                "humanStep": services.contains { $0.needsReview || $0.fault } ? .string("Review the affected rows in Services Hub; trust requires a human review.") : .null,
                "manifestDiskChecks": .null, "manifestDiskChecksReason": .string("not_performed_in_snapshot_only_B1"),
                "loginItemApproval": .null, "loginItemApprovalReason": .string("not_checked_in_B1")
            ])
        default: return .failure(nil, .usage)
        }
        return .success(request.command, result)
    }
}
