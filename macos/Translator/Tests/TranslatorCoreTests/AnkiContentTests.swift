import Foundation
import ImageIO
import Testing
import TranslatorCore
import UniformTypeIdentifiers

@Suite struct AnkiDraftValuesTests {
    @Test func manualValuesAreCheckedAndSurviveRefreshingTheSameLookup() {
        var values = AnkiDraftValues()
        values.load(["first", "second"])
        values.setIncluded("first", false)
        let added = values.add("  manual \n value  ")
        #expect(added)
        #expect(values.selection == ["second", "manual value"])

        values.load(["first", "revised"])
        #expect(values.items == ["first", "revised", "manual value"])
        #expect(values.selection == ["revised", "manual value"])
        values.setIncluded("manual value", false)
        #expect(values.selection == ["revised"])
        let rechecked = values.add("manual value")
        #expect(rechecked)
        #expect(values.selection == ["revised", "manual value"])
    }

    @Test func descriptionBelongsToItsExample() {
        var examples = AnkiDraftValues()
        let addedDescriptionAlone = examples.add("  \n ", description: "description alone")
        let addedWithDescription = examples.add("The weather is nice.", description: " My own usage note. ")
        let addedWithoutDescription = examples.add("One more example.")
        #expect(!addedDescriptionAlone)
        #expect(addedWithDescription)
        #expect(addedWithoutDescription)
        #expect(examples.selection == ["The weather is nice. — My own usage note.", "One more example."])
    }
}

@Suite struct AnkiImageAttachmentTests {
    @Test func stagedImageKeepsValidatedBytesAfterOriginalChanges() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("source.png")
        let valid = try image(.png)
        try valid.write(to: file)
        let image = try AnkiImageAttachment(file: file)
        try Data("changed".utf8).write(to: file)
        var staged: AnkiStagedImage? = try image.stageForUpload(in: directory)
        let stagedURL = try #require(staged?.file)
        #expect(image.name == "source.png")
        #expect(stagedURL.pathExtension == "png")
        #expect(try Data(contentsOf: stagedURL) == valid)
        #expect(try Data(contentsOf: file) != valid)
        staged = nil
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }

    @Test func pastedTIFFIsStagedAsSupportedPNG() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pasted = try AnkiImageAttachment(data: image(.tiff))
        let staged = try pasted.stageForUpload(in: directory)
        defer { withExtendedLifetime(staged) {} }
        let source = try #require(CGImageSourceCreateWithURL(staged.file as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
        #expect(staged.file.pathExtension == "png")
    }

    @Test func badBytesAndExcessSizeAreRejectedBeforeUpload() {
        #expect(throws: AnkiImageAttachment.Failure.invalid) {
            _ = try AnkiImageAttachment(data: Data("not an image".utf8))
        }
        #expect(throws: AnkiImageAttachment.Failure.tooLarge) {
            _ = try AnkiImageAttachment(data: Data(count: AnkiImageAttachment.maxBytes + 1))
        }
    }

    @Test func downloadMustBeNewOrReplacedAndStable() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let previousImage = directory.appendingPathComponent("old.png")
        let newImage = directory.appendingPathComponent("new.png")
        let partial = directory.appendingPathComponent("new.png.crdownload")
        let valid = try image(.png)
        try valid.write(to: previousImage)
        let baseline = try AnkiDownloadSnapshot(directory: directory)
        try Data(valid.prefix(20)).write(to: partial)
        let downloading = try AnkiDownloadSnapshot(directory: directory)
        #expect(downloading.newSettledFiles(since: baseline, previous: downloading).isEmpty)
        try valid.write(to: partial)
        try FileManager.default.moveItem(at: partial, to: newImage)

        let appeared = try AnkiDownloadSnapshot(directory: directory)
        #expect(appeared.newSettledFiles(since: baseline, previous: downloading).isEmpty)
        let settled = try AnkiDownloadSnapshot(directory: directory)
        let available = settled.newSettledFiles(since: baseline, previous: appeared)
        #expect(available.map(\.url.lastPathComponent) == [newImage.lastPathComponent])
        #expect(try AnkiImageAttachment(file: newImage).name == "new.png")

        try Data(valid.prefix(24)).write(to: previousImage, options: .atomic)
        let replaced = try AnkiDownloadSnapshot(directory: directory)
        #expect(replaced.newSettledFiles(since: baseline, previous: settled).map(\.url.lastPathComponent) == ["new.png"])
        let settledReplacement = replaced.newSettledFiles(since: baseline, previous: replaced)
        #expect(Set(settledReplacement.map(\.url.lastPathComponent)) == ["old.png", "new.png"])
    }

    private func image(_ type: UTType) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let pixels = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, pixels, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
