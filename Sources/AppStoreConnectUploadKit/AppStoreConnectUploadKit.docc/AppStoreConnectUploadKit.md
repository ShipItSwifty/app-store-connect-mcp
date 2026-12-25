# ``AppStoreConnectUploadKit``

Upload signed IPA files to App Store Connect on macOS and resolve their build IDs.

## Overview

Add `.product(name: "AppStoreConnectUploadKit", package: "app-store-connect-mcp")`
alongside the core library in your target. This library requires macOS 26 or later,
Swift 6.3 or later, and an Xcode installation providing `xcrun altool`. It also
runs the system's `unzip` and `plutil`. Supply an exported, signed IPA and API credentials permitted to upload
the app's builds.

```swift
import AppStoreConnectKit
import AppStoreConnectUploadKit
import Foundation
import SwiftyShell

let credentials = ASCCredentials(keyID: "KEY_ID", issuerID: "ISSUER_ID", privateKeyPEM: pem)
let client = AppStoreConnectClient(credentials: credentials)
let service = IPAUploadService(client: client)
let result = try await service.uploadIPA(
    at: URL(fileURLWithPath: "/path/to/App.ipa"),
    bundleID: "com.example.app",
    credentials: credentials,
    shell: ShellContext()
)
print(result.buildID as Any)
```

The shell argument uses SwiftyShell. If your code imports it directly, also declare
SwiftyShell as a direct package dependency and add its library product to your target.

### Private key lifecycle

`altool` reads the signing key from a file. For each upload the service writes
`AuthKey_<KEY_ID>.p8` to a new temporary directory, using a 0700 directory and a 0600
file, and passes the directory to `altool` in `API_PRIVATE_KEYS_DIR`. It deletes the
directory when `altool` exits, also on failure or task cancellation, and before it waits
for the build. It does not read or write `~/.appstoreconnect/private_keys`.

A process that is killed, or that ends on a signal it does not handle, cannot delete its
copy. A later upload deletes such copies from its temporary directory once they are a minute
old, and leaves those a running upload holds a lock on. The shell's `TMPDIR` environment value sets the temporary
directory when supplied.

Version 0.7.0 and earlier staged the key at
`~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8`. If one of their uploads was
interrupted, delete that file yourself unless you put it there.

### Build visibility

Before the upload, the service looks up the app and reads the version and build
number of the IPA's main bundle, so a failure there uploads nothing. Afterwards it
polls for that build in App Store Connect, treating numbers that differ only by
leading zeros or a trailing `.0` as equal. A dropped connection, a rate limit or a
server error uses up an attempt without ending the wait. Defaults are ten attempts with fifteen seconds
between attempts. Configure these through ``IPAUploadService/init(client:pollMaxAttempts:pollDelaySeconds:)``.
A returned build ID indicates API visibility, not completed processing or
TestFlight availability.

A failure after the upload throws `ASCUploadedBuildError` from `AppStoreConnectKit`. The
build is in App Store Connect: look for it there and do not upload it again. Pass `resolveBuildID: false` when you only
need the upload step; the returned app and build IDs are then nil.

## Topics

### Upload orchestration

- ``IPAUploadService``
- ``IPAUploadService/Result``
