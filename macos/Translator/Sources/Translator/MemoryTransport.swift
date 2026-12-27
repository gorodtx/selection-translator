import Foundation
import TranslatorCore

/// Search and media must not queue behind an Anki operation or a different window.
/// Closing this socket cancels the backend handler without touching other consumers.
enum MemoryTransport {
    private struct Chunk: Decodable {
        let data: Data
        let mime: String
        let more: Bool
    }

    private static func withConnection<T>(_ work: (IPCClient) async throws -> T) async throws -> T {
        let client = IPCClient(socketPath: IPCClient.defaultSocketPath(), windowSession: true, requestTimeout: 12)
        defer { client.stop() }
        return try await withTaskCancellationHandler {
            client.start()
            for _ in 0..<120 {
                try Task.checkCancellation()
                if client.isConnected { return try await work(client) }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw IPCError(code: "disconnected", message: "The image service isn’t connected.")
        } onCancel: { client.stop() }
    }

    static func suggest(word: String, meaning: String, pos: String) async throws -> MemorySuggestions {
        try await withConnection { client in
            try await client.send(IPCMethod.associationsSuggest, params: [
                "word": word, "meaning": meaning, "pos": pos
            ], as: MemorySuggestions.self)
        }
    }

    static func search(_ query: String, place: Bool, page: Int) async throws -> MemoryPage {
        try await withConnection { client in
            try await client.send(IPCMethod.associationsImages, params: [
                "query": query, "kind": place ? "place" : "object", "page": page
            ], as: MemoryPage.self)
        }
    }

    static func media(_ source: MemorySource, thumbnail: Bool) async throws -> Data {
        try await withConnection { client in
            var data = Data()
            var mime: String?
            while true {
                try Task.checkCancellation()
                let result = try await client.send(IPCMethod.associationsMedia, params: [
                    "media_id": source.id, "thumbnail": thumbnail, "offset": data.count
                ], as: Chunk.self)
                guard !result.data.isEmpty, result.mime == mime || mime == nil,
                      ["image/png", "image/jpeg"].contains(result.mime),
                      data.count + result.data.count <= AnkiImageAttachment.maxBytes
                else { throw AnkiImageAttachment.Failure.invalid }
                data.append(result.data)
                mime = result.mime
                if !result.more { return data }
            }
        }
    }
}
