import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct AnkiImageAttachment: Sendable {
    public static let maxBytes = 5 * 1024 * 1024
    public static let formats: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .tiff]

    public let name: String
    private let data: Data
    public var imageData: Data { data }
    private let fileExtension: String

    public enum Failure: LocalizedError {
        case inaccessible, empty, tooLarge, tooManyPixels, invalid, unsupported, staging

        public var errorDescription: String? {
            switch self {
            case .inaccessible: return "The image file couldn’t be read."
            case .empty: return "The image file is empty."
            case .tooLarge: return "The image is over 5 MB."
            case .tooManyPixels: return "The image is over 25 megapixels."
            case .invalid: return "The image is damaged or hasn’t finished downloading."
            case .unsupported: return "This image format isn’t supported."
            case .staging: return "The image couldn’t be saved for Anki."
            }
        }
    }

    public init(file: URL) throws {
        let data: Data
        do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.inaccessible }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            data = try handle.read(upToCount: Self.maxBytes + 1) ?? Data()
        } catch {
            throw Failure.inaccessible
        }
        try self.init(data: data, name: file.lastPathComponent)
    }

    public init(data: Data, name: String? = nil) throws {
        guard !data.isEmpty else { throw Failure.empty }
        guard data.count <= Self.maxBytes else { throw Failure.tooLarge }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetStatus(source) == .statusComplete,
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier) else { throw Failure.invalid }
        guard Self.formats.contains(type) else { throw Failure.unsupported }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { throw Failure.invalid }
        guard width <= 25_000_000 / height else { throw Failure.tooManyPixels }
        let decode = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, decode) else { throw Failure.invalid }

        if type == .tiff || type == .heic {
            let png = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
            else { throw Failure.invalid }
            CGImageDestinationAddImage(writer, image, nil)
            guard CGImageDestinationFinalize(writer) else { throw Failure.invalid }
            guard png.length <= Self.maxBytes else { throw Failure.tooLarge }
            self.data = png as Data
            fileExtension = "png"
        } else {
            self.data = data
            fileExtension = type.preferredFilenameExtension ?? "png"
        }
        self.name = name ?? "Pasted image.\(fileExtension)"
    }

    public func stageForUpload(in parent: URL = FileManager.default.temporaryDirectory) throws -> AnkiStagedImage {
        let directory = parent.appendingPathComponent("translator-anki-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.staging
        }
        let url = directory.appendingPathComponent("image.\(fileExtension)", isDirectory: false)
        do {
            try data.write(to: url, options: .atomic)
            return AnkiStagedImage(name: name, file: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw Failure.staging
        }
    }
}

/// The form and any in-flight upload retain the same staged bytes. Closing the form
/// can release its reference while the backend is still reading the file.
public final class AnkiStagedImage: Sendable {
    public let name: String
    public let file: URL

    fileprivate init(name: String, file: URL) {
        self.name = name
        self.file = file
    }

    deinit {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
}

/// Compares Downloads with the pre-search contents and the preceding scan. A new
/// pathname or a changed file must settle before the form tries to decode it.
public struct AnkiDownloadSnapshot: Sendable {
    public struct Candidate: Hashable, Sendable {
        public let url: URL
        fileprivate let created: Date?
        fileprivate let modified: Date?
        fileprivate let bytes: Int
    }

    private let files: [URL: Candidate]

    public init(directory: URL) throws {
        let keys: Set<URLResourceKey> = [
            .creationDateKey, .contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
        ]
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                 options: .skipsHiddenFiles)
        var files: [URL: Candidate] = [:]
        for file in entries {
            guard let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image),
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let bytes = values.fileSize else { continue }
            files[file] = Candidate(url: file, created: values.creationDate,
                                    modified: values.contentModificationDate, bytes: bytes)
        }
        self.files = files
    }

    public func newSettledFiles(since baseline: Self, previous: Self) -> [Candidate] {
        files.values.filter { file in
            baseline.files[file.url] != file && previous.files[file.url] == file
        }
        .sorted { first, second in
            let firstDate = max(first.created ?? .distantPast, first.modified ?? .distantPast)
            let secondDate = max(second.created ?? .distantPast, second.modified ?? .distantPast)
            return firstDate == secondDate ? first.url.path < second.url.path : firstDate < secondDate
        }
    }
}
