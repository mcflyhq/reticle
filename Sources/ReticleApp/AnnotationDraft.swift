import Foundation
import ReticleCore
import ReticleInspect

public struct AnnotationDraft: Sendable {
    public var kind: AnnotationKind
    public var bounds: RectF
    public var targets: [TargetElementMeta]
    public var quotedText: String?
    public var textLineBounds: [RectF]?
    public var proposedBounds: RectF?
    public var layoutIntent: LayoutIntent
    public var surface: TargetSurfaceContext
    public var webAreaFrame: RectF?

    public init(
        kind: AnnotationKind,
        bounds: RectF,
        targets: [TargetElementMeta],
        quotedText: String? = nil,
        textLineBounds: [RectF]? = nil,
        proposedBounds: RectF? = nil,
        layoutIntent: LayoutIntent = .feedback,
        surface: TargetSurfaceContext,
        webAreaFrame: RectF? = nil
    ) {
        self.kind = kind
        self.bounds = bounds
        self.targets = targets
        self.quotedText = quotedText
        self.textLineBounds = textLineBounds
        self.proposedBounds = proposedBounds
        self.layoutIntent = layoutIntent
        self.surface = surface
        self.webAreaFrame = webAreaFrame
    }
}

extension AnnotationDraft {
    var containsSecureText: Bool {
        quotedText == ReticleConstants.redactedSecureFieldValue || targets.contains(where: \.isSecureField)
    }

    var nearbyTextExclusions: [String] {
        let first = targets.first
        var excluded = [first?.label, first?.title, first?.valuePreview, quotedText].compactMap { $0 }
        if let quotedText, quotedText.contains(where: \.isNewline) {
            excluded += quotedText.components(separatedBy: .newlines)
        }
        return excluded
    }

    static func label(of element: TargetElementMeta?) -> String? {
        guard let element else { return nil }
        if element.isSecureField { return ReticleConstants.redactedSecureFieldValue }
        return [element.valuePreview, element.title, element.label]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    /// A drag quotes only the selected span. A click can use the clicked
    /// control's label. AX focus may belong to a different control entirely.
    @MainActor
    mutating func readSelection(
        target: TargetElementMeta?,
        selection: TargetSelectionResult,
        isDrag: Bool,
        extract: () async -> TextExtractionResult
    ) async {
        if let target, !containsSecureText { targets = [target] }
        if containsSecureText || selection.isSecureField || selection.element?.isSecureField == true ||
            selection.selectedText == ReticleConstants.redactedSecureFieldValue {
            quotedText = ReticleConstants.redactedSecureFieldValue
            return
        }
        let result = await extract()
        if result.source == .redactedSecureField {
            quotedText = ReticleConstants.redactedSecureFieldValue
        } else if let text = result.quotedText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            quotedText = text
            if let first = result.lineBounds.first {
                textLineBounds = result.lineBounds
                bounds = result.lineBounds.dropFirst().reduce(first) { $0.union($1) }
            }
        } else {
            quotedText = isDrag ? nil : Self.label(of: target ?? targets.first)
        }
    }
}

/// Nearby labels are optional. Keep their cancellation handle after a quick
/// submit, without putting this work on the pin's persistence queue.
@MainActor
final class DraftNearbyText {
    private struct Job {
        var task: Task<Void, Never>?
        var pinID: String?
        var labels: [String]?
    }
    private var jobs: [UUID: Job] = [:]

    @discardableResult
    func start(
        _ token: UUID, savedAs pinID: String? = nil,
        collect: @escaping @Sendable () async -> [String],
        publish: @escaping @MainActor (String, [String]) -> Void
    ) -> Task<Void, Never> {
        cancel(token)
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let labels = await collect()
            guard !Task.isCancelled, let self,
                  let job = self.jobs.removeValue(forKey: token), !labels.isEmpty else { return }
            if let id = job.pinID {
                publish(id, labels)
            } else {
                self.jobs[token] = Job(labels: labels)
            }
        }
        jobs[token] = Job(task: task, pinID: pinID)
        return task
    }

    func submit(_ token: UUID, as pinID: String) -> [String]? {
        if let labels = jobs[token]?.labels {
            jobs[token] = nil
            return labels
        }
        jobs[token]?.pinID = pinID
        return nil
    }

    func cancel(_ token: UUID) {
        jobs.removeValue(forKey: token)?.task?.cancel()
    }

    func cancel(pins: Set<String>) {
        for (token, job) in jobs where job.pinID.map(pins.contains) == true {
            cancel(token)
        }
    }

    func cancelAll() {
        for job in jobs.values { job.task?.cancel() }
        jobs.removeAll()
    }
}

public struct ProjectedCanvasAnnotation: Sendable {
    public let annotation: Annotation
    public let bounds: RectF
    public let targetRects: [RectF]
    public let textLineBounds: [RectF]?
    public let proposedBounds: RectF?
    public let viewport: RectF?
    public let visibility: TargetPipeline.ProjectedPinVisibility
}

public struct ProjectedPendingDraft: Sendable {
    public let draft: AnnotationDraft
    public let pinNumber: Int
    public let bounds: RectF
    public let targetRects: [RectF]
    public let textLineBounds: [RectF]?
    public let proposedBounds: RectF?
    public let viewport: RectF?
    public let visibility: TargetPipeline.ProjectedPinVisibility
}
