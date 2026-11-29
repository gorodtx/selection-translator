import AppKit
import TranslatorCore

@MainActor
enum AnkiImageSearch {
    // Downloads is shared. The latest search owns any download that arrives there.
    private static var activeSearch: UUID?

    private enum Failure: LocalizedError {
        case noWord, browser, downloads, superseded, timeout

        var errorDescription: String? {
            switch self {
            case .noWord: return "There’s no word to search for."
            case .browser: return "Google Images couldn’t open in your browser."
            case .downloads: return "Downloads couldn’t be read. Choose the image file or paste it instead."
            case .superseded: return "Another Add to Anki window started an image search."
            case .timeout: return "No new image was found in Downloads. Choose the file or search again."
            }
        }
    }

    static func start(word: String, waiting: () -> Void,
                      rejected: (AnkiImageAttachment.Failure) -> Void) async throws -> AnkiImageAttachment {
        let query = word.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !query.isEmpty else { throw Failure.noWord }
        var search = URLComponents()
        search.scheme = "https"
        search.host = "www.google.com"
        search.path = "/search"
        search.queryItems = [URLQueryItem(name: "tbm", value: "isch"), URLQueryItem(name: "q", value: query)]
        // Google treats an unescaped + as a space in form-style query parameters.
        search.percentEncodedQuery = search.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = search.url else { throw Failure.browser }

        let token = UUID()
        activeSearch = token
        defer { if activeSearch == token { activeSearch = nil } }
        let directory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let baseline = await Task.detached(priority: .utility) {
            directory.flatMap { try? AnkiDownloadSnapshot(directory: $0) }
        }.value
        try check(token)
        guard NSWorkspace.shared.open(url) else { throw Failure.browser }
        guard let directory, let baseline else { throw Failure.downloads }
        waiting()

        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        var previous = baseline
        var rejectedFiles: Set<AnkiDownloadSnapshot.Candidate> = []
        var lastRejection: AnkiImageAttachment.Failure?
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(1))
            try check(token)
            let snapshot: AnkiDownloadSnapshot
            do {
                snapshot = try await Task.detached(priority: .utility) {
                    try AnkiDownloadSnapshot(directory: directory)
                }.value
            } catch {
                throw Failure.downloads
            }
            try check(token)
            let candidates = snapshot.newSettledFiles(since: baseline, previous: previous)
            previous = snapshot
            for candidate in candidates where !rejectedFiles.contains(candidate) {
                let result = await Task.detached(priority: .utility) {
                    Result { try AnkiImageAttachment(file: candidate.url) }
                }.value
                try check(token)
                switch result {
                case let .success(image):
                    return image
                case let .failure(error):
                    let failure = error as? AnkiImageAttachment.Failure ?? .inaccessible
                    rejectedFiles.insert(candidate)
                    lastRejection = failure
                    rejected(failure)
                }
            }
        }
        if let lastRejection { throw lastRejection }
        throw Failure.timeout
    }

    private static func check(_ token: UUID) throws {
        try Task.checkCancellation()
        guard activeSearch == token else { throw Failure.superseded }
    }
}
