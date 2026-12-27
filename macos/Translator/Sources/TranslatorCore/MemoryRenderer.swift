import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The preview and full-size export use the same normalized positions and draw order.
public enum MemoryRenderer {
    public static let maxSide = 1600
    public static let aspect: CGFloat = 4 / 3

    public static func image(_ data: Data, side: Int = maxSide) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: side
              ] as CFDictionary) else { throw AnkiImageAttachment.Failure.invalid }
        return image
    }

    public static func encode(_ image: CGImage, jpeg: Bool = false) throws -> Data {
        let data = NSMutableData()
        let type = jpeg ? UTType.jpeg : UTType.png
        guard let writer = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw AnkiImageAttachment.Failure.invalid }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw AnkiImageAttachment.Failure.invalid }
        guard data.length <= AnkiImageAttachment.maxBytes else { throw AnkiImageAttachment.Failure.tooLarge }
        return data as Data
    }

    public static func draw(_ scene: MemoryScene, images: [UUID: CGImage], in context: CGContext, size: CGSize,
                            flipped: Bool = false) {
        context.saveGState()
        context.clip(to: CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        for layer in scene.visible {
            guard var image = images[layer.appearance.id] else { continue }
            let pose = layer.pose
            if pose.crop > 0 {
                let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let inset = min(0.44, pose.crop)
                if let cropped = image.cropping(to: rect.insetBy(dx: rect.width * inset, dy: rect.height * inset)) {
                    image = cropped
                }
            }
            let isBackground = layer.id == scene.place?.id
            let horizontal = size.width / CGFloat(image.width)
            let vertical = size.height / CGFloat(image.height)
            let factor = (isBackground ? max(horizontal, vertical) : min(horizontal, vertical)) * pose.scale
            let width = CGFloat(image.width) * factor
            let height = CGFloat(image.height) * factor
            context.saveGState()
            context.translateBy(x: size.width * pose.x, y: size.height * (1 - pose.y))
            context.rotate(by: -pose.angle * .pi / 180)
            if pose.mirrored { context.scaleBy(x: -1, y: 1) }
            if pose.shadow {
                // The SwiftUI canvas has a flipped device coordinate system.
                context.setShadow(offset: CGSize(width: 0, height: size.height * (flipped ? 0.012 : -0.012)), blur: size.height * 0.02,
                                  color: CGColor(gray: 0, alpha: 0.45))
            }
            context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
            context.restoreGState()
        }
        context.restoreGState()
    }

    public static func render(_ scene: MemoryScene) throws -> Data? {
        guard !scene.visible.isEmpty else { return nil }
        let width = maxSide, height = Int(CGFloat(width) / aspect)
        var images: [UUID: CGImage] = [:]
        for layer in scene.visible { images[layer.appearance.id] = try image(layer.appearance.data) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw AnkiImageAttachment.Failure.invalid }
        draw(scene, images: images, in: context, size: CGSize(width: width, height: height))
        guard let output = context.makeImage() else { throw AnkiImageAttachment.Failure.invalid }
        return try encode(output, jpeg: scene.visible.first?.id == scene.place?.id)
    }
}
