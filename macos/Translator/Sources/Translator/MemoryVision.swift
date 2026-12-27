import CoreImage
import Foundation
import TranslatorCore
import Vision

enum MemoryVision {
    static func objects(in picture: MemoryPicture) throws -> [MemoryPicture] {
        let image = try MemoryRenderer.image(picture.data)
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        guard let mask = request.results?.first else { return [] }
        let context = CIContext()
        let input = CIImage(cgImage: image)
        let clear = CIImage(color: .clear).cropped(to: input.extent)
        var choices: [MemoryPicture] = []
        for id in mask.allInstances.prefix(8) {
            try Task.checkCancellation()
            let pixels = try mask.generateScaledMaskForImage(forInstances: [id], from: handler)
            let blend = input.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: CIImage(cvPixelBuffer: pixels)
            ])
            guard let output = context.createCGImage(blend, from: input.extent) else { continue }
            let data = try MemoryRenderer.encode(output)
            choices.append(MemoryPicture(title: "Object \(id)", data: data, source: picture.source))
        }
        return choices
    }
}
