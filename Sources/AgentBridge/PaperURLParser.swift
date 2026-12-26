import Foundation

public enum PaperDeepLink: Sendable, Equatable {
    case page(Int)

    /// Parses `paper://page/<1-based-int>` and `paper://page?n=<1-based-int>` (or `?page=<1-based-int>`)
    /// into a strongly-typed deep link carrying a positive 1-based page number.
    public static func parse(_ url: URL) -> PaperDeepLink? {
        guard url.scheme?.lowercased() == "paper" else {
            return nil
        }

        let host = url.host?.lowercased() ?? ""
        guard host == "page" else {
            return nil
        }

        let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !trimmedPath.isEmpty {
            let segments = trimmedPath.split(separator: "/")
            guard segments.count == 1, let pageNumber = Int(segments[0]), pageNumber >= 1 else {
                return nil
            }
            return .page(pageNumber)
        }

        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let queryItems = components.queryItems,
            let raw = queryItems.first(where: { $0.name == "n" || $0.name == "page" })?.value
        {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let pageNumber = Int(cleaned), pageNumber >= 1 {
                return .page(pageNumber)
            }
        }

        return nil
    }
}

public enum PaperURLParser {
    public static func parse(_ url: URL) -> PaperDeepLink? {
        PaperDeepLink.parse(url)
    }
}
