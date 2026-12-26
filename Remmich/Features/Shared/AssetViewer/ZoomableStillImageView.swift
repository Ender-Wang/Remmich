import Nuke
import SwiftUI
import UIKit

struct ZoomableStillImageView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let asset: TimelineAssetSummary
    let media: MediaLibraryController
    let isSelected: Bool
    @Binding var photoMode: ViewerPhotoMode
    let photoDetail: AssetDetail?
    let showingInfo: Bool
    let settled: Bool
    let allowsSphere: Bool
    let globePlaceholder: UIImage?
    let targetPixels: MediaPixelSize
    let fitRect: CGRect
    let animatesFitChanges: Bool
    let showsBackground: Bool
    let reportsRenderedImageMetadata: Bool
    let fullResolutionRequestID: Int?
    let renderedImageMetadataChanged: (AssetViewerRenderedImageMetadata) -> Void
    let displayedImageChanged: (UIImage, AssetViewerRenderedImageSource) -> Void
    let fullResolutionLoadFailed: (String?) -> Void
    let zoomChanged: (Bool) -> Void
    let livePhotoPressChanged: (Bool) -> Void
    let toggleChrome: () -> Void

    @State private var image: UIImage?
    @State private var failed = false
    @State private var loadedTargetPixels: MediaPixelSize?
    @State private var loadedFileSizeBytes: Int?
    @State private var renderedSource: AssetViewerRenderedImageSource?
    @State private var isZoomed = false

    init(
        asset: TimelineAssetSummary,
        media: MediaLibraryController,
        isSelected: Bool,
        photoMode: Binding<ViewerPhotoMode>,
        photoDetail: AssetDetail?,
        showingInfo: Bool,
        settled: Bool,
        allowsSphere: Bool,
        sourceImage: UIImage? = nil,
        targetPixels: MediaPixelSize,
        fitRect: CGRect,
        animatesFitChanges: Bool,
        showsBackground: Bool,
        reportsRenderedImageMetadata: Bool,
        fullResolutionRequestID: Int?,
        renderedImageMetadataChanged: @escaping (AssetViewerRenderedImageMetadata) -> Void,
        displayedImageChanged: @escaping (UIImage, AssetViewerRenderedImageSource) -> Void = { _, _ in },
        fullResolutionLoadFailed: @escaping (String?) -> Void,
        zoomChanged: @escaping (Bool) -> Void,
        livePhotoPressChanged: @escaping (Bool) -> Void,
        toggleChrome: @escaping () -> Void
    ) {
        self.asset = asset
        self.media = media
        self.isSelected = isSelected
        _photoMode = photoMode
        self.photoDetail = photoDetail
        self.showingInfo = showingInfo
        self.settled = settled
        self.allowsSphere = allowsSphere
        globePlaceholder = asset.showsGlobe ? sourceImage : nil
        self.targetPixels = targetPixels
        self.fitRect = fitRect
        self.animatesFitChanges = animatesFitChanges
        self.showsBackground = showsBackground
        self.reportsRenderedImageMetadata = reportsRenderedImageMetadata
        self.fullResolutionRequestID = fullResolutionRequestID
        self.renderedImageMetadataChanged = renderedImageMetadataChanged
        self.displayedImageChanged = displayedImageChanged
        self.fullResolutionLoadFailed = fullResolutionLoadFailed
        self.zoomChanged = zoomChanged
        self.livePhotoPressChanged = livePhotoPressChanged
        self.toggleChrome = toggleChrome

        let cachedPreview = media.cachedViewerPreview(
            for: asset,
            targetPixels: targetPixels
        )
        let flatSource = asset.showsGlobe ? media.cachedGlobeSource(for: asset) : sourceImage
        _image = State(initialValue: cachedPreview?.image ?? flatSource)
        _loadedTargetPixels = State(initialValue: cachedPreview?.isFinal == true ? targetPixels : nil)
        _renderedSource = State(initialValue: cachedPreview != nil ? .preview : (flatSource == nil ? nil : .thumbnail))
    }

    private var showingGlobe: Bool {
        // The globe belongs to the return flight only. Opening uses the camera.
        globePlaceholder != nil && !allowsSphere && !showsBackground
    }

    private var canProject: Bool {
        guard let bitmap = image?.cgImage else { return false }
        return SphereMetadata.matchesCanvas(width: bitmap.width, height: bitmap.height)
    }

    var body: some View {
        let projects = isSelected && allowsSphere && canProject
        let waiting = projects && photoMode.waitsForSphere(tagged: asset.showsGlobe, zoomed: isZoomed)
        let hidesFlat = showingGlobe || waiting || (projects && photoMode.sphere == .active)
        ZStack {
            Color(uiColor: .systemBackground)
                .opacity(showsBackground ? 1 : 0)

            if let image {
                zoomableImage(image)
                    .opacity(hidesFlat ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: photoMode.sphere)
                    .allowsHitTesting(!hidesFlat)
                    .accessibilityHidden(hidesFlat)
                if projects {
                    SpherePhoto(image: image, type: photoDetail?.projectionType ?? asset.projectionType,
                                filename: photoDetail?.originalFileName, pipeline: media.pipeline,
                                request: sphereImageRequest, settled: settled, zoomed: isZoomed,
                                showingInfo: showingInfo,
                                toggleChrome: toggleChrome, mode: $photoMode)
                        .frame(width: fitRect.width, height: fitRect.height)
                        .position(x: fitRect.midX, y: fitRect.midY)
                }
            }

            if image == nil || waiting, !showingGlobe {
                if failed {
                    ContentUnavailableView(
                        "Unable to Load Photo",
                        systemImage: "photo.badge.exclamationmark"
                    )
                    .foregroundStyle(.secondary)
                } else if !asset.showsGlobe || showsBackground {
                    ProgressView()
                        .tint(.primary)
                }
            }
            if let globePlaceholder, showingGlobe {
                Image(uiImage: globePlaceholder)
                    .resizable().scaledToFit()
                    .frame(width: fitRect.width, height: fitRect.height)
                    .position(x: fitRect.midX, y: fitRect.midY)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showingGlobe)
        .onChange(of: canProject) { _, valid in
            if !valid, isSelected { photoMode.sphere = .waiting }
        }
        .task(id: loadID) {
            await loadDisplayImage()
        }
        .onDisappear {
            isZoomed = false
            zoomChanged(false)
        }
        .accessibilityValue(isZoomed ? "Zoomed" : "Fit")
        .accessibilityIdentifier("asset-viewer-still-\(asset.id)")
    }

    private var loadID: String {
        "\(asset.id)|\(targetPixels.width)x\(targetPixels.height)|\(isSelected)|\(reportsRenderedImageMetadata)|\(fullResolutionRequestID ?? 0)"
    }

    private var sphereImageRequest: ImageRequest? {
        switch renderedSource {
        case .original:
            media.imageRequest(for: MediaLibraryController.viewerOriginalDescriptor(for: asset))
        case .preview:
            media.imageRequest(for: MediaLibraryController.viewerPreviewDescriptor(for: asset, targetPixels: targetPixels))
        default:
            nil
        }
    }

    private func loadDisplayImage() async {
        guard let pipeline = media.pipeline else {
            if fullResolutionRequestID != nil {
                fullResolutionLoadFailed("Unable to load original.")
            }
            return
        }
        if reportsRenderedImageMetadata, let image, let renderedSource {
            publishRenderedMetadata(for: image, source: renderedSource)
        }
        if fullResolutionRequestID != nil, renderedSource == .original {
            if reportsRenderedImageMetadata,
               let image,
               let request = media.imageRequest(
                   for: MediaLibraryController.viewerOriginalDescriptor(for: asset)
               )
            {
                await reportMetadata(
                    for: image,
                    source: .original,
                    pipeline: pipeline,
                    request: request
                )
            }
            return
        }
        if fullResolutionRequestID != nil {
            await loadFullResolutionIfRequested(with: pipeline)
            return
        }
        if image == nil,
           let fallbackRequest = media.viewerThumbnailFallbackRequest(
               for: asset,
               targetPixels: targetPixels
           )
        {
            do {
                let fallback = try await pipeline.imageTask(with: fallbackRequest).response
                guard !Task.isCancelled else { return }
                image = fallback.image
                renderedSource = .thumbnail
                loadedFileSizeBytes = media.viewerThumbnailFallbackByteCount(for: asset)
                failed = false
                if reportsRenderedImageMetadata {
                    publishRenderedMetadata(for: fallback.image, source: .thumbnail)
                }
            } catch {
                guard !Task.isCancelled else { return }
            }
        }
        await loadPreviewIfNeeded(with: pipeline)
        guard !Task.isCancelled else { return }
        failed = image == nil
    }

    private func loadPreviewIfNeeded(with pipeline: ImagePipeline) async {
        guard renderedSource != .original,
              let request = media.imageRequest(
                  for: MediaLibraryController.viewerPreviewDescriptor(
                      for: asset,
                      targetPixels: targetPixels
                  )
              )
        else { return }
        if loadedTargetPixels == targetPixels, renderedSource == .preview {
            if reportsRenderedImageMetadata, let image {
                await reportMetadata(
                    for: image,
                    source: .preview,
                    pipeline: pipeline,
                    request: request
                )
            }
            return
        }
        do {
            let response = try await pipeline.imageTask(with: request).response
            guard !Task.isCancelled else { return }
            image = response.image
            renderedSource = .preview
            await Task.yield()
            loadedTargetPixels = targetPixels
            loadedFileSizeBytes = nil
            if let expectedLength = response.urlResponse?.expectedContentLength,
               expectedLength > 0
            {
                loadedFileSizeBytes = Int(expectedLength)
            }
            if reportsRenderedImageMetadata {
                await reportMetadata(
                    for: response.image,
                    source: .preview,
                    pipeline: pipeline,
                    request: request
                )
            }
        } catch {
            return
        }
    }

    private func zoomableImage(_ image: UIImage) -> some View {
        ZoomableImageScrollView(
            image: image,
            assetID: asset.id,
            panoramaRatio: asset.isPanorama ? asset.aspectRatio : nil,
            panoramaAction: isSelected ? photoMode.action : 0,
            fitRect: fitRect,
            reduceMotion: reduceMotion,
            animatesFitChanges: animatesFitChanges,
            showsBackground: showsBackground,
            crossfadesImageChanges: !reduceMotion,
            zoomChanged: { value in
                isZoomed = value
                zoomChanged(value)
            },
            supportsLivePhotoPlayback: asset.livePhotoVideoID != nil,
            livePhotoPressChanged: livePhotoPressChanged,
            toggleChrome: toggleChrome
        )
    }

    private func reportMetadata(
        for image: UIImage,
        source: AssetViewerRenderedImageSource,
        pipeline: ImagePipeline,
        request: ImageRequest
    ) async {
        let pixelSize: MediaPixelSize = if let bitmap = image.cgImage {
            .init(width: bitmap.width, height: bitmap.height)
        } else {
            .init(
                width: Int((image.size.width * image.scale).rounded()),
                height: Int((image.size.height * image.scale).rounded())
            )
        }
        guard !Task.isCancelled else { return }
        displayedImageChanged(image, source)
        publishMetadata(source: source, pixelSize: pixelSize, fileSizeBytes: loadedFileSizeBytes)

        guard loadedFileSizeBytes == nil,
              let byteCount = await cachedEncodedByteCount(pipeline: pipeline, request: request),
              byteCount > 0,
              !Task.isCancelled,
              reportsRenderedImageMetadata
        else { return }
        loadedFileSizeBytes = byteCount
        publishMetadata(source: source, pixelSize: pixelSize, fileSizeBytes: byteCount)
    }

    private func publishRenderedMetadata(
        for image: UIImage,
        source: AssetViewerRenderedImageSource
    ) {
        displayedImageChanged(image, source)
        let pixelSize: MediaPixelSize = if let bitmap = image.cgImage {
            .init(width: bitmap.width, height: bitmap.height)
        } else {
            .init(
                width: Int((image.size.width * image.scale).rounded()),
                height: Int((image.size.height * image.scale).rounded())
            )
        }
        renderedImageMetadataChanged(.init(
            source: source,
            pixelSize: pixelSize,
            fileSizeBytes: loadedFileSizeBytes
        ))
    }

    private func publishMetadata(
        source: AssetViewerRenderedImageSource,
        pixelSize: MediaPixelSize,
        fileSizeBytes: Int?
    ) {
        if reportsRenderedImageMetadata {
            renderedImageMetadataChanged(.init(
                source: source,
                pixelSize: pixelSize,
                fileSizeBytes: fileSizeBytes
            ))
        }
    }

    private func loadFullResolutionIfRequested(with pipeline: ImagePipeline) async {
        guard fullResolutionRequestID != nil,
              renderedSource != .original
        else { return }
        guard let request = media.imageRequest(
            for: MediaLibraryController.viewerOriginalDescriptor(for: asset)
        ) else {
            fullResolutionLoadFailed("Unable to load original.")
            return
        }

        fullResolutionLoadFailed(nil)
        do {
            let response = try await pipeline.imageTask(with: request).response
            guard !Task.isCancelled else { return }
            image = response.image
            renderedSource = .original
            loadedFileSizeBytes = nil
            if let expectedLength = response.urlResponse?.expectedContentLength,
               expectedLength > 0
            {
                loadedFileSizeBytes = Int(expectedLength)
            }
            if reportsRenderedImageMetadata {
                await reportMetadata(
                    for: response.image,
                    source: .original,
                    pipeline: pipeline,
                    request: request
                )
            }
            fullResolutionLoadFailed(nil)
        } catch {
            guard !Task.isCancelled else { return }
            fullResolutionLoadFailed("Unable to load original.")
        }
    }

    private func cachedEncodedByteCount(
        pipeline: ImagePipeline,
        request: ImageRequest
    ) async -> Int? {
        var originalDataRequest = request
        originalDataRequest.processors = []
        originalDataRequest.thumbnail = nil

        for _ in 0 ..< 25 {
            guard !Task.isCancelled else { return nil }
            let count = await Task.detached(priority: .utility) {
                pipeline.cache.cachedData(for: originalDataRequest)?.count
            }.value
            if let count, count > 0 {
                return count
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
}

/// UIScrollView zooms a viewport-sized canvas with the fitted image centered inside it.
nonisolated struct PanoramaFit {
    static let maximumScale: CGFloat = 16
    let viewport: CGSize
    let scale: CGFloat

    init?(ratio: Double, viewport: CGSize) {
        guard ratio.isFinite, ratio >= 2.5, viewport.width > 0, viewport.height > 0 else { return nil }
        let scale = viewport.height * CGFloat(ratio) / viewport.width
        guard scale > 1.01, scale <= Self.maximumScale else { return nil }
        self.viewport = viewport
        self.scale = scale
    }

    func rect(center: CGFloat) -> CGRect {
        let width = viewport.width / scale
        let height = viewport.height / scale
        let x = min(viewport.width - width, max(0, center * viewport.width - width / 2))
        return CGRect(x: x, y: (viewport.height - height) / 2, width: width, height: height)
    }
}

private struct ZoomableImageScrollView: UIViewRepresentable {
    let image: UIImage
    let assetID: String
    let panoramaRatio: Double?
    let panoramaAction: Int
    let fitRect: CGRect
    let reduceMotion: Bool
    let animatesFitChanges: Bool
    let showsBackground: Bool
    let crossfadesImageChanges: Bool
    let zoomChanged: (Bool) -> Void
    let supportsLivePhotoPlayback: Bool
    let livePhotoPressChanged: (Bool) -> Void
    let toggleChrome: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            zoomChanged: zoomChanged,
            livePhotoPressChanged: livePhotoPressChanged,
            toggleChrome: toggleChrome
        )
    }

    func makeUIView(context: Context) -> ViewerZoomScrollView {
        let scrollView = ViewerZoomScrollView()
        scrollView.backgroundColor = .clear
        context.coordinator.canvas.backgroundColor = .clear
        context.coordinator.canvas.imageView.backgroundColor = .clear
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = panoramaRatio == nil ? 5 : PanoramaFit.maximumScale
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.decelerationRate = .fast
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.accessibilityLabel = "Zoomable photo"
        scrollView.accessibilityValue = "Fit"
        scrollView.accessibilityIdentifier = "asset-viewer-zoom-\(assetID)"

        let canvas = context.coordinator.canvas
        let imageView = canvas.imageView
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(canvas)
        scrollView.zoomTarget = canvas

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        let livePhotoPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLivePhotoPress(_:))
        )
        livePhotoPress.minimumPressDuration = 0.12
        livePhotoPress.allowableMovement = 18
        livePhotoPress.cancelsTouchesInView = false
        livePhotoPress.isEnabled = supportsLivePhotoPlayback
        livePhotoPress.delegate = context.coordinator
        scrollView.addGestureRecognizer(livePhotoPress)
        context.coordinator.livePhotoPressRecognizer = livePhotoPress
        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.require(toFail: doubleTap)
        singleTap.require(toFail: livePhotoPress)
        scrollView.addGestureRecognizer(singleTap)
        context.coordinator.scrollView = scrollView
        scrollView.viewportWillResize = { [weak coordinator = context.coordinator] in
            coordinator?.isResettingZoom = true
        }
        scrollView.viewportDidResize = { [weak coordinator = context.coordinator] center in
            coordinator?.viewportDidResize(center: center)
        }
        scrollView.accessibilityCustomActions = context.coordinator.accessibilityActions
        return scrollView
    }

    func updateUIView(_ scrollView: ViewerZoomScrollView, context: Context) {
        context.coordinator.zoomChanged = zoomChanged
        context.coordinator.livePhotoPressChanged = livePhotoPressChanged
        context.coordinator.toggleChrome = toggleChrome
        context.coordinator.panoramaRatio = panoramaRatio
        if context.coordinator.panoramaAction != panoramaAction {
            context.coordinator.panoramaAction = panoramaAction
            if panoramaAction > 0, panoramaRatio != nil {
                Task { @MainActor [weak coordinator = context.coordinator] in
                    guard let coordinator, coordinator.panoramaAction == panoramaAction else { return }
                    coordinator.togglePanorama(animated: !reduceMotion)
                }
            }
        }
        if context.coordinator.livePhotoPressRecognizer?.isEnabled == true,
           !supportsLivePhotoPlayback
        {
            context.coordinator.cancelLivePhotoPress()
        }
        context.coordinator.livePhotoPressRecognizer?.isEnabled = supportsLivePhotoPlayback
        if context.coordinator.assetID != assetID {
            context.coordinator.cancelLivePhotoPress()
            context.coordinator.assetID = assetID
            context.coordinator.isResettingZoom = true
            scrollView.setZoomScale(1, animated: false)
            context.coordinator.isResettingZoom = false
            context.coordinator.isZoomTransitionActive = false
            context.coordinator.lastReportedZoomed = false
            scrollView.accessibilityValue = "Fit"
        }
        context.coordinator.updateFitRect(
            fitRect,
            animation: animatesFitChanges && !reduceMotion && !context.transaction.disablesAnimations
                ? context.transaction.animation : nil
        )
        let imageView = context.coordinator.canvas.imageView
        if imageView.image !== image {
            if crossfadesImageChanges, imageView.image != nil {
                UIView.transition(
                    with: imageView,
                    duration: 0.18,
                    options: [.transitionCrossDissolve, .beginFromCurrentState, .allowAnimatedContent]
                ) {
                    imageView.image = image
                }
            } else {
                imageView.image = image
            }
        }
    }

    static func dismantleUIView(_ scrollView: ViewerZoomScrollView, coordinator: Coordinator) {
        coordinator.cancelLivePhotoPress()
        scrollView.delegate = nil
        scrollView.viewportWillResize = nil
        scrollView.viewportDidResize = nil
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        let canvas = ViewerZoomCanvasView()
        weak var scrollView: ViewerZoomScrollView?
        weak var livePhotoPressRecognizer: UILongPressGestureRecognizer?
        var assetID: String?
        var isResettingZoom = false
        var isZoomTransitionActive = false
        var lastReportedZoomed = false
        var panoramaRatio: Double?
        var panoramaAction = 0
        private var fillingHeight = false
        private var isLivePhotoPressActive = false
        private var requestedFitRect = CGRect.zero
        private var didApplyInitialFitRect = false
        private var requestedFitAnimation: Animation?
        var zoomChanged: (Bool) -> Void
        var livePhotoPressChanged: (Bool) -> Void
        var toggleChrome: () -> Void

        init(
            zoomChanged: @escaping (Bool) -> Void,
            livePhotoPressChanged: @escaping (Bool) -> Void,
            toggleChrome: @escaping () -> Void
        ) {
            self.zoomChanged = zoomChanged
            self.livePhotoPressChanged = livePhotoPressChanged
            self.toggleChrome = toggleChrome
        }

        var accessibilityActions: [UIAccessibilityCustomAction] {
            [
                UIAccessibilityCustomAction(name: "Zoom In", target: self, selector: #selector(zoomIn)),
                UIAccessibilityCustomAction(name: "Zoom Out", target: self, selector: #selector(zoomOut)),
                UIAccessibilityCustomAction(name: "Reset Zoom", target: self, selector: #selector(resetZoom)),
            ]
        }

        func viewForZooming(in _: UIScrollView) -> UIView? {
            canvas
        }

        func scrollViewWillBeginZooming(_: UIScrollView, with _: UIView?) {
            guard !isResettingZoom else { return }
            if scrollView?.pinchGestureRecognizer?.state == .began {
                fillingHeight = false
            }
            isZoomTransitionActive = true
            reportZoom(true)
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard !isResettingZoom else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                reportZoom(true)
            }
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with _: UIView?, atScale _: CGFloat) {
            guard !isResettingZoom else { return }
            isZoomTransitionActive = false
            let remainsZoomed = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            reportZoom(remainsZoomed)
            if !remainsZoomed {
                fillingHeight = false
                applyRequestedFitRect()
            }
        }

        func togglePanorama(animated: Bool) {
            guard let scrollView, let panoramaRatio else { return }
            if scrollView.zoomScale > 1.01 || fillingHeight {
                fillingHeight = false
                scrollView.setZoomScale(1, animated: animated)
            } else if let fit = PanoramaFit(ratio: panoramaRatio, viewport: scrollView.bounds.size) {
                fillingHeight = true
                scrollView.zoom(to: fit.rect(center: 0.5), animated: animated)
            }
            if !animated {
                isZoomTransitionActive = false
                reportZoom(fillingHeight)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard fillingHeight, !isResettingZoom, !isZoomTransitionActive, !scrollView.isZooming else { return }
            let y = (scrollView.contentSize.height - scrollView.bounds.height) / 2
            if abs(scrollView.contentOffset.y - y) > 0.5 {
                scrollView.contentOffset.y = y
            }
        }

        func updateFitRect(_ rect: CGRect, animation: Animation?) {
            requestedFitRect = rect
            requestedFitAnimation = animation
            guard let scrollView,
                  !isZoomTransitionActive,
                  scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
            else { return }
            applyRequestedFitRect()
        }

        func viewportDidResize(center: CGFloat) {
            defer { isResettingZoom = false }
            isZoomTransitionActive = false
            applyRequestedFitRect()
            if fillingHeight, let scrollView, let panoramaRatio,
               let fit = PanoramaFit(ratio: panoramaRatio, viewport: scrollView.bounds.size)
            {
                canvas.fitRect = CGRect(origin: .zero, size: scrollView.bounds.size)
                scrollView.zoom(to: fit.rect(center: center), animated: false)
            } else {
                fillingHeight = false
                reportZoom(false)
            }
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            fillingHeight = false
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                isZoomTransitionActive = true
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
                return
            }

            isZoomTransitionActive = true
            let targetScale = min(2.5, scrollView.maximumZoomScale)
            let point = recognizer.location(in: canvas)
            let width = scrollView.bounds.width / targetScale
            let height = scrollView.bounds.height / targetScale
            reportZoom(true)
            scrollView.zoom(
                to: CGRect(
                    x: point.x - width / 2,
                    y: point.y - height / 2,
                    width: width,
                    height: height
                ),
                animated: true
            )
        }

        @objc func handleSingleTap(_: UITapGestureRecognizer) {
            toggleChrome()
        }

        @objc func handleLivePhotoPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard !isLivePhotoPressActive else { return }
                isLivePhotoPressActive = true
                livePhotoPressChanged(true)
            case .ended, .cancelled, .failed:
                cancelLivePhotoPress()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === livePhotoPressRecognizer,
                  let scrollView
            else { return true }
            return !isZoomTransitionActive
                && !scrollView.isDragging
                && scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
        }

        func cancelLivePhotoPress() {
            guard isLivePhotoPressActive else { return }
            isLivePhotoPressActive = false
            livePhotoPressChanged(false)
        }

        @objc private func zoomIn() -> Bool {
            guard let scrollView else { return false }
            isZoomTransitionActive = true
            scrollView.setZoomScale(min(scrollView.zoomScale * 1.5, scrollView.maximumZoomScale), animated: true)
            return true
        }

        @objc private func zoomOut() -> Bool {
            guard let scrollView else { return false }
            isZoomTransitionActive = true
            scrollView.setZoomScale(max(scrollView.zoomScale / 1.5, scrollView.minimumZoomScale), animated: true)
            return true
        }

        @objc private func resetZoom() -> Bool {
            guard let scrollView else { return false }
            isZoomTransitionActive = true
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            return true
        }

        private func reportZoom(_ zoomed: Bool) {
            guard zoomed != lastReportedZoomed else { return }
            lastReportedZoomed = zoomed
            scrollView?.accessibilityValue = zoomed ? "Zoomed" : "Fit"
            zoomChanged(zoomed)
        }

        private func applyRequestedFitRect() {
            guard canvas.fitRect != requestedFitRect else { return }
            canvas.layoutIfNeeded()
            canvas.fitRect = requestedFitRect
            let animation = didApplyInitialFitRect ? requestedFitAnimation : nil
            if let animation {
                // Share SwiftUI's presentation-value animation with Info.
                // A separate UIKit duration lets the photo finish while the
                // panel is still reflowing after a first-open update.
                UIView.animate(animation) {
                    self.canvas.layoutIfNeeded()
                }
            } else {
                UIView.performWithoutAnimation {
                    canvas.layoutIfNeeded()
                }
            }
            didApplyInitialFitRect = true
        }
    }
}

private final class ViewerZoomCanvasView: UIView {
    let imageView = UIImageView()
    var fitRect = CGRect.zero {
        didSet { setNeedsLayout() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = fitRect
    }
}

private final class ViewerZoomScrollView: UIScrollView {
    weak var zoomTarget: UIView?
    var viewportWillResize: (() -> Void)?
    var viewportDidResize: ((CGFloat) -> Void)?
    private var lastViewportSize = CGSize.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let zoomTarget,
              bounds.width > 0,
              bounds.height > 0,
              lastViewportSize != bounds.size
        else { return }
        let center = (contentOffset.x + lastViewportSize.width / 2) / max(1, contentSize.width)
        lastViewportSize = bounds.size
        let wasZoomed = zoomScale > minimumZoomScale + 0.01
        if wasZoomed {
            viewportWillResize?()
            setZoomScale(minimumZoomScale, animated: false)
        }
        zoomTarget.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
        if wasZoomed {
            viewportDidResize?(center)
        }
    }
}
