import Foundation

/// External library connector for Zotero 7+ Local HTTP API (`http://127.0.0.1:23119/api/users/0`).
/// Keeps Zotero's own `zotero.sqlite` completely untouched while syncing metadata, PDF attachment paths,
/// and Zotero notes into `PaperLibraryStore`.
public final class ZoteroLocalAPISource: PaperLibrarySource, @unchecked Sendable {
    public let sourceKind: PaperSourceKind = .zotero
    public let baseURL: URL
    private let session: URLSession

    public init(
        baseURL: URL = URL(string: "http://127.0.0.1:23119/api/users/0")!,
        timeoutInterval: TimeInterval = 5.0
    ) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutInterval
        config.timeoutIntervalForResource = max(15.0, timeoutInterval * 3)
        config.connectionProxyDictionary = [:]  // Never route localhost Zotero traffic through an HTTP proxy.
        self.session = URLSession(configuration: config)
    }

    public func isAvailable() async -> Bool {
        do {
            _ = try await fetchJSON(path: "items/top", query: ["limit": "1"])
            return true
        } catch {
            return false
        }
    }

    public func sync(into store: PaperLibraryStore, force: Bool = false) async throws -> LibrarySyncSummary {
        let probe = try await fetchJSON(path: "items/top", query: ["limit": "1"])
        let remoteVersion = probe.lastModifiedVersion
        let previousVersion = try store.lastSyncedVersion(for: .zotero)
        let currentStats = try store.stats()

        if !force,
            let previousVersion,
            remoteVersion > 0,
            remoteVersion == previousVersion,
            currentStats.paperCount > 0
        {
            return LibrarySyncSummary(
                sourceKind: .zotero,
                syncedPapers: 0,
                libraryVersion: remoteVersion,
                skippedUnchanged: true
            )
        }

        // Query Zotero's single-threaded local HTTP server sequentially to avoid saturating port 23119.
        let topItems = try await fetchAllPages(path: "items/top", extraQuery: [:])
        let attachments = try await fetchAllPages(path: "items", extraQuery: ["itemType": "attachment"])
        let notes = try await fetchAllPages(path: "items", extraQuery: ["itemType": "note"])
        let papers = Self.assemblePapers(topItems: topItems, attachments: attachments, notes: notes)

        try store.upsertPapers(papers)
        try store.updateSyncState(sourceKind: .zotero, version: remoteVersion)

        return LibrarySyncSummary(
            sourceKind: .zotero,
            syncedPapers: papers.count,
            libraryVersion: remoteVersion,
            skippedUnchanged: false
        )
    }

    /// Fetches Zotero's pre-indexed fulltext for an attachment when local MuPDF page chunks are not yet populated.
    public func fetchAttachmentFulltext(attachmentKey: String) async throws -> (content: String, totalPages: Int)? {
        let response = try await fetchJSON(path: "items/\(attachmentKey)/fulltext", query: [:])
        guard let dict = response.json as? [String: Any],
            let content = dict["content"] as? String
        else {
            return nil
        }
        let totalPages = (dict["totalPages"] as? Int) ?? (dict["indexedPages"] as? Int) ?? 0
        return (content, totalPages)
    }

    // MARK: - HTTP Fetch

    private struct APIResponse {
        let json: Any
        let lastModifiedVersion: Int
        let totalResults: Int
    }

    private func fetchAllPages(path: String, extraQuery: [String: String]) async throws -> [[String: Any]] {
        let pageSize = 100
        var start = 0
        var all: [[String: Any]] = []

        while true {
            var query = extraQuery
            query["limit"] = String(pageSize)
            query["start"] = String(start)
            let response = try await fetchJSON(path: path, query: query)
            guard let batch = response.json as? [[String: Any]] else {
                throw PaperLibraryError.invalidResponse("Expected JSON array from Zotero \(path)")
            }
            all.append(contentsOf: batch)
            start += batch.count
            if batch.count < pageSize || (response.totalResults > 0 && start >= response.totalResults) {
                break
            }
        }
        return all
    }

    private func fetchJSON(path: String, query: [String: String]) async throws -> APIResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else {
            throw PaperLibraryError.invalidResponse("Malformed Zotero URL for \(path)")
        }

        var request = URLRequest(url: url)
        request.setValue("3", forHTTPHeaderField: "Zotero-API-Version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PaperLibraryError.zoteroUnavailable(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw PaperLibraryError.invalidResponse("Non-HTTP response from Zotero")
        }
        if http.statusCode == 403 {
            throw PaperLibraryError.zoteroAPIDisabled
        }
        guard (200...299).contains(http.statusCode) else {
            throw PaperLibraryError.zoteroUnavailable("HTTP \(http.statusCode) on \(path)")
        }

        let json = try JSONSerialization.jsonObject(with: data)
        let version = Int(http.value(forHTTPHeaderField: "Last-Modified-Version") ?? "") ?? 0
        let total = Int(http.value(forHTTPHeaderField: "Total-Results") ?? "") ?? 0
        return APIResponse(json: json, lastModifiedVersion: version, totalResults: total)
    }

    // MARK: - Pure Assembly (Testable Without Network)

    public static func assemblePapers(
        topItems: [[String: Any]],
        attachments: [[String: Any]],
        notes: [[String: Any]]
    ) -> [LibraryPaper] {
        var topByKey: [String: [String: Any]] = [:]
        for item in topItems {
            if let key = item["key"] as? String {
                topByKey[key] = item
            }
        }

        var notesByParent: [String: [String]] = [:]
        for note in notes {
            guard let data = note["data"] as? [String: Any],
                let parentKey = data["parentItem"] as? String,
                let html = data["note"] as? String
            else { continue }
            let plain = stripHTML(html)
            if !plain.isEmpty {
                notesByParent[parentKey, default: []].append(plain)
            }
        }

        var pdfByParent: [String: (attachmentKey: String, path: String, filename: String, version: Int)] = [:]
        var standalonePDFs: [(attachmentKey: String, path: String, title: String, version: Int)] = []

        for att in attachments {
            guard let key = att["key"] as? String,
                let data = att["data"] as? [String: Any]
            else { continue }

            let contentType = (data["contentType"] as? String)?.lowercased() ?? ""
            let filename = (data["filename"] as? String) ?? ""
            let isPDF = contentType == "application/pdf" || filename.lowercased().hasSuffix(".pdf")
            guard isPDF else { continue }

            guard let resolvedPath = extractLocalFilePath(from: att, attachmentKey: key, filename: filename) else {
                continue
            }
            let version = (att["version"] as? Int) ?? 0
            if let parentKey = data["parentItem"] as? String, !parentKey.isEmpty {
                if pdfByParent[parentKey] == nil {
                    pdfByParent[parentKey] = (key, resolvedPath, filename, version)
                }
            } else {
                let title = (data["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                standalonePDFs.append((key, resolvedPath, title?.isEmpty == false ? title! : filename, version))
            }
        }

        let isoFormatter = ISO8601DateFormatter()
        var results: [LibraryPaper] = []
        results.reserveCapacity(pdfByParent.count + standalonePDFs.count)

        for (parentKey, pdfInfo) in pdfByParent {
            guard let parent = topByKey[parentKey],
                let data = parent["data"] as? [String: Any]
            else { continue }

            let title = ((data["title"] as? String) ?? pdfInfo.filename).trimmingCharacters(in: .whitespacesAndNewlines)
            let creators = (data["creators"] as? [[String: Any]]) ?? []
            let authors = creators.compactMap { creator -> String? in
                if let name = creator["name"] as? String, !name.isEmpty { return name }
                let first = (creator["firstName"] as? String) ?? ""
                let last = (creator["lastName"] as? String) ?? ""
                let joined = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
                return joined.isEmpty ? nil : joined
            }
            let rawDate = (data["date"] as? String) ?? ""
            let year = extractYear(from: rawDate)
            let venue = [
                data["publicationTitle"] as? String,
                data["conferenceName"] as? String,
                data["proceedingsTitle"] as? String,
                data["bookTitle"] as? String,
                data["repository"] as? String,
            ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }

            let doi = (data["DOI"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let abstractText = (data["abstractNote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tags = ((data["tags"] as? [[String: Any]]) ?? []).compactMap { $0["tag"] as? String }
            let combinedNotes = notesByParent[parentKey]?.joined(separator: "\n\n---\n\n")
            let dateMod = (data["dateModified"] as? String).flatMap { isoFormatter.date(from: $0) } ?? Date()
            let version = max((parent["version"] as? Int) ?? 0, pdfInfo.version)

            results.append(
                LibraryPaper(
                    id: "zotero:\(parentKey)",
                    sourceKind: .zotero,
                    sourceItemKey: parentKey,
                    sourceAttachmentKey: pdfInfo.attachmentKey,
                    pdfPath: pdfInfo.path,
                    resolvedPDFPath: LibraryPaper.canonicalPath(pdfInfo.path),
                    title: title.isEmpty ? pdfInfo.filename : title,
                    authors: authors,
                    year: year,
                    venue: venue,
                    doi: doi?.isEmpty == true ? nil : doi,
                    abstractText: abstractText?.isEmpty == true ? nil : abstractText,
                    tags: tags,
                    notes: combinedNotes,
                    sourceVersion: version,
                    updatedAt: dateMod
                )
            )
        }

        for standalone in standalonePDFs {
            results.append(
                LibraryPaper(
                    id: "zotero:\(standalone.attachmentKey)",
                    sourceKind: .zotero,
                    sourceItemKey: nil,
                    sourceAttachmentKey: standalone.attachmentKey,
                    pdfPath: standalone.path,
                    resolvedPDFPath: LibraryPaper.canonicalPath(standalone.path),
                    title: standalone.title,
                    sourceVersion: standalone.version
                )
            )
        }

        return results
    }

    private static func extractLocalFilePath(
        from attachment: [String: Any],
        attachmentKey: String,
        filename: String
    ) -> String? {
        if let links = attachment["links"] as? [String: Any],
            let enclosure = links["enclosure"] as? [String: Any],
            let href = enclosure["href"] as? String,
            href.hasPrefix("file://"),
            let url = URL(string: href)
        {
            return url.path
        }
        if let data = attachment["data"] as? [String: Any],
            let rawPath = data["path"] as? String,
            !rawPath.isEmpty
        {
            if rawPath.hasPrefix("/") {
                return rawPath
            }
            if rawPath.hasPrefix("storage:") {
                let rel = String(rawPath.dropFirst("storage:".count))
                return FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Zotero/storage/\(attachmentKey)/\(rel)").path
            }
        }
        if !filename.isEmpty {
            let candidate = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Zotero/storage/\(attachmentKey)/\(filename)").path
            if FileManager.default.fileExists(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func extractYear(from rawDate: String) -> String? {
        let pattern = #"(19|20)\d{2}"#
        guard let range = rawDate.range(of: pattern, options: .regularExpression) else { return nil }
        return String(rawDate[range])
    }

    private static func stripHTML(_ html: String) -> String {
        html
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"</p>|</div>|</li>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
