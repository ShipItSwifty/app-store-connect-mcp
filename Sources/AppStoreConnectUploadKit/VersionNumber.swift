#if os(macOS)
/// A version or build number compared by value.
///
/// App Store Connect drops leading zeros (`2026.01.05` is listed as `2026.1.5`) and treats `2.1` and
/// `2.1.0` as one version, listed the way it was first uploaded. Nothing else is equal: `2.1` is
/// neither `2.10` nor `21`.
struct VersionNumber: Equatable {
    /// Kept as text, so a long build number cannot overflow.
    private let components: [Substring]

    init(_ text: String) {
        var components = text.split(separator: ".", omittingEmptySubsequences: false).map { component in
            guard !component.isEmpty, component.allSatisfy({ $0.isASCII && $0.isNumber }) else { return component }
            let significant = component.drop { $0 == "0" }
            return significant.isEmpty ? "0" : significant
        }
        while components.count > 1, components.last == "0" { components.removeLast() }
        self.components = components
    }
}
#endif
