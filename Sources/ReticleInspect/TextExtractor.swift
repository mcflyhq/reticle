import CoreGraphics
import Foundation
import os
import ReticleCore
@preconcurrency import Vision

public enum TextExtractionSource: String, Codable, Sendable, Equatable {
    case axSelectedText = "ax_selected_text"
    case visionOCR = "vision_ocr"
    case redactedSecureField = "redacted_secure_field"
    case none
}

public struct TextExtractionResult: Codable, Sendable, Equatable {
    public var quotedText: String?
    public var lineBounds: [RectF]
    public var source: TextExtractionSource

    public init(
        quotedText: String? = nil,
        lineBounds: [RectF] = [],
        source: TextExtractionSource = .none
    ) {
        self.quotedText = quotedText
        self.lineBounds = lineBounds
        self.source = source
    }
}

/// Selection and nearby labels can run together. Timed-out system calls keep
/// their worker slot until they actually return, bounding retained crops.
struct OCRRecognizer: Sendable {
    private let workers = [BoundedProbe<TextExtractionResult>(), BoundedProbe<TextExtractionResult>()]
    private let accurateReady = OSAllocatedUnfairLock(initialState: false)

    func recognize(
        timeoutSeconds: TimeInterval = 1.5,
        perform: @escaping @Sendable (VNRecognizeTextRequest) throws -> TextExtractionResult
    ) async -> TextExtractionResult {
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        for worker in workers {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard !Task.isCancelled, remaining > 0 else { break }
            let active = OSAllocatedUnfairLock(initialState: (cancelled: false, request: VNRecognizeTextRequest?.none))
            let response = await worker.run(timeoutSeconds: remaining) { finish in
                // A cold accurate model can block even fast requests. Once
                // loaded, prefer it for all scripts, including simple labels.
                let levels: [VNRequestTextRecognitionLevel] = accurateReady.withLock { ready in
                    ready ? [.accurate, .fast] : [.fast, .accurate]
                }
                for level in levels {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = level
                    request.usesLanguageCorrection = true
                    request.automaticallyDetectsLanguage = level == .accurate
                    let start = active.withLock { state in
                        guard !state.cancelled else { return false }
                        state.request = request
                        return true
                    }
                    guard start else { break }
                    let result = try? perform(request)
                    if level == .accurate {
                        accurateReady.withLock { $0 = result != nil }
                    }
                    if let result, level == .accurate || result.source == .visionOCR {
                        finish(result)
                        return
                    }
                }
                finish(TextExtractionResult())
            }
            if let response { return response }
            // Vision cancellation is best effort. Never make the caller
            // wait for cancel() or for the synchronous perform() to end.
            let request = active.withLock { state in
                state.cancelled = true
                return state.request
            }
            if let request {
                DispatchQueue.global(qos: .userInitiated).async { request.cancel() }
                break
            }
        }
        return TextExtractionResult()
    }
}

public enum TextExtractor {
    private static let recognizer = OCRRecognizer()

    public static func extract(
        in screenRect: RectF,
        frozenImage: SendableCGImage?,
        imageOriginPoints: CGPoint = .zero,
        displayScale: Double = 1.0,
        hitMeta: TargetElementMeta? = nil,
        axSelectedText: String? = nil,
        targetPID: Int32? = nil
    ) async -> TextExtractionResult {
        // 1. Enforce secure field redaction before reading any text or running OCR.
        if isSecureTarget(hitMeta) {
            return TextExtractionResult(
                quotedText: ReticleConstants.redactedSecureFieldValue,
                lineBounds: [],
                source: .redactedSecureField
            )
        }

        // 2. Check explicit or live AXSelectedText first.
        if let axSelectedText {
            let trimmed = axSelectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == ReticleConstants.redactedSecureFieldValue {
                return TextExtractionResult(
                    quotedText: ReticleConstants.redactedSecureFieldValue,
                    lineBounds: [],
                    source: .redactedSecureField
                )
            }
            if !trimmed.isEmpty {
                return TextExtractionResult(
                    quotedText: trimmed,
                    lineBounds: hitMeta.map { [$0.screenRect] } ?? [],
                    source: .axSelectedText
                )
            }
        }

        guard !Task.isCancelled else { return TextExtractionResult() }
        if let targetPID {
            let live = AXInspector.currentSelectedTextContext(pid: targetPID)
            if live.isSecure {
                return TextExtractionResult(
                    quotedText: ReticleConstants.redactedSecureFieldValue,
                    lineBounds: [],
                    source: .redactedSecureField
                )
            }
            if let liveText = live.text?.trimmingCharacters(in: .whitespacesAndNewlines), !liveText.isEmpty {
                let matchesTargetRegion: Bool
                if frozenImage == nil || screenRect.isEmpty {
                    matchesTargetRegion = true
                } else if let f = live.focusedFrame, !f.isEmpty {
                    let intersects = f.cgRect.insetBy(dx: -12.0, dy: -12.0).intersects(screenRect.cgRect)
                    let coversFocusedWidth = f.width <= 0 || screenRect.width >= f.width * 0.85
                    matchesTargetRegion = intersects && coversFocusedWidth
                } else {
                    matchesTargetRegion = false
                }
                if matchesTargetRegion {
                    return TextExtractionResult(
                        quotedText: liveText,
                        lineBounds: hitMeta.map { [$0.screenRect] } ?? [],
                        source: .axSelectedText
                    )
                }
            }
        }

        // 3. Fallback to on-device Vision OCR on the frozen CGImage crop.
        guard let frozenImage else {
            return TextExtractionResult(quotedText: nil, lineBounds: [], source: .none)
        }

        return await recognizeText(
            in: screenRect,
            image: frozenImage,
            imageOriginPoints: imageOriginPoints,
            displayScale: displayScale
        )
    }

    public static func recognizeText(
        in screenRect: RectF,
        image: SendableCGImage,
        imageOriginPoints: CGPoint = .zero,
        displayScale: Double = 1.0
    ) async -> TextExtractionResult {
        let imgW = image.width
        let imgH = image.height
        guard !Task.isCancelled, imgW > 0, imgH > 0 else {
            return TextExtractionResult()
        }

        let scale = max(1.0, displayScale)
        let imageBounds = CGRect(x: 0, y: 0, width: imgW, height: imgH)

        let cropRectPx: CGRect
        let filterRect: CGRect?
        if screenRect.isEmpty {
            cropRectPx = imageBounds
            filterRect = nil
        } else {
            let paddedScreen = screenRect.cgRect.insetBy(dx: -2.0, dy: -5.0)
            let rawPx = CGRect(
                x: (Double(paddedScreen.origin.x) - Double(imageOriginPoints.x)) * scale,
                y: (Double(paddedScreen.origin.y) - Double(imageOriginPoints.y)) * scale,
                width: Double(paddedScreen.size.width) * scale,
                height: Double(paddedScreen.size.height) * scale
            )
            let clamped = rawPx.intersection(imageBounds).integral
            guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else {
                return TextExtractionResult()
            }
            cropRectPx = clamped
            filterRect = screenRect.cgRect
        }

        guard let crop = detachedCrop(image.cgImage, to: cropRectPx) else {
            return TextExtractionResult()
        }

        return await recognizer.recognize { request in
            try performVisionOCR(
                request: request,
                croppedImage: crop.cgImage,
                cropOriginPx: cropRectPx.origin,
                imageOriginPoints: imageOriginPoints,
                scale: scale,
                filterScreenRect: filterRect
            )
        }
    }

    // A subimage shares its source provider. Copy just the selected pixels
    // so a timed-out Vision worker cannot retain the entire frozen display.
    static func detachedCrop(_ image: CGImage, to rect: CGRect) -> SendableCGImage? {
        guard let crop = image.cropping(to: rect),
              let context = CGContext(
                  data: nil, width: crop.width, height: crop.height,
                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return context.makeImage().map(SendableCGImage.init)
    }

    // Fast Vision has fewer supported scripts and can confuse punctuation,
    // currency, and digits. Send uncertain or complex text to the full model.
    static func isSimpleLabel(_ text: String, confidence: Float) -> Bool {
        confidence >= 0.5 && text.utf8.count <= 64 &&
            text.range(of: #"^[A-Z]?[a-z]+(?: [A-Z]?[a-z]+)*$"#, options: .regularExpression) != nil
    }

    private static func performVisionOCR(
        request: VNRecognizeTextRequest,
        croppedImage: CGImage,
        cropOriginPx: CGPoint,
        imageOriginPoints: CGPoint,
        scale: Double,
        filterScreenRect: CGRect? = nil
    ) throws -> TextExtractionResult {
        let handler = VNImageRequestHandler(cgImage: croppedImage, options: [:])
        try handler.perform([request])

        guard let observations = request.results, !observations.isEmpty else {
            return TextExtractionResult()
        }

        let cropW = Double(croppedImage.width)
        let cropH = Double(croppedImage.height)

        var lines: [(text: String, rect: RectF)] = []
        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            if request.recognitionLevel == .fast,
               observations.count != 1 || !isSimpleLabel(candidate.string, confidence: candidate.confidence) {
                return TextExtractionResult()
            }
            let text = candidate.string
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            // VNRecognizedTextObservation.boundingBox is normalized with bottom-left origin.
            let bb = obs.boundingBox
            let localPxX = Double(bb.origin.x) * cropW
            let localPxY = (1.0 - Double(bb.origin.y) - Double(bb.size.height)) * cropH
            let localPxW = Double(bb.size.width) * cropW
            let localPxH = Double(bb.size.height) * cropH

            let screenRect = RectF(
                x: Double(imageOriginPoints.x) + (Double(cropOriginPx.x) + localPxX) / scale,
                y: Double(imageOriginPoints.y) + (Double(cropOriginPx.y) + localPxY) / scale,
                width: localPxW / scale,
                height: localPxH / scale
            )
            if let filterScreenRect {
                let inter = screenRect.cgRect.intersection(filterScreenRect)
                let minRequiredHeight = min(4.0, screenRect.height * 0.35)
                guard !inter.isNull,
                      Double(inter.width) >= 2.0,
                      Double(inter.height) >= minRequiredHeight else {
                    continue
                }
            }
            lines.append((text, screenRect))
        }

        guard !lines.isEmpty else {
            return TextExtractionResult()
        }

        // Natural reading order: top-to-bottom, left-to-right.
        lines.sort { lhs, rhs in
            if abs(lhs.rect.y - rhs.rect.y) > 4.0 {
                return lhs.rect.y < rhs.rect.y
            }
            return lhs.rect.x < rhs.rect.x
        }

        let joined = lines.map(\.text).joined(separator: "\n")
        return TextExtractionResult(
            quotedText: joined,
            lineBounds: lines.map(\.rect),
            source: .visionOCR
        )
    }

    private static func isSecureTarget(_ meta: TargetElementMeta?) -> Bool {
        guard let meta else { return false }
        if meta.role == "AXSecureTextField" || meta.subrole == "AXSecureTextField" {
            return true
        }
        if meta.valuePreview == ReticleConstants.redactedSecureFieldValue {
            return true
        }
        return false
    }
}
