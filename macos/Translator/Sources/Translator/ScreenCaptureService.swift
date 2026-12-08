import AppKit
import ScreenCaptureKit
import TranslatorCore
import Vision

@MainActor
enum ScreenCapturePermission {
    enum NextStep: Equatable {
        case none
        case openSettings
        case retryCapture
    }

    static func advance(
        defaults: UserDefaults, build: String = PermissionPrompt.currentBuild,
        confirm: (Bool) -> Bool, requestAccess: () -> Bool
    ) -> NextStep {
        let prompt = PermissionPrompt.screenCapture
        let alreadyRequested = prompt.wasRequested(in: defaults, build: build)
        guard confirm(alreadyRequested) else { return .none }
        if alreadyRequested { return .openSettings }
        prompt.record(in: defaults, build: build)
        return requestAccess() ? .retryCapture : .none
    }

    static func alert(alreadyRequested: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Translate from the screen"
        let use = "When you press the shortcut, Translator takes one screenshot of the display under your pointer. "
            + "It reads the text on your Mac and keeps the image in memory until you exit. Only the image is captured."
        let next = alreadyRequested
            ? "Allow Translator under Screen & System Audio Recording. If it’s already enabled, remove the old entry and add Translator again. Reopen Translator if macOS asks."
            : "macOS calls this permission Screen & System Audio Recording."
        alert.informativeText = "\(use)\n\n\(next)"
        alert.addButton(withTitle: alreadyRequested ? "Open System Settings" : "Continue")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1B}"
        return alert
    }
}

struct ScreenCaptureFrame {
    let displayID: UInt32
    let displayFrame: CGRect
    let backingScale: CGFloat?
    let image: CGImage

    init(displayID: UInt32, displayFrame: CGRect, backingScale: CGFloat? = nil, image: CGImage) {
        self.displayID = displayID
        self.displayFrame = displayFrame
        self.backingScale = backingScale
        self.image = image
    }
}

/// A request is configured and read only on the OCR worker. The cancellation
/// handler can only invoke Vision's cancellation entry point on that request.
private struct VisionRequestCancellation: @unchecked Sendable {
    private let request: VNRequest

    init(_ request: VNRequest) { self.request = request }

    func cancel() { request.cancel() }
}

enum ScreenCaptureFailure: LocalizedError {
    case permissionDenied
    case displayUnavailable
    case captureFailed
    case recognitionFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Allow screen recording for Translator in System Settings to capture text."
        case .displayUnavailable:
            "The selected display is no longer available."
        case .captureFailed:
            "Translator couldn’t capture the selected display."
        case .recognitionFailed:
            "Translator couldn’t recognize text in this capture."
        }
    }
}

@MainActor
enum ScreenCaptureService {
    static func freeze(at point: CGPoint) async throws -> ScreenCaptureFrame {
        try Task.checkCancellation()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }),
              let displayID = displayID(of: screen)
        else { throw ScreenCaptureFailure.displayUnavailable }
        let displayFrame = screen.frame
        let backingScale = screen.backingScaleFactor

        // The coordinator owns all permission UI. Preflight does not request access.
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureFailure.permissionDenied
        }

        do {
            let content = try await SCShareableContent.current
            try Task.checkCancellation()
            guard displayIsCurrent(displayID, frame: displayFrame, backingScale: backingScale),
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenCaptureFailure.displayUnavailable
            }

            let processID = ProcessInfo.processInfo.processIdentifier
            let translator = content.applications.filter { $0.processID == processID }
            let filter = SCContentFilter(
                display: display, excludingApplications: translator, exceptingWindows: []
            )
            let scale = CGFloat(filter.pointPixelScale)
            guard let width = Int(exactly: (filter.contentRect.width * scale).rounded()), width > 0,
                  let height = Int(exactly: (filter.contentRect.height * scale).rounded()), height > 0
            else { throw ScreenCaptureFailure.displayUnavailable }
            let configuration = SCStreamConfiguration()
            configuration.width = width
            configuration.height = height
            configuration.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: configuration
            )
            try Task.checkCancellation()
            guard displayIsCurrent(displayID, frame: displayFrame, backingScale: backingScale) else {
                throw ScreenCaptureFailure.displayUnavailable
            }
            return ScreenCaptureFrame(displayID: displayID, displayFrame: displayFrame, backingScale: backingScale,
                                      image: image)
        } catch {
            try Task.checkCancellation()
            if error is ScreenCaptureFailure || error is CancellationError { throw error }
            let code = (error as? SCStreamError)?.code
            if code == .userStopped { throw CancellationError() }
            if code == .userDeclined || !CGPreflightScreenCaptureAccess() {
                throw ScreenCaptureFailure.permissionDenied
            }
            if code == .noDisplayList || code == .noCaptureSource
                || !displayIsCurrent(displayID, frame: displayFrame, backingScale: backingScale) {
                throw ScreenCaptureFailure.displayUnavailable
            }
            throw ScreenCaptureFailure.captureFailed
        }
    }

    private static func displayID(of screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func displayIsCurrent(_ id: UInt32, frame: CGRect, backingScale: CGFloat?) -> Bool {
        NSScreen.screens.contains { screen in
            displayID(of: screen) == id && screen.frame == frame
                && (backingScale == nil || screen.backingScaleFactor == backingScale)
        }
    }

    static func recognize(_ frame: ScreenCaptureFrame) async throws -> ScreenCaptureText {
        let text = try await recognizeImage(frame.image)
        try Task.checkCancellation()
        return text
    }

    @concurrent
    private static func recognizeImage(_ image: CGImage) async throws -> ScreenCaptureText {
        try Task.checkCancellation()
        // Use the Vision request that lets us cancel its work and drain the
        // image handler together. The async convenience API can keep the input
        // alive after it has already reported cancellation.
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        // The two Vision APIs have different defaults for minimum text size.
        request.minimumTextHeight = RecognizeTextRequest().minimumTextHeightFraction
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        let cancellation = VisionRequestCancellation(request)

        let observations: [RecognizedTextObservation]
        do {
            observations = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try autoreleasepool {
                    try VNImageRequestHandler(cgImage: image).perform([request])
                    try Task.checkCancellation()
                    return (request.results ?? []).map(RecognizedTextObservation.init)
                }
            } onCancel: { cancellation.cancel() }
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            throw ScreenCaptureFailure.recognitionFailed
        }
        try Task.checkCancellation()

        let observationBounds = observations.map { $0.boundingBox.verticallyFlipped().cgRect }
        let lines = try ScreenCaptureOCRLayout.rows(for: observationBounds)

        // Keep internal apostrophes and hyphens, and retain every recognized script
        // and standalone symbol for range selection. TranslatorCore decides clickability.
        let tokenPattern = #/[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:['‘’ʼ＇\-‐‑][\p{L}\p{N}][\p{L}\p{M}\p{N}]*)*|\S/#
        let imageBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        var tokens: [ScreenCaptureText.Token] = []
        for (lineIndex, line) in lines.enumerated() {
            try Task.checkCancellation()
            let rightToLeft = line.allSatisfy { observations[$0].textDirection == .rightToLeft }
            let ordered = line.sorted {
                let lhs = observationBounds[$0]
                let rhs = observationBounds[$1]
                return rightToLeft ? lhs.maxX > rhs.maxX : lhs.minX < rhs.minX
            }
            for fragment in ordered {
                guard let candidate = observations[fragment].topCandidates(1).first else { continue }
                let text = candidate.string
                for match in text.matches(of: tokenPattern) {
                    guard let box = candidate.boundingBox(for: match.range)?.boundingBox else { continue }
                    let bounds = box.verticallyFlipped().cgRect.intersection(imageBounds)
                    guard !bounds.isEmpty else { continue }
                    tokens.append(.init(text: String(match.output), bounds: bounds, line: lineIndex))
                }
            }
        }
        try Task.checkCancellation()
        return ScreenCaptureText(tokens: tokens)
    }
}
