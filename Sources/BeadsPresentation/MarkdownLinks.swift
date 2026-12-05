import Foundation

/// Policy for clickable links rendered from untrusted bead prose (descriptions and notes).
public enum MarkdownLinks {
    public static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https":
            return url.host?.isEmpty == false
        case "mailto":
            let recipient = url.absoluteString.dropFirst("mailto:".count)
            return !recipient.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }
}
