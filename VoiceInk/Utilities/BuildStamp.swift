import Foundation

/// Optional per-build marker (Info.plist `VoiceInkBuildStamp` = `$(BUILD_STAMP)`), so local builds
/// of the same version can be told apart. Empty by default (release builds are unchanged).
enum BuildStamp {
    static var current: String? {
        normalize(Bundle.main.object(forInfoDictionaryKey: "VoiceInkBuildStamp") as? String)
    }

    /// nil for a missing, blank, or unexpanded (`$(BUILD_STAMP)`) value.
    static func normalize(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty, !trimmed.hasPrefix("$(")
        else { return nil }
        return trimmed
    }

    /// `version` with ` (stamp)` appended when stamped, unchanged otherwise.
    static func decorate(_ version: String, stamp: String?) -> String {
        guard let stamp = normalize(stamp) else { return version }
        return "\(version) (\(stamp))"
    }
}
