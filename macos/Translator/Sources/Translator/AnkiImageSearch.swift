import AppKit
import TranslatorCore

enum ImageSearchProvider: String, CaseIterable {
    case google = "Google Images", yandex = "Yandex Images", bing = "Bing Images"

    func url(query: String) -> URL? {
        var url = URLComponents()
        url.scheme = "https"
        switch self {
        case .google:
            url.host = "www.google.com"
            url.path = "/search"
            url.queryItems = [URLQueryItem(name: "tbm", value: "isch"), URLQueryItem(name: "q", value: query)]
        case .yandex:
            url.host = "yandex.com"
            url.path = "/images/search"
            url.queryItems = [URLQueryItem(name: "text", value: query)]
        case .bing:
            url.host = "www.bing.com"
            url.path = "/images/search"
            url.queryItems = [URLQueryItem(name: "q", value: query)]
        }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url
    }
}

@MainActor
enum AnkiImageSearch {
    static func start(provider: ImageSearchProvider, query: String, waiting: () -> Void,
                      offer: (AnkiImageAttachment) -> Void) async throws {
        guard !query.isEmpty, let url = provider.url(query: query) else { throw AnkiImageAttachment.Failure.invalid }
        let directory = AppDefaults.isIsolated
            ? ProcessInfo.processInfo.environment["TRANSLATOR_MEMORY_DOWNLOADS"].map { URL(fileURLWithPath: $0) }
            : FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let baseline = await Task.detached(priority: .utility) {
            directory.flatMap { try? AnkiDownloadSnapshot(directory: $0) }
        }.value
        try Task.checkCancellation()
        if !AppDefaults.isIsolated && !NSWorkspace.shared.open(url) { throw AnkiImageAttachment.Failure.inaccessible }
        guard let directory, let baseline else { throw AnkiImageAttachment.Failure.inaccessible }
        waiting()
        var previous = baseline
        var seen = Set<AnkiDownloadSnapshot.Candidate>()
        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(1))
            let snapshot = try await Task.detached(priority: .utility) {
                try AnkiDownloadSnapshot(directory: directory)
            }.value
            try Task.checkCancellation()
            let candidates = snapshot.newSettledFiles(since: baseline, previous: previous)
            previous = snapshot
            for candidate in candidates where seen.insert(candidate).inserted {
                let image = await Task.detached(priority: .utility) {
                    try? AnkiImageAttachment(file: candidate.url)
                }.value
                try Task.checkCancellation()
                if let image { offer(image) }
            }
        }
    }
}
