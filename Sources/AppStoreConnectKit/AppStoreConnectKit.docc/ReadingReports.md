# Read analytics and sales reports

Retrieve tabular reporting data and handle reports that are not yet available.

## Overview

Analytics follows a request, report, instance, and downloadable segment. The
convenience API chooses the newest matching instance and reads its first segment:

```swift
let analytics = try await client.latestAnalyticsReport(
    appID: "1234567890", category: "APP_USAGE", maxRows: 100
)
if let analytics {
    print(analytics.table)
}
```

A `nil` result means there is no active request, matching report, or available
data. It does not mean the app had zero activity. Creating an analytics report
request is a separate write operation. For complete multi-segment data, use
`analyticsReportSegments` and download each segment; the convenience method reads
only the first one, with rows capped by `maxRows`.

Reading analytics needs a key with the **Admin**, **Finance**, or **Sales and
Reports** role, and creating a report request needs **Admin**. A key that reads apps,
builds, TestFlight, and Xcode Cloud without one of those roles receives `403`; the
thrown ``ASCError`` names the roles in its message (see ``ASCError/addingHint(_:)``).

### Sales and trends

```swift
let sales = try await client.salesReport(
    vendorNumber: "YOUR_VENDOR_NUMBER", reportDate: "2026-10-01", maxRows: 100
)
if let sales {
    print(sales)
}
```

The vendor number comes from App Store Connect's financial reporting settings;
the API cannot discover it. Sales reports need a Team key with the **Finance** or
**Sales and Reports** role, so a key that reads CI builds can still receive `403`
here; Individual keys cannot read them at all. Sales reports return `nil` for
Apple's `404` response, including dates with no report or data that has not been
processed yet, and for an empty body. The client asks for `application/a-gzip`, the
media type Apple serves these reports under.

### Finance reports

```swift
let proceeds = try await client.financeReport(
    vendorNumber: "YOUR_VENDOR_NUMBER", reportDate: "2026-09", reportType: "FINANCIAL"
)
```

`reportDate` is an Apple fiscal month, which does not line up with the calendar
month, and a month's report appears only after it closes, so the current month
returns `nil`. Leave `regionCode` out to get every region in one report: the client
sends `ZZ` for `FINANCIAL` and `Z1` for `FINANCE_DETAIL`, which rejects `ZZ`. The
key needs to be a Team key with the **Finance** role; a Sales and Reports key cannot
read finance reports.

``ReportTable`` parses the downloaded text. Analytics segments use comma-separated
data, while sales and finance reports use tab-separated data; gzip payloads are inflated before
parsing. Row limits keep responses manageable and should be raised when the
caller needs more data.
