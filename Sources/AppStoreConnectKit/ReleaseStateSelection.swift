import Foundation

// MARK: - Choosing a version and app info by state
//
// Neither `GET /v1/apps/{id}/appStoreVersions` nor `GET /v1/apps/{id}/appInfos` documents an
// order, and an app usually has a live record beside the one being prepared, so the first
// record of a page says nothing. The sets below follow `AppVersionState`, the legacy
// `AppStoreVersionState` and `AppInfo.Attributes.state`, and the "Editable" column of Apple's
// "App and submission statuses" help page.

/// App Store version states, grouped by what can be done to a version in them.
enum VersionStates {
    /// Not yet submitted, or handed back to the developer: editable and submittable.
    static let submittable: [String] = [
        "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "DEVELOPER_REJECTED", "REJECTED",
        "METADATA_REJECTED", "INVALID_BINARY",
    ]
    /// Submittable states, then the submitted ones in which Apple still allows metadata edits.
    static let editable: [String] = submittable + ["WAITING_FOR_REVIEW", "WAITING_FOR_EXPORT_COMPLIANCE", "ACCEPTED"]
    /// On sale.
    static let live: [String] = ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "PREORDER_READY_FOR_SALE"]
    /// Done with: none of these stands in the way of creating a new version.
    static let finished: [String] =
        live + ["REPLACED_WITH_NEW_VERSION", "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE", "NOT_APPLICABLE"]
}

/// `appInfos` states, grouped the same way.
enum AppInfoStates {
    static let editable: [String] = [
        "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "DEVELOPER_REJECTED", "REJECTED",
        "METADATA_REJECTED", "INVALID_BINARY", "WAITING_FOR_REVIEW", "ACCEPTED",
    ]
    static let finished: [String] = VersionStates.finished + ["REPLACED_WITH_NEW_INFO"]
}

extension Array where Element == AppStoreVersionResource {
    /// The version in the earliest of `states` that any version is in; the newest of several.
    func first(inOrderOf states: [String]) -> AppStoreVersionResource? {
        let newestFirst = sorted {
            ($0.attributes?.createdDate ?? "", $0.id) > ($1.attributes?.createdDate ?? "", $1.id)
        }
        for state in states {
            if let match = newestFirst.first(where: { $0.lifecycleState == state }) { return match }
        }
        return nil
    }

    /// `"1.2.0 is IN_REVIEW, ..."`, for an error that has to say why nothing was selected.
    var stateSummary: String {
        map { "\($0.attributes?.versionString ?? $0.id) is \($0.lifecycleState ?? "in an unknown state")" }
            .sorted()
            .joined(separator: ", ")
    }
}

extension AppStoreVersionResource {
    /// `appVersionState`, or the deprecated `appStoreState` when that is all there is.
    var lifecycleState: String? {
        attributes?.appVersionState ?? attributes?.appStoreState
    }
}
