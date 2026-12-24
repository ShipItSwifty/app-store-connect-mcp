# Synchronize metadata and prepare a review submission

Pull localized listing text, edit it locally, and push changes to App Store Connect.

## Overview

``AppStoreReleaseService`` resolves an app by its bundle identifier. Pull metadata
before editing so you can review the existing listing:

```swift
let service = AppStoreReleaseService(client: client)
let pulled = try await service.pullMetadata(
    bundleID: "com.example.app", directory: "./metadata"
)
print(pulled.localesProcessed)
```

Each locale gets a directory containing `name.txt`, `subtitle.txt`,
`description.txt`, `keywords.txt`, `release_notes.txt`, and `promotional_text.txt`
when those values exist. Review the files before pushing: these operations change
the app's real store listing.

```swift
let pushed = try await service.pushMetadata(
    bundleID: "com.example.app", directory: "./metadata",
    resolveVersionString: { "1.4.0" }
)
print(pushed.appStoreVersionID as Any)
```

Every file is read before the first request; an unreadable one, or a directory with
nothing to push, fails there. A missing or empty file leaves its field untouched.
The push targets the version in `PREPARE_FOR_SUBMISSION`, `READY_FOR_REVIEW`, `DEVELOPER_REJECTED`, `REJECTED`,
`METADATA_REJECTED` or `INVALID_BINARY`, else one in `WAITING_FOR_REVIEW`,
`WAITING_FOR_EXPORT_COMPLIANCE` or `ACCEPTED`. The version closure runs only when a
new App Store version record is needed: there is no such version and every other one
is live or replaced. Promotional text on its own goes to the live version instead.

A push or submission that fails throws ``ASCReleaseError``. Earlier writes are not
rolled back; ``ASCReleaseError/completed`` lists them, and
``ASCReleaseError/ascError`` keeps the failure, so an authentication (401) or rate
limit (429) response can still be told apart. An error thrown by the version closure is
rethrown unchanged, and nothing has been changed by then. To handle these and every other
error of the package in one place, catch ``AppStoreConnectError``.

### Submit and inspect review status

Submit the version you just pushed by passing its id, here
`pushed.appStoreVersionID`. That version is read first and has to be in one of the
first six states above. Without a preceding push, use
``AppStoreReleaseService/submitForReview(bundleID:automaticRelease:phasedRelease:build:resolveVersionString:)``.

```swift
guard let versionID = pushed.appStoreVersionID else { return }
let submitted = try await service.submitForReview(
    bundleID: "com.example.app",
    appStoreVersionID: versionID,
    automaticRelease: true,
    phasedRelease: false,
    build: .attach(buildID: buildID)
)
print(submitted.reviewSubmissionID)
let status = try await AppStoreSubmissionService(client: client).status(bundleID: "com.example.app")
print(status)
```

Name the build to submit. ``AppStoreReleaseService/BuildSelection/attach(buildID:)`` attaches a
processed build first, and ``AppStoreReleaseService/BuildSelection/alreadyAttached`` submits the one
the version has, which can be an earlier upload. A phased release is independent of the release type:
without `automaticRelease` it starts once someone releases the approved version by hand.

Submission changes review state and release settings. Ensure the version has the
required metadata before calling it. Use
``AppStoreSubmissionService`` to inspect version and submission outcomes after
the call.
