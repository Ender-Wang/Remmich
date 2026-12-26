import Combine
import Nuke
import OSLog
import SwiftUI
import UIKit

/// Session-owned bridge. Geometry is read on demand for viewer dismissal and
/// never published through SwiftUI for each pinch/scroll frame.
@MainActor
final class TimelineSemanticRuntime {
    let viewerPresentationOwnerID = UUID()
    weak var controller: TimelineSemanticCollectionController?
    var preparedOpeningCatalog: TimelineSemanticCatalog?
    var lastVisitedAssetID: String?
    var pendingBrowsingPosition: TimelineBrowsingPosition?
    var saveBrowsingPosition: ((TimelineBrowsingPosition?) -> Void)?
    fileprivate var browsingAnchor: TimelineRootReturnAnchor?

    func dismissalTarget(assetID: String, aspectRatio: Double) -> AssetViewerDismissalTarget? {
        controller?.dismissalTarget(assetID: assetID, aspectRatio: aspectRatio)
    }

    func revealForViewerReturn(_ asset: TimelineAssetSummary) -> Bool {
        controller?.revealForViewerReturn(asset) == true
    }

    func openingSource(for asset: TimelineAssetSummary) -> (target: AssetViewerDismissalTarget, image: UIImage?)? {
        controller?.openingSource(for: asset)
    }

    func changeScale(coarser: Bool) {
        controller?.changeScale(coarser: coarser)
    }

    func beginGrouping() {
        lastVisitedAssetID = nil
        controller?.captureRootReturnOrigin()
    }

    func prepareRootReturn(assetID: String? = nil) {
        controller?.prepareRootReturn(assetID: assetID ?? lastVisitedAssetID)
        lastVisitedAssetID = nil
    }
}

private struct TimelineRootReturnAnchor {
    let assetID: String
    let viewportFraction: CGFloat
    let atLatest: Bool
    let atTop: Bool
}

struct TimelineSemanticCollectionView: UIViewControllerRepresentable {
    let catalog: TimelineSemanticCatalog
    let revision: UInt64
    var scale: TimelineSemanticScale
    let media: MediaLibraryController
    let namespace: Namespace.ID?
    let bottomClearance: CGFloat
    var topClearance: CGFloat = 0
    var pinnedHeaderTopClearance: CGFloat?
    let runtime: TimelineSemanticRuntime
    let latestRequest: Int
    let isActive: Bool
    var canRevealThumbnails: Bool?
    var includesDateCardsInPinch = true
    var isOpeningWindow = false
    var tracksStartupThumbnail = false
    var openingStore: PhotosTimelineStore?
    var openingTileDisplayed: (() -> Void)?
    let hiddenThumbnailID: String?
    let hiddenLivePhotoID: String?
    var additionalHiddenThumbnailIDs: Set<String> = []
    var additionalHiddenBadgeIDs: Set<String> = []
    let selectAsset: (TimelineAssetSummary, [TimelineAssetSummary]) -> Void
    var previewAsset: TimelineAssetPreviewAction?
    let selectGroup: (PhotosRangeRoute, String?) -> Void
    let scaleChanged: (TimelineSemanticScale) -> Void
    var transitionScaleChanged: (TimelineSemanticScale) -> Void = { _ in }
    let scrolled: (CGFloat, CGFloat, Bool) -> Void
    let visibleAssetsChanged: ([TimelineAssetSummary], MediaPixelSize, TimelineSemanticScale) -> Void
    let refresh: () async -> Void
    var loadOlder: () async -> Void = {}
    var focusChanged: (TimelineAssetSummary) -> Void = { _ in }
    var browsingPositionChanged: ((TimelineAssetSummary?, CGFloat) -> Void)?
    var nearingEnd: (() -> Void)?
    var viewerBottomClearance: CGFloat?
    var scopedContext: ScopedAssetTransitionContext?
    var scopedVisibility: ((String, MediaRequestDescriptor?) -> Void)?
    var scopedViewport: ((TimelineAssetSummary, Bool) -> Void)?

    var canApplyBrowsingPosition: Bool {
        isActive || runtime.pendingBrowsingPosition != nil
    }

    func makeUIViewController(context _: Context) -> TimelineSemanticCollectionController {
        let controller = TimelineSemanticCollectionController()
        runtime.controller = controller
        controller.updateFromSwiftUI(self)
        return controller
    }

    func updateUIViewController(_ controller: TimelineSemanticCollectionController, context _: Context) {
        runtime.controller = controller
        controller.updateFromSwiftUI(self)
    }

    static func dismantleUIViewController(_ controller: TimelineSemanticCollectionController, coordinator _: ()) {
        controller.stop()
    }
}

nonisolated enum TimelineLatestScrollPolicy {
    static func startOffset(distance: CGFloat, destination: CGFloat, minimumOffset: CGFloat, viewportHeight: CGFloat, reduceMotion: Bool) -> CGFloat {
        guard !reduceMotion else { return destination }
        let travel = min(max(0, distance), max(0, viewportHeight))
        return max(minimumOffset, destination - travel)
    }
}

nonisolated struct TimelineLatestScrollSpring {
    var position: CGFloat
    var velocity: CGFloat
    var destination: CGFloat

    mutating func advance(by elapsed: TimeInterval) -> Bool {
        // Analytic critically damped motion stays stable across variable refresh
        // rates and retains velocity when the destination changes.
        let frequency: CGFloat = 20
        let time = CGFloat(max(0, elapsed))
        let displacement = position - destination
        let coefficient = velocity + frequency * displacement
        let decay = exp(-frequency * time)
        position = destination + (displacement + coefficient * time) * decay
        velocity = (velocity - frequency * coefficient * time) * decay
        if abs(position - destination) < 0.5, abs(velocity) < 5 {
            position = destination
            velocity = 0
            return true
        }
        return false
    }
}

private final class TimelineSemanticCollectionLayout: UICollectionViewLayout {
    var frames: [CGRect] = []
    var headerIndices: [Int] = [] {
        didSet { headerIndexSet = Set(headerIndices) }
    }

    private var headerIndexSet = Set<Int>()
    var pinnedHeaderTopInset: CGFloat = 0
    var height: CGFloat = 0

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView?.bounds.width ?? 0, height: height)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let collectionView, collectionView.numberOfSections > 0 else { return [] }
        let itemCount = collectionView.numberOfItems(inSection: 0)
        let top = collectionView.contentOffset.y + pinnedHeaderTopInset
        let pinned = TimelinePinnedDayHeaderGeometry.activeIndex(frames: frames, headers: headerIndices, top: top)
        return frames.indices.compactMap { index in
            guard index < itemCount else { return nil }
            let frame = index == pinned
                ? TimelinePinnedDayHeaderGeometry.frame(at: index, frames: frames, headers: headerIndices, top: top)
                : frames[index]
            guard frame.intersects(rect) else { return nil }
            return attributes(at: index, frame: frame)
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, frames.indices.contains(indexPath.item),
              let collectionView, collectionView.numberOfSections > 0,
              indexPath.item < collectionView.numberOfItems(inSection: 0) else { return nil }
        let top = collectionView.contentOffset.y + pinnedHeaderTopInset
        let frame = headerIndexSet.contains(indexPath.item)
            ? TimelinePinnedDayHeaderGeometry.frame(at: indexPath.item, frames: frames, headers: headerIndices, top: top)
            : frames[indexPath.item]
        return attributes(at: indexPath.item, frame: frame)
    }

    override func shouldInvalidateLayout(forBoundsChange _: CGRect) -> Bool {
        !headerIndices.isEmpty
    }

    private func attributes(at index: Int, frame: CGRect) -> UICollectionViewLayoutAttributes {
        let indexPath = IndexPath(item: index, section: 0)
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = frame
        if headerIndexSet.contains(index) {
            attributes.zIndex = 10
        }
        return attributes
    }
}

@MainActor
final class TimelineSemanticCoverVisibility: ObservableObject {
    @Published private(set) var isVisible: Bool
    private var pendingChange: Task<Void, Never>?

    init(isVisible: Bool) {
        self.isVisible = isVisible
    }

    func setVisible(_ visible: Bool, deferred: Bool = false) {
        pendingChange?.cancel()
        pendingChange = nil
        guard isVisible != visible else { return }
        if deferred {
            pendingChange = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self else { return }
                pendingChange = nil
                isVisible = visible
            }
            return
        }
        isVisible = visible
    }
}

private struct TimelineSemanticObservedVisibility<Content: View>: View {
    @ObservedObject var visibility: TimelineSemanticCoverVisibility
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(visibility.isVisible)
    }
}

/// Keep the logo separate from `image`: only decoded asset pixels may enter
/// handoffImages, and late asset deliveries must still see an empty image slot.
final class TimelineSemanticTransitionImageView: UIImageView {
    let placeholderView = RemmichCoverPlaceholderView(frame: .zero)

    override var image: UIImage? {
        didSet { placeholderView.isHidden = image != nil }
    }

    override init(image: UIImage?) {
        super.init(image: image)
        contentMode = .scaleAspectFill
        placeholderView.isHidden = image != nil
        addSubview(placeholderView)
    }

    func hidePlaceholderForHandoff() {
        placeholderView.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholderView.frame = bounds
        placeholderView.setNeedsLayout()
        placeholderView.layoutIfNeeded()
    }
}

/// Visual effects must retain alpha 1 throughout their ancestor chain. Apply
/// coverage to a mask on the effect itself, which UIKit forwards to its layers.
private final class TimelineHeaderGlassView: UIVisualEffectView {
    private let coverageMask = UIView()
    private(set) var coverage: CGFloat = 0

    override init(effect: UIVisualEffect?) {
        super.init(effect: effect)
        cornerConfiguration = .capsule()
        isHidden = true
        updateCoverageMask()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCoverage(_ value: CGFloat) {
        let next = min(1, max(0, value))
        guard coverage != next else { return }
        coverage = next
        updateCoverageMask()
        isHidden = next == 0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if coverageMask.frame != bounds {
            updateCoverageMask()
        }
    }

    private func updateCoverageMask() {
        coverageMask.frame = bounds
        coverageMask.backgroundColor = UIColor.black.withAlphaComponent(coverage)
        // UIKit copies an effect mask. Reassign it when coverage or size changes.
        mask = coverageMask
    }
}

final class TimelineSemanticCollectionCell: UICollectionViewCell {
    private static let headerHorizontalInset: CGFloat = 16
    private static let headerBackgroundHorizontalPadding: CGFloat = 7
    private static let headerBackgroundVerticalPadding: CGFloat = 3

    private(set) var coverVisibility: TimelineSemanticCoverVisibility?
    var coverAssetID: String?
    var coverImage: UIImage?
    var coverImageAssetID: String?
    private(set) var coverImageRevision: Date?
    var nodeID: String?
    private var hostingController: UIHostingController<AnyView>?
    private let headerTitleGlassView = TimelineHeaderGlassView(effect: UIGlassEffect(style: .regular))
    private let headerCountGlassView = TimelineHeaderGlassView(effect: UIGlassEffect(style: .regular))
    private let headerTitleLabel = UILabel()
    private let headerCountLabel = UILabel()
    private var headerNaturalY: CGFloat?
    private(set) var isPinnedHeader = false
    private(set) var hasContent = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        for glassView in [headerTitleGlassView, headerCountGlassView] {
            glassView.isUserInteractionEnabled = false
            glassView.clipsToBounds = true
            contentView.insertSubview(glassView, at: 0)
        }
        headerTitleLabel.font = .preferredFont(forTextStyle: .headline)
        headerTitleLabel.textColor = .label
        headerTitleLabel.adjustsFontForContentSizeCategory = true
        headerTitleLabel.adjustsFontSizeToFitWidth = true
        headerTitleLabel.minimumScaleFactor = 0.7
        headerCountLabel.font = .preferredFont(forTextStyle: .subheadline)
        headerCountLabel.textColor = .secondaryLabel
        headerCountLabel.adjustsFontForContentSizeCategory = true
        for label in [headerTitleLabel, headerCountLabel] {
            label.isHidden = true
            label.isUserInteractionEnabled = false
            contentView.addSubview(label)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setHostedContent(_ content: some View, parent: UIViewController,
                          coverVisibility: TimelineSemanticCoverVisibility? = nil)
    {
        // The observer belongs to this hosted root, not the reusable UIKit cell.
        // Replacing content must not publish to the outgoing SwiftUI tree while
        // updateUIViewController is synchronously installing a new projection.
        self.coverVisibility = coverVisibility
        headerNaturalY = nil
        headerTitleLabel.isHidden = true
        headerCountLabel.isHidden = true
        headerTitleGlassView.setCoverage(0)
        headerCountGlassView.setCoverage(0)
        isPinnedHeader = false
        clipsToBounds = true
        contentView.clipsToBounds = true
        let root = AnyView(content)
        if let hostingController {
            hostingController.rootView = root
        } else {
            let controller = UIHostingController(rootView: root)
            controller.safeAreaRegions = []
            controller.view.backgroundColor = .clear
            controller.view.clipsToBounds = true
            controller.view.frame = contentView.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            parent.addChild(controller)
            contentView.addSubview(controller.view)
            controller.didMove(toParent: parent)
            hostingController = controller
        }
        hostingController?.view.alpha = 1
        hasContent = true
    }

    func setHeaderContent(title: String, count: String, naturalY: CGFloat, pinned: Bool) {
        hostingController?.rootView = AnyView(EmptyView())
        hostingController?.view.alpha = 0
        coverVisibility = nil
        clipsToBounds = true
        contentView.clipsToBounds = true
        headerTitleLabel.text = title
        headerTitleLabel.isHidden = false
        headerTitleLabel.alpha = 1
        headerCountLabel.text = count
        headerCountLabel.isHidden = false
        headerCountLabel.alpha = 1
        headerNaturalY = naturalY
        isPinnedHeader = pinned
        hasContent = true
        setNeedsLayout()
    }

    func clearContent() {
        contentView.isHidden = false
        hostingController?.rootView = AnyView(EmptyView())
        coverVisibility = nil
        headerNaturalY = nil
        headerTitleLabel.text = nil
        headerTitleLabel.isHidden = true
        headerTitleLabel.alpha = 1
        headerCountLabel.text = nil
        headerCountLabel.isHidden = true
        headerCountLabel.alpha = 1
        headerTitleGlassView.setCoverage(0)
        headerCountGlassView.setCoverage(0)
        isPinnedHeader = false
        hasContent = false
    }

    func setCoverImage(_ image: UIImage, assetID: String, revision: Date) {
        coverImage = image
        coverImageAssetID = assetID
        coverImageRevision = revision
    }

    func clearCoverImage() {
        coverImage = nil
        coverImageAssetID = nil
        coverImageRevision = nil
    }

    var hostedSafeAreaRegions: SafeAreaRegions? {
        hostingController?.safeAreaRegions
    }

    var hostedViewFrame: CGRect? {
        hostingController?.view.frame
    }

    var hostedViewClipsToBounds: Bool {
        hostingController?.view.clipsToBounds == true
    }

    func setHeaderOpacity(_ opacity: CGFloat) {
        if headerNaturalY != nil {
            headerTitleLabel.alpha = opacity
            headerCountLabel.alpha = opacity
        }
    }

    func setHeaderBackgroundOpacity(_ opacity: CGFloat) {
        guard headerNaturalY != nil else { return }
        headerTitleGlassView.setCoverage(opacity)
        headerCountGlassView.setCoverage(opacity)
    }

    func setPresentationVisible(_ visible: Bool, crossfadingMedia: Bool = false) {
        // UICollectionView owns cell alpha and can restore it during layout.
        // Hide the contents so only the moving copy draws until handoff.
        contentView.isHidden = !visible && !(crossfadingMedia && headerNaturalY == nil)
    }

    /// Geometry belongs to the deterministic collection layout. SwiftUI's
    /// hosted GeometryReader must not self-size cells during scrolling.
    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        layoutAttributes
    }

    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        super.apply(layoutAttributes)
        guard let headerNaturalY else { return }
        let pinned = layoutAttributes.frame.minY > headerNaturalY + 0.5
        guard pinned != isPinnedHeader else { return }
        isPinnedHeader = pinned
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if headerNaturalY != nil {
            layoutHeaderLabel(headerCountLabel, glassView: headerCountGlassView, trailing: true)
            layoutHeaderLabel(headerTitleLabel, glassView: headerTitleGlassView, trailing: false)
        }
        hostingController?.view.frame = contentView.bounds
    }

    private func layoutHeaderLabel(_ label: UILabel, glassView: UIVisualEffectView, trailing: Bool) {
        label.font = .preferredFont(forTextStyle: trailing ? .subheadline : .headline)
        let fittingSize = label.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: contentView.bounds.height))
        let available = headerCountLabel.frame.minX - Self.headerHorizontalInset - 2 * Self.headerBackgroundHorizontalPadding - 8
        let labelSize = CGSize(width: trailing ? ceil(fittingSize.width) : min(ceil(fittingSize.width), max(0, available)),
                               height: ceil(fittingSize.height))
        // Align the capsule to the row's top, while keeping taller labels centered to avoid extra clipping.
        let labelTop = min(Self.headerBackgroundVerticalPadding, (contentView.bounds.height - labelSize.height) / 2)
        label.frame = CGRect(
            x: trailing ? contentView.bounds.width - Self.headerHorizontalInset - labelSize.width : Self.headerHorizontalInset,
            y: labelTop,
            width: labelSize.width,
            height: labelSize.height
        )
        glassView.frame = label.frame.insetBy(
            dx: -Self.headerBackgroundHorizontalPadding,
            dy: -Self.headerBackgroundVerticalPadding
        )
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearContent()
        coverAssetID = nil
        clearCoverImage()
        nodeID = nil
        isAccessibilityElement = false
        accessibilityLabel = nil
        accessibilityIdentifier = nil
        accessibilityTraits = []
        alpha = 1
        clipsToBounds = true
        contentView.clipsToBounds = true
    }

    isolated deinit {
        hostingController?.willMove(toParent: nil)
        hostingController?.view.removeFromSuperview()
        hostingController?.removeFromParent()
    }
}

nonisolated enum TimelineSemanticTransitionPolicy {
    static let reflowDuration: TimeInterval = 0.35

    /// A wrapping tile crosses its siblings horizontally. Keep the longest
    /// crossings in front in both directions, with each badge just above its tile.
    static func elevation(from start: CGRect, to end: CGRect, badge: Bool) -> CGFloat {
        (abs(end.midX - start.midX) * 100).rounded() * 2 + (badge ? 1 : 0)
    }

    static let sourceLimit = 64
    static let sourceOverscan: CGFloat = 0.15
    static let warmLimit = 64

    static func sourceIndexes(
        items: [TimelineSemanticProjection.Item],
        viewport: CGRect,
        focus: CGPoint
    ) -> [Int] {
        let area = viewport.insetBy(dx: 0, dy: -viewport.height * sourceOverscan)
        let candidates = items.enumerated().filter {
            !$0.element.isHeader && $0.element.frame.intersects(area)
        }
        let visible = candidates.filter { $0.element.frame.intersects(viewport) }
        let visibleIndexes = Set(visible.map(\.offset))
        let overscan = candidates.filter { !visibleIndexes.contains($0.offset) }.sorted {
            hypot($0.element.frame.midX - focus.x, $0.element.frame.midY - focus.y)
                < hypot($1.element.frame.midX - focus.x, $1.element.frame.midY - focus.y)
        }
        return Array((visible + overscan).prefix(max(sourceLimit, visible.count)).map(\.offset))
    }

    static func warmIndexes(
        items: [TimelineSemanticProjection.Item],
        area: CGRect,
        focus: CGPoint
    ) -> [Int] {
        items.enumerated().filter {
            !$0.element.isHeader && $0.element.frame.intersects(area)
        }.sorted {
            hypot($0.element.frame.midX - focus.x, $0.element.frame.midY - focus.y)
                < hypot($1.element.frame.midX - focus.x, $1.element.frame.midY - focus.y)
        }.prefix(warmLimit).map(\.offset)
    }
}

@MainActor
final class TimelineSemanticCollectionController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
    private static let signposter = OSSignposter(subsystem: "io.github.ender-wang.Remmich", category: "SemanticZoom")
    private var input: TimelineSemanticCollectionView?
    private var deferredInput: TimelineSemanticCollectionView?
    private var catalog: TimelineSemanticCatalog?
    private var revision: UInt64?
    private var scale: TimelineSemanticScale = .square
    private var projection: TimelineSemanticProjection?
    private var completeProjections: [TimelineSemanticScale: CompleteProjection] = [:]

    private struct CompleteProjection {
        let projection: TimelineSemanticProjection
        let verticalItems: [Int]

        init(_ projection: TimelineSemanticProjection) {
            self.projection = projection
            let indexes = projection.items.indices.filter { !projection.items[$0].isHeader }
            verticalItems = projection.scale.isAssets ? indexes : indexes.sorted {
                projection.items[$0].frame.midY < projection.items[$1].frame.midY
            }
        }

        func nearest(to y: CGFloat) -> TimelineSemanticProjection.Item? {
            guard !verticalItems.isEmpty else { return nil }
            var low = 0
            var high = verticalItems.count
            while low < high {
                let middle = (low + high) / 2
                if projection.items[verticalItems[middle]].frame.midY < y {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            return [max(0, low - 1), min(low, verticalItems.count - 1)].map {
                projection.items[verticalItems[$0]]
            }.min { abs($0.frame.midY - y) < abs($1.frame.midY - y) }
        }
    }

    private let layout = TimelineSemanticCollectionLayout()
    private var collection: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var lastSize = CGSize.zero
    private var lastOffset: CGFloat = 0
    private var lastLatestRequest = 0
    private var latestScrollSpring: TimelineLatestScrollSpring?
    private var latestScrollDisplayLink: CADisplayLink?
    private var startupPhotoDisplayLink: CADisplayLink?
    private var startupPhotoDisplayTicks = 0
    private var latestScrollTimestamp: CFTimeInterval?
    private var scrollSampleTimestamp: CFTimeInterval?
    private var scrollVelocity: CGFloat = 0
    private var lastVisibleIDs = Set<String>()
    private var gesture: TimelineSemanticZoomGesture?
    private var pinchCentroid = CGPoint.zero
    private var target: TimelineSemanticProjection?
    private var focusAssetIndex = 0
    private var preGroupingAnchor: TimelineRootReturnAnchor?
    private var pendingRootReturn: TimelineRootReturnAnchor?
    private var isUpdatingSwiftUI = false
    private var targetOffset: CGFloat = 0
    private var layoutAnchor: (id: String, viewportY: CGFloat)?
    private var reflowOrigin: TimelineSemanticProjection?
    private var reflowStart: CGFloat = 0
    private var renderedProgress: CGFloat = 0
    private var densityHint: UIView?
    private(set) var animator: UIViewPropertyAnimator?
    private var transitionSurface: UIView?
    private var transitionMediaSurface: UIView?
    private var transitionItems: [TransitionItem] = []
    private var transitionHostingControllers: [UIViewController] = []
    private var transitionHostingControllerPool: [UIHostingController<AnyView>] = []
    private var transitionHostingControllerCursor = 0
    private var transitionChromeControllers: [TransitionChromeKey: UIHostingController<AnyView>] = [:]
    private var transitionChromeKeysInUse = Set<TransitionChromeKey>()
    private var transitionChromeWarmTask: Task<Void, Never>?
    private var transitionChromeWarmGeneration: UInt64 = 0
    private(set) var windowExpansionTask: Task<Void, Never>?
    private var olderExpansionRearmOffset: CGFloat?
    private var newerExpansionRearmOffset: CGFloat?
    private var handoffImages: [String: UIImage] = [:]
    private var openingThumbnails: [String: UIImage] = [:]
    private var representativeAssets: [String: Int] = [:]
    private var isInstalling = false
    private(set) var installationCount = 0
    private var isExpanding = false
    private var hiddenThumbnailID: String?
    private var hiddenLivePhotoID: String?
    private var loadOlderTask: Task<Void, Never>?
    private var viewportTask: Task<Void, Never>?
    private var transitionWarmTask: Task<Void, Never>?
    private var itemIndexes: [String: Int] = [:]
    private var lastPublishedTarget: MediaPixelSize?
    private var lastPublishedScale: TimelineSemanticScale?
    private var transitionPrefetcher: ImagePrefetcher?
    private var warmPipeline: ImagePipeline?
    private var warmedRequests: [MediaRequestDescriptor: ImageRequest] = [:]
    private var localTransitionTasks: [Task<Void, Never>] = []
    private var isPresentationCrossfading = false

    private var showsRankedResults: Bool {
        catalog?.preservesSearchRanking == true
    }

    private struct TransitionItem {
        let view: UIView
        let start: CGRect
        var end: CGRect
        let incoming: Bool
        let disappears: Bool
        let startRadius: CGFloat
        let endRadius: CGFloat
        var isChrome = false
        var assetID: String?
        var usesLayerTransform = false
        var relayoutsContent = false
        var startHeaderAppearance: HeaderAppearance?
        var endHeaderAppearance: HeaderAppearance?
    }

    private struct HeaderAppearance {
        let opacity: CGFloat
        let backgroundOpacity: CGFloat
    }

    private struct TransitionChromeKey: Hashable {
        let role: String
        let identity: String
        let signature: String
        let widthPixels: Int
        let heightPixels: Int
        let interfaceStyle: Int
        let contentSizeCategory: String
    }

    private struct TransitionChromePlan {
        let key: TransitionChromeKey
        let content: AnyView
        let size: CGSize
    }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.backgroundColor = .clear
        collection.contentInsetAdjustmentBehavior = .never
        collection.automaticallyAdjustsScrollIndicatorInsets = false
        collection.alwaysBounceVertical = true
        collection.delegate = self
        collection.register(TimelineSemanticCollectionCell.self, forCellWithReuseIdentifier: "semantic")
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collection) { [weak self] collection, path, _ in
            self?.collectionView(collection, cellForItemAt: path)
        }
        view.addSubview(collection)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        pinch.name = "timeline-semantic-pinch"
        pinch.cancelsTouchesInView = true
        collection.addGestureRecognizer(pinch)
        collection.panGestureRecognizer.maximumNumberOfTouches = 1
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(self, action: #selector(refreshRequested), for: .valueChanged)
        collection.refreshControl = refreshControl
        collection.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Show Fewer Items", target: self, selector: #selector(coarsen)),
            UIAccessibilityCustomAction(name: "Show More Items", target: self, selector: #selector(refine)),
        ]
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: TimelineSemanticCollectionController, _: UITraitCollection) in
            controller.rebuildForAppearance()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(applicationWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(receivedMemoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleStartupPhotoDisplayCheck()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.width > 0, view.bounds.height > 0 else { return }
        let changed = lastSize != view.bounds.size
        guard changed else { return }
        layoutAnchor = nil
        densityHint?.removeFromSuperview()
        cancelLatestScroll()
        let focus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        let focusY = focus.map { $0.frame.midY - collection.contentOffset.y }
        let sourceHeight = max(1, collection.bounds.height)
        let wasAtLatest = isAtLatest
        let wasAtTop = collection.contentOffset.y <= -collection.contentInset.top + 1
        collection.frame = view.bounds
        gesture = nil
        completePresentationCleanup()
        lastSize = view.bounds.size
        completeProjections.removeAll()
        guard let catalog else { return }
        if let anchor = pendingRootReturn, scale.isAssets, input?.canApplyBrowsingPosition == true,
           let asset = catalog.assetIndexes[anchor.assetID]
        {
            install(makeProjection(scale: scale, focus: asset), focusing: asset,
                    viewportY: anchor.viewportFraction * collection.bounds.height,
                    latest: anchor.atLatest, alignTop: anchor.atTop && !anchor.atLatest)
            pendingRootReturn = nil
            return
        }
        let asset = focus.map(representativeIndex) ?? (showsRankedResults ? 0 : max(0, catalog.assets.count - 1))
        let next = makeProjection(scale: scale, focus: asset)
        install(next, focusing: asset, viewportY: focusY.map { $0 / sourceHeight * view.bounds.height },
                latest: !showsRankedResults && (focus == nil || wasAtLatest),
                alignTop: showsRankedResults ? focus == nil || wasAtTop : wasAtTop && !wasAtLatest)
        if catalog.assets.isEmpty {
            loadOlderIfNeeded()
        }
    }

    private func rebuildForAppearance() {
        guard catalog != nil, lastSize.width > 0 else { return }
        completeProjections.removeAll()
        interrupted()
        let focus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        let asset = focus.map(representativeIndex) ?? (showsRankedResults ? 0 : max(0, catalog!.assets.count - 1))
        let wasAtTop = collection.contentOffset.y <= -collection.contentInset.top + 1
        install(makeProjection(scale: scale, focus: asset), focusing: asset,
                viewportY: focus.map { $0.frame.midY - collection.contentOffset.y },
                latest: !showsRankedResults && isAtLatest, alignTop: wasAtTop && (showsRankedResults || !isAtLatest))
    }

    func updateFromSwiftUI(_ value: TimelineSemanticCollectionView) {
        isUpdatingSwiftUI = true
        defer { isUpdatingSwiftUI = false }
        update(value)
    }

    func update(_ value: TimelineSemanticCollectionView) {
        loadViewIfNeeded()
        if gesture != nil || animator != nil {
            deferredInput = value
            if reflowOrigin != nil, animator != nil, value.revision != revision, value.scale == input?.scale {
                deferredInput?.scale = scale
            }
            if !value.isActive {
                interrupted()
            }
            return
        }
        let previous = input
        let completesOpeningWindow = previous?.isOpeningWindow == true && !value.isOpeningWindow
        if completesOpeningWindow, value.isActive, collection.isDragging || collection.isDecelerating {
            deferredInput = value
            return
        }
        if completesOpeningWindow {
            if scale == value.scale, scale.isAssets, previous?.runtime === value.runtime, previous?.media === value.media {
                retainOpeningThumbnails(in: value.catalog)
            }
            deferredInput = nil
        }
        defer {
            if completesOpeningWindow {
                openingThumbnails.removeAll()
            }
        }
        input = value
        if previous == nil, pendingRootReturn == nil {
            if value.scopedVisibility != nil {
                collection.refreshControl = nil
            }
            if value.catalog.preservesSearchRanking {
                collection.keyboardDismissMode = .onDrag
                collection.refreshControl = nil
            } else {
                pendingRootReturn = value.runtime.browsingAnchor
            }
        }
        if let position = value.runtime.pendingBrowsingPosition, value.canApplyBrowsingPosition, value.scale.isAssets,
           !value.catalog.assets.isEmpty
        {
            if pendingRootReturn == nil, value.catalog.assetIndexes[position.assetID] != nil {
                pendingRootReturn = .init(assetID: position.assetID, viewportFraction: position.viewportFraction,
                                          atLatest: false, atTop: false)
                if value.isActive {
                    value.runtime.pendingBrowsingPosition = nil
                }
            } else if value.isActive, !value.isOpeningWindow {
                value.runtime.pendingBrowsingPosition = nil
            }
        }
        if pendingRootReturn == nil, let previous, revision == value.revision, scale == value.scale,
           previous.isOpeningWindow == value.isOpeningWindow,
           previous.isActive == value.isActive, previous.canRevealThumbnails == value.canRevealThumbnails,
           previous.latestRequest == value.latestRequest,
           previous.hiddenThumbnailID == value.hiddenThumbnailID, previous.hiddenLivePhotoID == value.hiddenLivePhotoID,
           previous.additionalHiddenThumbnailIDs == value.additionalHiddenThumbnailIDs,
           previous.additionalHiddenBadgeIDs == value.additionalHiddenBadgeIDs,
           abs(previous.bottomClearance - value.bottomClearance) < 0.5,
           abs(previous.topClearance - value.topClearance) < 0.5,
           abs((previous.pinnedHeaderTopClearance ?? previous.topClearance)
               - (value.pinnedHeaderTopClearance ?? value.topClearance)) < 0.5,
           previous.media === value.media
        {
            publishNearingEnd()
            return
        }
        collection.isUserInteractionEnabled = value.isActive
        collection.accessibilityElementsHidden = !value.isActive
        let oldFocus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        let oldFocusID = oldFocus.flatMap { item in catalog.map { $0.assets[representativeIndex(item)].id } }
        let focusY = oldFocus.map { $0.frame.midY - collection.contentOffset.y }
        let ranked = value.catalog.preservesSearchRanking
        let isLatestWindow = !completesOpeningWindow || previous?.catalog.assets.last?.id == value.catalog.assets.last?.id
        let latest = !ranked && (projection == nil || (isLatestWindow && isAtLatest))
        let wasAtTop = collection.contentOffset.y <= -collection.contentInset.top + 1
        let needsCatalog = revision != value.revision || completesOpeningWindow
        if needsCatalog {
            completeProjections.removeAll()
        }
        catalog = value.catalog
        revision = value.revision
        let needsScale = scale != value.scale
        let bottomInsetChanged = abs(collection.contentInset.bottom - value.bottomClearance) > 0.5
        if bottomInsetChanged {
            completeProjections.removeAll()
        }
        let topInsetChanged = abs(collection.contentInset.top - value.topClearance) > 0.5
        let pinnedInset = value.pinnedHeaderTopClearance ?? value.topClearance
        let pinnedInsetChanged = abs(layout.pinnedHeaderTopInset - pinnedInset) > 0.5
        let latestRequested = value.latestRequest != lastLatestRequest
        lastLatestRequest = value.latestRequest
        let jumpToLatest = latestRequested && value.isActive && (previous != nil || pendingRootReturn == nil)
        if jumpToLatest || pendingRootReturn != nil || previous?.runtime !== value.runtime || !value.scale.isAssets {
            layoutAnchor = nil
        }
        if !jumpToLatest, needsCatalog || needsScale || bottomInsetChanged || !value.isActive {
            cancelLatestScroll()
        }
        let oldOffsetY = collection.contentOffset.y
        let oldBottomGap = max(0, layout.height - oldOffsetY - collection.bounds.height + collection.contentInset.bottom)
        isInstalling = true
        collection.contentInset = UIEdgeInsets(top: value.topClearance, left: 0, bottom: value.bottomClearance, right: 0)
        layout.pinnedHeaderTopInset = pinnedInset
        collection.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: value.topClearance + (ranked ? TimelineSemanticProjection.searchTopPadding : 0),
            left: 0,
            bottom: value.bottomClearance + TimelineSemanticProjection.bottomPadding,
            right: 0
        )
        if (topInsetChanged || pinnedInsetChanged) && !bottomInsetChanged {
            if ranked, let projection {
                layout.height = contentHeight(for: projection.height)
            }
            let preservedOffset = ranked ? min(max(oldOffsetY, -value.topClearance), maximumOffset(for: layout.height)) : oldOffsetY
            collection.contentOffset.y = wasAtTop && !latest ? -value.topClearance : preservedOffset
            lastOffset = collection.contentOffset.y
            layout.invalidateLayout()
        }
        isInstalling = false
        if topInsetChanged || pinnedInsetChanged {
            updateVisibleHeaderAppearances()
        }
        let projectionMissing = projection == nil
        let switchesLayout = needsScale && scale.isAssets && value.scale.isAssets
        if switchesLayout, needsCatalog, value.isActive, !jumpToLatest, pendingRootReturn == nil {
            captureLayoutAnchor()
        }
        if switchesLayout, !needsCatalog,
           previous?.isActive == true, value.isActive, let oldFocus,
           pendingRootReturn == nil, !jumpToLatest
        {
            pinchCentroid = CGPoint(x: collection.bounds.width / 2, y: collection.bounds.height / 2)
            focusAssetIndex = representativeIndex(oldFocus)
            prepareTransition(to: value.scale)
            settle(commit: true, notify: false)
        }
        scale = value.scale
        if needsCatalog || needsScale {
            representativeAssets = [:]
        }
        // A latest request can arrive in the same SwiftUI transaction as a new
        // catalog. Build its final destination once instead of installing the
        // old focus and immediately replacing it with the newest window.
        if let anchor = pendingRootReturn, scale.isAssets, value.isActive, !value.catalog.assets.isEmpty,
           value.catalog.assetIndexes[anchor.assetID] == nil
        {
            pendingRootReturn = preGroupingAnchor.flatMap {
                value.catalog.assetIndexes[$0.assetID] != nil ? $0 : nil
            }
        }
        if let anchor = pendingRootReturn, scale.isAssets, value.canApplyBrowsingPosition,
           let focus = value.catalog.assetIndexes[anchor.assetID], lastSize.width > 0
        {
            install(makeProjection(scale: scale, focus: focus), focusing: focus,
                    viewportY: anchor.viewportFraction * collection.bounds.height,
                    latest: anchor.atLatest, refreshContents: needsCatalog,
                    alignTop: anchor.atTop && !anchor.atLatest && !completesOpeningWindow)
            pendingRootReturn = nil
        } else if jumpToLatest {
            pendingRootReturn = nil
            if latestScrollSpring != nil, !needsCatalog, !needsScale {
                // The same running spring already targets latest. Repeated
                // retaps must not reinstall its window or reset its velocity.
            } else if lastSize.width > 0 {
                let velocity = latestScrollSpring?.velocity
                    ?? (scrollSampleTimestamp.map { CACurrentMediaTime() - $0 < 0.15 } == true ? scrollVelocity : 0)
                cancelLatestScroll()
                let focus = max(0, value.catalog.assets.count - 1)
                install(makeProjection(scale: scale, focus: focus), focusing: focus, viewportY: nil, latest: true,
                        refreshContents: needsCatalog)
                if previous != nil {
                    settleLatestScroll(distance: needsCatalog || needsScale ? collection.bounds.height : oldBottomGap, velocity: velocity)
                }
            }
        } else if needsCatalog || projection?.scale != scale || (bottomInsetChanged && reflowOrigin == nil) {
            let reference = layoutAnchor.flatMap { value.catalog.assetIndexes[$0.id] }
            let focus = reference ?? oldFocusID.flatMap { value.catalog.assetIndexes[$0] } ?? (ranked ? 0 : max(0, value.catalog.assets.count - 1))
            if lastSize.width > 0 {
                install(makeProjection(scale: scale, focus: focus, range: needsCatalog || needsScale || projectionMissing ? nil : projection?.nodeRange),
                        focusing: focus, viewportY: focusY, latest: latest && !needsScale,
                        refreshContents: needsCatalog, alignTop: wasAtTop && !latest && !needsScale && !completesOpeningWindow,
                        anchored: reference != nil)
            }
        }
        if hiddenThumbnailID != value.hiddenThumbnailID || hiddenLivePhotoID != value.hiddenLivePhotoID
            || previous?.additionalHiddenThumbnailIDs != value.additionalHiddenThumbnailIDs
            || previous?.additionalHiddenBadgeIDs != value.additionalHiddenBadgeIDs
        {
            hiddenThumbnailID = value.hiddenThumbnailID
            hiddenLivePhotoID = value.hiddenLivePhotoID
            for path in collection.indexPathsForVisibleItems {
                configure(path)
            }
        }
        if previous?.isActive != value.isActive || previous?.canRevealThumbnails != value.canRevealThumbnails {
            for path in collection.indexPathsForVisibleItems {
                configure(path)
            }
            if previous?.isActive != value.isActive, value.isActive {
                publishViewport()
                scheduleStartupPhotoDisplayCheck()
            }
        }
        if topInsetChanged, !bottomInsetChanged {
            publishViewport()
        }
        publishNearingEnd()
    }

    private var isAtLatest: Bool {
        guard let projection, let catalog else { return true }
        return projection.nodeRange.upperBound == catalog.count(at: scale)
            && layout.height - collection.contentOffset.y - collection.bounds.height + collection.contentInset.bottom < 24
    }

    private func settleLatestScroll(distance: CGFloat, velocity: CGFloat) {
        let destination = collection.contentOffset
        let start = TimelineLatestScrollPolicy.startOffset(
            distance: distance, destination: destination.y, minimumOffset: -collection.contentInset.top,
            viewportHeight: collection.bounds.height,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        guard destination.y - start > 1 else { return }
        // Only the destination window is materialized. Settle through its last
        // viewport instead of scrolling through unmaterialized history.
        isInstalling = true
        collection.setContentOffset(CGPoint(x: destination.x, y: start), animated: false)
        collection.layoutIfNeeded()
        lastOffset = start
        scrollSampleTimestamp = nil
        isInstalling = false
        latestScrollSpring = .init(position: start, velocity: velocity, destination: destination.y)
        latestScrollTimestamp = nil
        let link = CADisplayLink(target: self, selector: #selector(advanceLatestScroll(_:)))
        latestScrollDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    private func cancelLatestScroll() {
        latestScrollDisplayLink?.invalidate()
        latestScrollDisplayLink = nil
        latestScrollSpring = nil
        latestScrollTimestamp = nil
    }

    @objc private func advanceLatestScroll(_ link: CADisplayLink) {
        guard var spring = latestScrollSpring, input?.isActive == true,
              !collection.isTracking, !collection.isDragging else { cancelLatestScroll(); return }
        if UIAccessibility.isReduceMotionEnabled {
            cancelLatestScroll()
            collection.setContentOffset(CGPoint(x: 0, y: spring.destination), animated: false)
            publishScrollGestureBoundary()
            publishViewport()
            return
        }
        let elapsed = latestScrollTimestamp.map { link.timestamp - $0 } ?? link.duration
        latestScrollTimestamp = link.timestamp
        let finished = spring.advance(by: elapsed)
        let bounded = min(max(-collection.contentInset.top, spring.position),
                          max(0, layout.height - collection.bounds.height + collection.contentInset.bottom))
        if bounded != spring.position {
            spring.position = bounded
            spring.velocity = 0
        }
        latestScrollSpring = spring
        collection.setContentOffset(CGPoint(x: 0, y: spring.position), animated: false)
        if finished {
            cancelLatestScroll()
            scrollVelocity = 0
            publishScrollGestureBoundary()
            publishViewport()
        }
    }

    private func makeProjection(scale: TimelineSemanticScale, focus: Int, range: Range<Int>? = nil) -> TimelineSemanticProjection {
        let interval = Self.signposter.beginInterval("ProjectionBuild", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("ProjectionBuild", interval) }
        return completeProjection(at: scale).window(
            catalog: catalog!, focusAssetIndex: focus, size: lastSize,
            isPhone: traitCollection.userInterfaceIdiom == .phone, requestedRange: range
        )
    }

    private func completeProjection(at scale: TimelineSemanticScale) -> TimelineSemanticProjection {
        if let cached = completeProjections[scale] {
            return cached.projection
        }
        let projection = TimelineSemanticProjection.complete(
            catalog: catalog!, scale: scale, size: lastSize,
            isPhone: traitCollection.userInterfaceIdiom == .phone,
            dark: traitCollection.userInterfaceStyle == .dark
        )
        let complete = showsRankedResults ? projection
            : projection.bottomAligned(minimumHeight: max(0, collection.bounds.height - collection.contentInset.bottom))
        // Keep the active and neighboring scales warm without retaining every
        // full-library asset layout after traversing the zoom ladder.
        if completeProjections.count >= 3,
           let furthest = completeProjections.keys.max(by: {
               abs($0.rawValue - self.scale.rawValue) < abs($1.rawValue - self.scale.rawValue)
           })
        {
            completeProjections.removeValue(forKey: furthest)
        }
        completeProjections[scale] = CompleteProjection(complete)
        return complete
    }

    private func contentHeight(for projectionHeight: CGFloat) -> CGFloat {
        let top = showsRankedResults ? collection.contentInset.top : 0
        return max(projectionHeight, collection.bounds.height - top - collection.contentInset.bottom)
    }

    private func maximumOffset(for contentHeight: CGFloat) -> CGFloat {
        let minimum = showsRankedResults ? -collection.contentInset.top : 0
        return max(minimum, contentHeight - collection.bounds.height + collection.contentInset.bottom)
    }

    private func offset(for next: TimelineSemanticProjection, focus: Int, viewportY: CGFloat?, latest: Bool) -> CGFloat {
        let maximum = maximumOffset(for: contentHeight(for: next.height))
        guard !latest, let item = next.items.first(where: { !$0.isHeader && $0.assetRange.contains(focus) }) else { return maximum }
        return min(maximum, max(-collection.contentInset.top, item.frame.midY - (viewportY ?? collection.bounds.height / 2)))
    }

    private func captureLayoutAnchor() {
        guard let projection, let catalog else { return }
        if let layoutAnchor, catalog.assetIndexes[layoutAnchor.id] != nil { return }
        collection.layoutIfNeeded()
        let top = collection.bounds.minY + layout.pinnedHeaderTopInset
        let cells = collection.indexPathsForVisibleItems.compactMap { path -> (String, CGRect)? in
            guard projection.items.indices.contains(path.item), !projection.items[path.item].isHeader,
                  let cell = collection.cellForItem(at: path), cell.frame.maxY > top else { return nil }
            return (projection.items[path.item].id, cell.frame)
        }
        if let first = cells.min(by: { ($0.1.minY, $0.1.minX) < ($1.1.minY, $1.1.minX) }) {
            layoutAnchor = (first.0, first.1.minY - collection.bounds.minY)
        }
    }

    private func anchoredOffset(in next: TimelineSemanticProjection) -> CGFloat? {
        guard let layoutAnchor, let item = next.items.first(where: { $0.id == layoutAnchor.id }) else { return nil }
        return min(maximumOffset(for: contentHeight(for: next.height)),
                   max(-collection.contentInset.top, item.frame.minY - layoutAnchor.viewportY))
    }

    private func correctLayoutAnchor() {
        guard let layoutAnchor, let index = itemIndexes[layoutAnchor.id] else { return }
        let path = IndexPath(item: index, section: 0)
        guard let frame = collection.cellForItem(at: path)?.frame ?? collection.layoutAttributesForItem(at: path)?.frame else { return }
        let y = min(maximumOffset(for: layout.height), max(-collection.contentInset.top, frame.minY - layoutAnchor.viewportY))
        guard abs(y - collection.bounds.minY) >= 0.5 / max(1, traitCollection.displayScale) else { return }
        collection.contentOffset.y = y
        collection.layoutIfNeeded()
    }

    private func install(_ next: TimelineSemanticProjection, focusing focus: Int, viewportY: CGFloat?, latest: Bool,
                         refreshContents: Bool = false, alignTop: Bool = false, anchored: Bool = false)
    {
        if !next.scale.isAssets {
            captureRootReturnOrigin()
        }
        installationCount += 1
        let interval = Self.signposter.beginInterval("CollectionInstall", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("CollectionInstall", interval) }
        isInstalling = true
        let oldScale = projection?.scale
        let replaceScaleBehindTransition = oldScale != nil && oldScale != next.scale && transitionSurface != nil
        let oldIDs = Set(dataSource.snapshot().itemIdentifiers)
        if oldScale != next.scale || refreshContents {
            olderExpansionRearmOffset = nil
            newerExpansionRearmOffset = nil
        }
        projection = next
        collection.accessibilityValue = next.scale.isAssets ? densityDescription(for: next.scale) : nil
        itemIndexes = Dictionary(uniqueKeysWithValues: next.items.enumerated().map { ($0.element.id, $0.offset) })
        scale = next.scale
        layout.frames = next.items.map(\.frame)
        layout.headerIndices = next.scale.isAssets ? next.items.indices.filter { next.items[$0].isHeader } : []
        layout.height = contentHeight(for: next.height)
        let y = (anchored ? anchoredOffset(in: next) : nil)
            ?? (alignTop ? -collection.contentInset.top : offset(for: next, focus: focus, viewportY: viewportY, latest: latest))
        UIView.performWithoutAnimation {
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            let ids = next.items.map(\.id)
            snapshot.appendItems(ids)
            let applyInterval = Self.signposter.beginInterval("SnapshotApply", id: Self.signposter.makeSignpostID())
            if replaceScaleBehindTransition {
                // The transition surface already owns the visible pixels. A
                // full scale change replaces its item identities, so avoid
                // diffable batch rebasing of cells that cannot be reused.
                dataSource.applySnapshotUsingReloadData(snapshot)
            } else {
                dataSource.apply(snapshot, animatingDifferences: false)
            }
            Self.signposter.endInterval("SnapshotApply", applyInterval)
            let layoutInterval = Self.signposter.beginInterval("CollectionLayout", id: Self.signposter.makeSignpostID())
            layout.invalidateLayout()
            collection.contentOffset = CGPoint(x: 0, y: y)
            collection.layoutIfNeeded()
            if anchored {
                correctLayoutAnchor()
            }
            Self.signposter.endInterval("CollectionLayout", layoutInterval)
            if !replaceScaleBehindTransition, oldScale != next.scale || refreshContents {
                let configureInterval = Self.signposter.beginInterval("VisibleCellConfigure", id: Self.signposter.makeSignpostID())
                for path in collection.indexPathsForVisibleItems {
                    if let id = dataSource.itemIdentifier(for: path), oldIDs.contains(id) {
                        configure(path)
                    }
                }
                Self.signposter.endInterval("VisibleCellConfigure", configureInterval)
            }
        }
        lastOffset = collection.contentOffset.y
        isInstalling = false
        updateVisibleHeaderAppearances()
        let viewportInterval = Self.signposter.beginInterval("ViewportPublish", id: Self.signposter.makeSignpostID())
        publishViewport()
        Self.signposter.endInterval("ViewportPublish", viewportInterval)
    }

    func collectionView(_: UICollectionView, numberOfItemsInSection _: Int) -> Int {
        projection?.items.count ?? 0
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "semantic", for: indexPath)
        configure(indexPath, cell: cell as? TimelineSemanticCollectionCell)
        return cell
    }

    private func retainOpeningThumbnails(in catalog: TimelineSemanticCatalog) {
        // Installing the full projection rebases the scroll coordinates and
        // can recycle visible hosts even though their screen positions match.
        for case let cell as TimelineSemanticCollectionCell in collection.visibleCells {
            guard let assetID = cell.coverAssetID, cell.coverImageAssetID == assetID,
                  let index = catalog.assetIndexes[assetID],
                  cell.coverImageRevision == catalog.assets[index].thumbnailRevision,
                  let image = cell.coverImage else { continue }
            openingThumbnails[assetID] = image
        }
    }

    private func configure(_ path: IndexPath, cell supplied: TimelineSemanticCollectionCell? = nil) {
        guard let input, let catalog, let projection, projection.items.indices.contains(path.item),
              let cell = supplied ?? collection.cellForItem(at: path) as? TimelineSemanticCollectionCell else { return }
        let item = projection.items[path.item]
        if cell.nodeID != item.id {
            cell.clearCoverImage()
        }
        cell.contentView.isUserInteractionEnabled = true
        cell.clipsToBounds = true
        cell.contentView.clipsToBounds = true
        cell.isAccessibilityElement = false
        cell.accessibilityIdentifier = nil
        cell.accessibilityLabel = nil
        cell.accessibilityTraits = []
        cell.nodeID = item.id
        let assetIndex = representativeIndex(item)
        let asset = catalog.assets[assetIndex]
        let coversVisible = input.isActive && gesture == nil && transitionSurface == nil
        if item.isHeader {
            let displayedY = layout.layoutAttributesForItem(at: path)?.frame.minY ?? item.frame.minY
            let initiallyPinned = displayedY > item.frame.minY + 0.5
            cell.setHeaderContent(
                title: dayHeaderTitle(item, catalog: catalog),
                count: "\(item.assetRange.count.formatted()) items",
                naturalY: item.frame.minY,
                pinned: initiallyPinned
            )
            cell.setHeaderOpacity(headerOpacity(at: path.item))
            cell.setHeaderBackgroundOpacity(headerBackgroundOpacity(at: path.item))
        } else if scale.isAssets {
            cell.coverAssetID = asset.id
            let openingImage = openingThumbnails[asset.id]
            if let openingImage {
                cell.setCoverImage(openingImage, assetID: asset.id, revision: asset.thumbnailRevision)
            } else if cell.coverImageRevision != asset.thumbnailRevision {
                cell.clearCoverImage()
            }
            cell.setHostedContent(
                TimelineAssetThumbnail(asset: asset, media: input.media,
                                       assetLayout: projection.scale == .square ? .square : .naturalAspect,
                                       requestSide: thumbnailSide(in: item.frame),
                                       visibilityChanged: input.scopedVisibility ?? { _, _ in },
                                       viewportChanged: input.scopedViewport ?? { _, _ in },
                                       transitionNamespace: input.namespace,
                                       assetSelected: { [weak self] selected in
                                           guard self?.gesture == nil, self?.animator == nil else { return }
                                           if catalog.preservesSearchRanking {
                                               input.selectAsset(selected, catalog.assets)
                                           } else {
                                               input.selectAsset(selected, Array(catalog.assets[max(0, assetIndex - 80) ..< min(catalog.assets.count, assetIndex + 81)].reversed()))
                                           }
                                       },
                                       placeholderImage: openingImage ?? handoffImages[item.id],
                                       revealsImageOnLoad: transitionSurface == nil && gesture == nil,
                                       imageLoaded: { [weak self, weak cell] image in
                                           guard let self, let cell, cell.nodeID == item.id, cell.coverAssetID == asset.id,
                                                 let currentCatalog = self.catalog, let index = currentCatalog.assetIndexes[asset.id],
                                                 currentCatalog.assets[index].thumbnailRevision == asset.thumbnailRevision else { return }
                                           cell.setCoverImage(image, assetID: asset.id, revision: asset.thumbnailRevision)
                                           if reflowOrigin != nil, let surface = transitionSurface,
                                              let tile = transitionItems.first(where: { $0.assetID == asset.id })?.view as? UIImageView
                                           {
                                               fillTransitionImage(image, into: tile, destinationID: asset.id, surface: surface)
                                           }
                                           scheduleStartupPhotoDisplayCheck()
                                       },
                                       hiddenLivePhotoBadgeAssetID: input.hiddenLivePhotoID,
                                       hiddenReturningThumbnailAssetID: input.hiddenThumbnailID)
                    .environment(\.scopedAssetTransitionContext, input.scopedContext)
                    .environment(\.timelineHiddenSourceAssetIDs, input.additionalHiddenThumbnailIDs)
                    .environment(\.timelineHiddenBadgeAssetIDs, input.additionalHiddenBadgeIDs)
                    .environment(\.thumbnailRevealsActive, input.canRevealThumbnails ?? input.isActive)
                    .environment(\.timelineAssetPreviewAction, TimelineAssetPreviewAction { [weak self] asset, image, _ in
                        guard let self, gesture == nil, animator == nil,
                              let input = self.input, input.isActive else { return }
                        input.previewAsset?.open(asset, image, Array(catalog.assets[max(0, assetIndex - 80) ..< min(catalog.assets.count, assetIndex + 81)].reversed()))
                    }),
                parent: self
            )
        } else {
            let group = catalog.groups[scale]![item.nodeIndex]
            let coverCount = min(TimelineGroupedCatalogEntry.coverLimit, item.assetRange.count)
            var covers = (0 ..< coverCount).map { slot in
                catalog.assets[item.assetRange.lowerBound + slot * (item.assetRange.count - 1) / max(1, coverCount - 1)]
            }
            covers.removeAll { $0.id == asset.id }
            covers.insert(asset, at: 0)
            let coverRevisions = Dictionary(uniqueKeysWithValues: covers.map { ($0.id, $0.thumbnailRevision) })
            let motion = TimelineRangeCoverMotion(
                rotates: !(scale == .day && item.isFeatured),
                durationScale: item.isFeatured && scale != .day ? 1.5 : 1,
                initialDelay: Double(TimelineRangeMosaicPlanner.stableSeed(item.id) % 1000) / 1000 * TimelineCoverAnimation.cycleDuration
            )
            cell.coverAssetID = asset.id
            let contentID = "\(item.id):\(revision ?? 0)"
            let placeholderImage = handoffImages[item.id]
            let coverVisibility = TimelineSemanticCoverVisibility(isVisible: coversVisible)
            cell.setHostedContent(
                TimelineSemanticObservedVisibility(visibility: coverVisibility) { [weak self, weak cell] visible in
                    PhotosRangeCard(title: group.route.navigationTitle, count: group.assets.count,
                                    systemImage: "calendar", assets: covers, media: input.media,
                                    motion: motion, externallyVisible: visible,
                                    placeholderImage: placeholderImage,
                                    imageLoaded: { [weak self, weak cell] assetID, image in
                                        guard let self, let cell, let thumbnailRevision = coverRevisions[assetID] else { return }
                                        groupCoverDidLoad(image, assetID: assetID, thumbnailRevision: thumbnailRevision,
                                                          nodeID: item.id, cell: cell)
                                    },
                                    onCoverChanged: { [weak cell] assetID in
                                        guard cell?.nodeID == item.id else { return }
                                        if cell?.coverAssetID != assetID {
                                            cell?.clearCoverImage()
                                        }
                                        cell?.coverAssetID = assetID
                                    })
                                    .id(contentID)
                },
                parent: self, coverVisibility: coverVisibility
            )
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = "\(group.route.navigationTitle), \(group.assets.count) items"
            cell.accessibilityTraits = .button
        }
        cell.setPresentationVisible(transitionSurface == nil, crossfadingMedia: isPresentationCrossfading)
    }

    func groupCoverDidLoad(_ image: UIImage, assetID: String, thumbnailRevision: Date,
                           nodeID: String, cell: TimelineSemanticCollectionCell)
    {
        guard let catalog, let assetIndex = catalog.assetIndexes[assetID],
              catalog.assets[assetIndex].thumbnailRevision == thumbnailRevision,
              cell.nodeID == nodeID, cell.coverAssetID == assetID else { return }
        cell.setCoverImage(image, assetID: assetID, revision: thumbnailRevision)
        // A native card can finish decoding before the transition's local-only
        // request. Share that ready image instead of revealing an empty tile.
        guard let surface = transitionSurface, let target, projection?.scale == target.scale,
              representativeAssets[nodeID] == assetIndex,
              target.items.contains(where: { $0.id == nodeID && $0.assetRange.contains(assetIndex) }),
              let tile = transitionItems.first(where: { $0.view.accessibilityIdentifier == "semantic-zoom-target:\(nodeID)" }),
              let imageView = tile.view as? UIImageView else { return }
        fillTransitionImage(image, into: imageView, destinationID: nodeID, surface: surface)
    }

    func collectionView(_: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt _: IndexPath) {
        // Cancel hosted thumbnail/slideshow tasks immediately when virtualized out.
        (cell as? TimelineSemanticCollectionCell)?.clearContent()
    }

    func collectionView(_: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = cell as? TimelineSemanticCollectionCell else { return }
        if cell.hasContent {
            // Prefetched cells may have been prepared on either side of a pinch.
            cell.setPresentationVisible(transitionSurface == nil, crossfadingMedia: isPresentationCrossfading)
        } else {
            configure(indexPath, cell: cell)
        }
        scheduleStartupPhotoDisplayCheck()
    }

    private func scheduleStartupPhotoDisplayCheck() {
        guard startupPhotoDisplayLink == nil, let input, input.isActive,
              awaitsOpeningDisplay(input),
              scale.isAssets, view.window != nil else { return }
        startupPhotoDisplayTicks = 0
        let link = CADisplayLink(target: self, selector: #selector(checkStartupPhotoDisplay(_:)))
        startupPhotoDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func checkStartupPhotoDisplay(_: CADisplayLink) {
        guard let input, input.isActive, view.window != nil,
              UIApplication.shared.applicationState != .background,
              awaitsOpeningDisplay(input), scale.isAssets
        else {
            stopStartupPhotoDisplayCheck()
            return
        }
        guard !isInstalling else { return }
        let viewport = collection.bounds.inset(by: collection.contentInset)
        let hasPhoto = collection.visibleCells.contains { cell in
            guard let cell = cell as? TimelineSemanticCollectionCell,
                  cell.coverImage != nil, let id = cell.coverImageAssetID,
                  id != input.hiddenThumbnailID, !input.additionalHiddenThumbnailIDs.contains(id) else { return false }
            return cell.frame.intersects(viewport)
        }
        guard hasPhoto else {
            stopStartupPhotoDisplayCheck()
            return
        }
        startupPhotoDisplayTicks += 1
        guard startupPhotoDisplayTicks >= 2 else { return }
        stopStartupPhotoDisplayCheck()
        if input.tracksStartupThumbnail {
            input.media.noteVisibleStartupThumbnail()
        }
        input.openingStore?.resumeOpeningHistory()
        input.openingTileDisplayed?()
    }

    private func awaitsOpeningDisplay(_ input: TimelineSemanticCollectionView) -> Bool {
        (input.tracksStartupThumbnail && input.media.awaitsFirstVisibleStartupThumbnail)
            || input.openingStore?.awaitsOpeningDisplay == true
            || input.openingTileDisplayed != nil
    }

    private func stopStartupPhotoDisplayCheck() {
        startupPhotoDisplayLink?.invalidate()
        startupPhotoDisplayLink = nil
    }

    func collectionView(_: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard gesture == nil, animator == nil, let input, let catalog, let projection,
              projection.items.indices.contains(indexPath.item), !scale.isAssets else { return }
        let item = projection.items[indexPath.item]
        guard !item.isHeader else { return }
        let cell = collection.cellForItem(at: indexPath) as? TimelineSemanticCollectionCell
        input.selectGroup(catalog.groups[scale]![item.nodeIndex].route, cell?.coverAssetID)
    }

    private func representativeIndex(_ item: TimelineSemanticProjection.Item) -> Int {
        if let catalog, let index = itemIndexes[item.id],
           let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell,
           let id = cell.coverAssetID, let assetIndex = catalog.assetIndexes[id], item.assetRange.contains(assetIndex)
        {
            return assetIndex
        }
        if let preferred = representativeAssets[item.id], item.assetRange.contains(preferred) {
            return preferred
        }
        return item.assetRange.upperBound - 1
    }

    private func focusedItem(at point: CGPoint) -> TimelineSemanticProjection.Item? {
        projection?.items.filter { !$0.isHeader && $0.frame.intersects(collection.bounds) }.min {
            hypot($0.frame.midX - point.x, $0.frame.midY - point.y) < hypot($1.frame.midX - point.x, $1.frame.midY - point.y)
        }
    }

    /// Read the shared progress from an actual moving frame before interrupting
    /// the animator. Reuse both endpoints and all views for a reversal.
    private func takeOverReflow() -> Bool {
        guard reflowOrigin != nil, let animator, animator.state == .active else { return false }
        if animator.isRunning {
            animator.pauseAnimation()
        }
        var progress = renderedProgress
        for tile in transitionItems where tile.assetID != nil {
            guard let frame = tile.view.layer.presentation()?.frame else { continue }
            let dx = tile.end.midX - tile.start.midX
            let dy = tile.end.midY - tile.start.midY
            let distanceSquared = dx * dx + dy * dy
            guard distanceSquared > 1 else { continue }
            progress = ((frame.midX - tile.start.midX) * dx + (frame.midY - tile.start.midY) * dy) / distanceSquared
            break
        }
        animator.stopAnimation(true)
        self.animator = nil
        reflowStart = min(1, max(0, progress))
        UIView.performWithoutAnimation { renderProgress(reflowStart) }
        return true
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            cancelLatestScroll()
            if !takeOverReflow(), transitionSurface != nil {
                completePresentationCleanup()
            }
            cancelTransitionWarmup()
            guard input?.isActive == true, let focused = focusedItem(at: recognizer.location(in: collection)) else { return }
            focusAssetIndex = representativeIndex(focused)
            pinchCentroid = recognizer.location(in: view)
            gesture = TimelineSemanticZoomGesture()
            collection.setContentOffset(collection.contentOffset, animated: false)
            collection.panGestureRecognizer.isEnabled = false
        case .changed:
            guard gesture != nil else { return }
            gesture?.update(magnification: recognizer.scale)
            guard let coarser = gesture?.coarser, let next = nextPinchScale(coarser: coarser) else { return }
            if reflowOrigin != nil, !next.isAssets {
                completePresentationCleanup()
            }
            if target == nil {
                prepareTransition(to: next)
            }
            renderProgress(mix(reflowStart, reflowOrigin?.scale == next ? 0 : 1, gesture?.progress ?? 0))
        case .ended:
            guard let gesture else { return }
            let available = gesture.coarser.flatMap { nextPinchScale(coarser: $0) } != nil
            settle(commit: available && gesture.commits(magnification: recognizer.scale) && target != nil)
        case .cancelled, .failed:
            cancelTracking()
        default: break
        }
    }

    private func nextPinchScale(coarser: Bool) -> TimelineSemanticScale? {
        scale.adjacent(coarser: coarser, includesDateCards: input?.includesDateCardsInPinch ?? true)
    }

    private func prepareTransition(to nextScale: TimelineSemanticScale) {
        guard let source = projection, let catalog else { return }
        let assetLayoutOnly = scale.isAssets && nextScale.isAssets
        if assetLayoutOnly {
            captureLayoutAnchor()
            if let layoutAnchor, let index = catalog.assetIndexes[layoutAnchor.id] {
                focusAssetIndex = index
            }
            reflowOrigin = source
        } else {
            layoutAnchor = nil
        }
        // Normally the default window covers the viewport several times over.
        // A very dense row of portraits can exceed it. Keep every departing
        // tile's destination available even in that case.
        var requestedRange: Range<Int>?
        if assetLayoutOnly {
            let visible = source.items.filter { !$0.isHeader && $0.frame.intersects(collection.bounds) }.map(\.nodeIndex)
            if let lower = visible.min(), let upper = visible.max() {
                let radius = TimelineSemanticProjection.assetWindowRadius
                requestedRange = min(lower, max(0, focusAssetIndex - radius)) ..< max(upper + 1, focusAssetIndex + radius + 1)
            }
        }
        let next = makeProjection(scale: nextScale, focus: focusAssetIndex, range: requestedRange)
        guard !next.items.isEmpty else { return }
        target = next
        input?.transitionScaleChanged(nextScale)
        targetOffset = (assetLayoutOnly ? anchoredOffset(in: next) : nil)
            ?? offset(for: next, focus: focusAssetIndex, viewportY: pinchCentroid.y, latest: false)
        collection.panGestureRecognizer.isEnabled = false
        handoffImages = [:]
        cancelTransitionChromeWarmup()
        transitionHostingControllerCursor = 0
        transitionChromeKeysInUse = []
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let surface = UIView(frame: view.bounds)
        surface.isUserInteractionEnabled = false
        surface.clipsToBounds = true
        view.addSubview(surface)
        transitionSurface = surface
        // Headers stay above the media and keep their own opacity while the
        // media alone fades into the installed collection at release.
        let mediaSurface = UIView(frame: surface.bounds)
        mediaSurface.accessibilityIdentifier = "semantic-zoom-media"
        mediaSurface.clipsToBounds = true
        surface.addSubview(mediaSurface)
        transitionMediaSurface = mediaSurface

        // Include a bounded apron around the source, and every tile that can
        // appear in the destination viewport. Target coverage is unconditional:
        // a neighboring period can arrive even without a visible source member.
        let sourceIndexes = TimelineSemanticTransitionPolicy.sourceIndexes(
            items: source.items,
            viewport: collection.bounds,
            focus: CGPoint(x: pinchCentroid.x, y: collection.contentOffset.y + pinchCentroid.y)
        )
        let targetArea = CGRect(x: 0, y: targetOffset, width: view.bounds.width, height: view.bounds.height)
            .insetBy(dx: 0, dy: -view.bounds.height * 0.25)
        // Include the union, so a tile passing either viewport edge still
        // travels between its own two frames and has exactly one image.
        var ids = Set<String>()
        if assetLayoutOnly {
            ids.formUnion(sourceIndexes.map { source.items[$0].id })
            ids.formUnion(next.items.lazy.filter { !$0.isHeader && $0.frame.intersects(targetArea) }.map(\.id))
        }
        let indexes = assetLayoutOnly ? source.items.indices.filter { ids.contains(source.items[$0].id) } : sourceIndexes
        let sources = indexes.map { (offset: $0, element: source.items[$0]) }
        let destinations = next.items.filter { !$0.isHeader && ($0.frame.intersects(targetArea) || ids.contains($0.id)) }
        var selectedSources: [String: String] = [:]
        var targetRepresentatives: [String: Int] = [:]
        for destination in destinations {
            let selected = sources.filter { $0.element.assetRange.overlaps(destination.assetRange) }.min {
                distance($0.element.frame, offset: collection.contentOffset.y)
                    < distance($1.element.frame, offset: collection.contentOffset.y)
            }
            if let selected {
                selectedSources[destination.id] = selected.element.id
                let representative = representativeIndex(selected.element)
                targetRepresentatives[destination.id] = destination.assetRange.contains(representative)
                    ? representative : destination.assetRange.lowerBound
            } else {
                targetRepresentatives[destination.id] = destination.assetRange.lowerBound
            }
        }

        var represented = Set<String>()
        var snapshotsContainingChrome = Set<String>()
        for (index, item) in sources {
            let representative = representativeIndex(item)
            guard let destination = destinations.first(where: { $0.assetRange.contains(representative) }) else { continue }
            let asset = catalog.assets[representative]
            let sourceCell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell
            let nativeFrame = assetLayoutOnly ? sourceCell.map { collection.convert($0.frame, to: view) } : nil
            let start = nativeFrame ?? imageRect(item: item, scale: scale, asset: asset).offsetBy(dx: 0, dy: -collection.contentOffset.y)
            let end = imageRect(item: destination, scale: nextScale, asset: asset).offsetBy(dx: 0, dy: -targetOffset)
            var image = sourceCell?.coverImageAssetID == asset.id
                ? sourceCell?.coverImage
                : cachedImage(asset: asset, frame: item.frame)
            if assetLayoutOnly, image == nil {
                image = cachedImage(asset: asset, frame: destination.frame)
            }
            let snapshot: UIView
            if let image {
                let imageView = UIImageView(image: image)
                imageView.contentMode = .scaleAspectFill
                snapshot = imageView
            } else if assetLayoutOnly {
                let tile = UIImageView()
                tile.contentMode = .scaleAspectFill
                tile.backgroundColor = .tertiarySystemFill
                loadLocalTransitionImage(into: tile, destinationID: destination.id, asset: asset,
                                         frame: destination.frame, scale: nextScale, surface: surface)
                snapshot = tile
            } else if !nextScale.isAssets {
                // A captured placeholder would stretch its logo and could not
                // accept a cover that finishes loading before pinch release.
                snapshot = TimelineSemanticTransitionImageView(image: nil)
            } else if let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)),
                      let captured = cell.resizableSnapshotView(
                          from: imageRect(item: item, scale: scale, asset: asset).offsetBy(dx: -item.frame.minX, dy: -item.frame.minY),
                          afterScreenUpdates: false, withCapInsets: .zero
                      )
            {
                snapshot = captured
                if !scale.isAssets {
                    snapshotsContainingChrome.insert(item.id)
                }
            } else {
                continue
            }
            let keepsCover = selectedSources[destination.id] == item.id
                && targetRepresentatives[destination.id] == representative
                && represented.insert(destination.id).inserted
            if let tile = snapshot as? TimelineSemanticTransitionImageView {
                tile.placeholderView.sourceCaption = placeholderCaption(for: item, scale: scale)
                tile.placeholderView.caption = placeholderCaption(for: destination, scale: nextScale)
                tile.placeholderView.progress = 0
            }
            if keepsCover {
                snapshot.accessibilityIdentifier = "semantic-zoom-target:\(destination.id)"
                if let image {
                    handoffImages[destination.id] = image
                }
            }
            addTransition(snapshot, start: start, end: end, incoming: false, disappears: !keepsCover,
                          startRadius: radius(scale), endRadius: radius(nextScale), to: surface)
            transitionItems[transitionItems.count - 1].assetID = asset.id
        }

        for destination in destinations where !represented.contains(destination.id) {
            let representative = targetRepresentatives[destination.id]!
            let asset = catalog.assets[representative]
            let end = imageRect(item: destination, scale: nextScale, asset: asset).offsetBy(dx: 0, dy: -targetOffset)
            let sourceItem = sources.first(where: { $0.element.assetRange.overlaps(destination.assetRange) })?.element
            let start: CGRect
            if let sourceItem {
                start = imageRect(item: sourceItem, scale: scale, asset: asset).offsetBy(dx: 0, dy: -collection.contentOffset.y)
            } else {
                let side = min(end.width, end.height)
                start = CGRect(x: end.midX - side / 2,
                               y: end.midY < view.bounds.midY ? -side : view.bounds.height,
                               width: side, height: side)
            }
            let cached = cachedImage(asset: asset, frame: destination.frame)
            if let cached {
                handoffImages[destination.id] = cached
            }
            let imageView = nextScale.isAssets ? UIImageView(image: cached) : TimelineSemanticTransitionImageView(image: cached)
            imageView.contentMode = .scaleAspectFill
            if let tile = imageView as? TimelineSemanticTransitionImageView {
                tile.placeholderView.sourceCaption = sourceItem.flatMap { placeholderCaption(for: $0, scale: scale) }
                tile.placeholderView.caption = placeholderCaption(for: destination, scale: nextScale)
                tile.placeholderView.progress = 0
            }
            imageView.backgroundColor = nextScale.isAssets ? .tertiarySystemFill : .clear
            imageView.accessibilityIdentifier = "semantic-zoom-target:\(destination.id)"
            if imageView.image == nil {
                loadLocalTransitionImage(into: imageView, destinationID: destination.id, asset: asset,
                                         frame: destination.frame, scale: nextScale, surface: surface)
            }
            addTransition(imageView, start: start, end: end, incoming: true, disappears: false,
                          startRadius: radius(scale), endRadius: radius(nextScale), to: surface)
            transitionItems[transitionItems.count - 1].assetID = asset.id
        }
        representativeAssets.merge(targetRepresentatives, uniquingKeysWith: { _, new in new })
        let sourceFrames = source.items.map(\.frame)
        let sourceHeaders = scale.isAssets ? source.items.indices.filter { source.items[$0].isHeader } : []
        let sourceTop = collection.contentOffset.y + layout.pinnedHeaderTopInset
        let sourcePinnedHeader = TimelinePinnedDayHeaderGeometry.activeIndex(
            frames: sourceFrames, headers: sourceHeaders, top: sourceTop
        )
        let targetFrames = next.items.map(\.frame)
        let targetHeaders = nextScale.isAssets ? next.items.indices.filter { next.items[$0].isHeader } : []
        let targetTop = targetOffset + layout.pinnedHeaderTopInset
        let targetPinnedHeader = TimelinePinnedDayHeaderGeometry.activeIndex(
            frames: targetFrames, headers: targetHeaders, top: targetTop
        )
        var carriedHeaderIDs = Set<String>()
        let sourceChromeArea = CGRect(x: 0, y: collection.contentOffset.y,
                                      width: collection.bounds.width, height: collection.bounds.height)
        for (sourceIndex, sourceItem) in source.items.enumerated() where
            (sourceItem.frame.intersects(sourceChromeArea) || sourceIndex == sourcePinnedHeader)
            && (sourceItem.isHeader || !scale.isAssets)
            && !snapshotsContainingChrome.contains(sourceItem.id)
        {
            let sourceFrame = sourceIndex == sourcePinnedHeader
                ? TimelinePinnedDayHeaderGeometry.frame(at: sourceIndex, frames: sourceFrames, headers: sourceHeaders, top: sourceTop)
                : sourceItem.frame
            let start = sourceFrame.offsetBy(dx: 0, dy: -collection.contentOffset.y)
            let matchingHeaderIndex = assetLayoutOnly && sourceItem.isHeader
                ? next.items.firstIndex(where: { $0.isHeader && $0.id == sourceItem.id }) : nil
            let matchingHeaderFrame = matchingHeaderIndex.map { index in
                index == targetPinnedHeader
                    ? TimelinePinnedDayHeaderGeometry.frame(at: index, frames: targetFrames,
                                                            headers: targetHeaders, top: targetTop)
                    : next.items[index].frame
            }
            let end = if let matchingHeaderFrame {
                matchingHeaderFrame.offsetBy(dx: 0, dy: -targetOffset)
            } else if assetLayoutOnly, sourceItem.isHeader {
                start
            } else {
                destinations.first(where: { $0.assetRange.overlaps(sourceItem.assetRange) })
                    .map { $0.frame.offsetBy(dx: 0, dy: -targetOffset) } ?? start
            }
            let chrome: UIView
            let sourceAppearance: HeaderAppearance?
            let destinationAppearance: HeaderAppearance?
            if sourceItem.isHeader {
                sourceAppearance = headerAppearance(at: sourceIndex, frames: sourceFrames, headers: sourceHeaders, top: sourceTop)
                destinationAppearance = matchingHeaderIndex.map {
                    headerAppearance(at: $0, frames: targetFrames, headers: targetHeaders, top: targetTop)
                } ?? sourceAppearance
                chrome = transitionHeaderView(for: sourceItem, catalog: catalog, appearance: sourceAppearance!)
                chrome.accessibilityIdentifier = "semantic-zoom-header:\(sourceItem.id)"
            } else {
                guard let plan = transitionChromePlan(for: sourceItem, scale: scale, catalog: catalog) else { continue }
                chrome = transitionChromeView(plan)
                sourceAppearance = nil
                destinationAppearance = nil
            }
            if matchingHeaderIndex != nil {
                carriedHeaderIDs.insert(sourceItem.id)
            }
            addTransition(chrome, start: start, end: end, incoming: false, disappears: matchingHeaderIndex == nil,
                          startRadius: 0, endRadius: 0, to: surface, hosted: !sourceItem.isHeader)
            transitionItems[transitionItems.count - 1].isChrome = true
            transitionItems[transitionItems.count - 1].relayoutsContent = sourceItem.isHeader
            transitionItems[transitionItems.count - 1].startHeaderAppearance = sourceAppearance
            transitionItems[transitionItems.count - 1].endHeaderAppearance = destinationAppearance
        }
        for (destinationIndex, destination) in next.items.enumerated() where
            (destination.frame.intersects(targetArea) || destinationIndex == targetPinnedHeader)
            && (destination.isHeader || !nextScale.isAssets)
        {
            if assetLayoutOnly, destination.isHeader, carriedHeaderIDs.contains(destination.id) {
                continue
            }
            let destinationFrame = destinationIndex == targetPinnedHeader
                ? TimelinePinnedDayHeaderGeometry.frame(at: destinationIndex, frames: targetFrames,
                                                        headers: targetHeaders, top: targetTop)
                : destination.frame
            let end = destinationFrame.offsetBy(dx: 0, dy: -targetOffset)
            let chrome: UIView
            let appearance: HeaderAppearance?
            if destination.isHeader {
                appearance = headerAppearance(at: destinationIndex, frames: targetFrames, headers: targetHeaders, top: targetTop)
                chrome = transitionHeaderView(for: destination, catalog: catalog, appearance: appearance!)
                chrome.accessibilityIdentifier = "semantic-zoom-header:\(destination.id)"
            } else {
                guard let plan = transitionChromePlan(for: destination, scale: nextScale, catalog: catalog) else { continue }
                chrome = transitionChromeView(plan)
                appearance = nil
            }
            let start = assetLayoutOnly && destination.isHeader ? end : end.offsetBy(dx: 0, dy: 12)
            addTransition(chrome, start: start, end: end, incoming: true, disappears: false,
                          startRadius: 0, endRadius: 0, to: surface, hosted: !destination.isHeader)
            transitionItems[transitionItems.count - 1].isChrome = true
            transitionItems[transitionItems.count - 1].relayoutsContent = destination.isHeader
            transitionItems[transitionItems.count - 1].startHeaderAppearance = appearance
            transitionItems[transitionItems.count - 1].endHeaderAppearance = appearance
        }
        if nextScale.isAssets {
            for destination in destinations {
                let representative = targetRepresentatives[destination.id]!
                let asset = catalog.assets[representative]
                guard hasAssetOverlay(asset) else { continue }
                let end = imageRect(item: destination, scale: nextScale, asset: asset)
                    .offsetBy(dx: 0, dy: -targetOffset)
                let sourceItem = sources.first { $0.element.assetRange.contains(representative) }?.element
                let carriedFrame = assetLayoutOnly ? transitionItems.first(where: { $0.assetID == asset.id })?.start : nil
                let start = carriedFrame ?? sourceItem.map {
                    imageRect(item: $0, scale: scale, asset: asset)
                        .offsetBy(dx: 0, dy: -collection.contentOffset.y)
                } ?? end.offsetBy(dx: 0, dy: 12)
                let badge = transitionChromeView(badgeTransitionChromePlan(asset: asset, size: end.size))
                badge.accessibilityIdentifier = "semantic-zoom-overlay:\(asset.id)"
                addTransition(badge, start: start, end: end,
                              incoming: !scale.isAssets || sourceItem == nil, disappears: false,
                              startRadius: 0, endRadius: 0, to: surface, badge: true)
                transitionItems[transitionItems.count - 1].assetID = asset.id
                transitionItems[transitionItems.count - 1].relayoutsContent = true
            }
        } else if scale.isAssets {
            for (_, sourceItem) in sources {
                let representative = representativeIndex(sourceItem)
                let asset = catalog.assets[representative]
                guard hasAssetOverlay(asset),
                      let destination = destinations.first(where: { $0.assetRange.contains(representative) })
                else { continue }
                let start = imageRect(item: sourceItem, scale: scale, asset: asset)
                    .offsetBy(dx: 0, dy: -collection.contentOffset.y)
                let end = imageRect(item: destination, scale: nextScale, asset: asset)
                    .offsetBy(dx: 0, dy: -targetOffset)
                let badge = transitionChromeView(badgeTransitionChromePlan(asset: asset, size: start.size))
                badge.accessibilityIdentifier = "semantic-zoom-overlay:\(asset.id)"
                addTransition(badge, start: start, end: end, incoming: false, disappears: true,
                              startRadius: 0, endRadius: 0, to: surface)
                transitionItems[transitionItems.count - 1].relayoutsContent = true
            }
        }
        if assetLayoutOnly {
            renderProgress(0)
        }
        for cell in collection.visibleCells {
            (cell as? TimelineSemanticCollectionCell)?.setPresentationVisible(false)
        }
        if !scale.isAssets {
            for path in collection.indexPathsForVisibleItems {
                configure(path)
            }
        }
    }

    private func cachedImage(asset: TimelineAssetSummary, frame: CGRect) -> UIImage? {
        guard let media = input?.media else { return nil }
        let side = thumbnailDescriptor(asset: asset, frame: frame, scale: .square).targetPixels?.width ?? 1
        for pixels in [side, 900] {
            let descriptor = MediaRequestDescriptor(assetID: asset.id, updatedAt: asset.thumbnailRevision,
                                                    derivative: .thumbnail, targetPixels: .init(width: pixels, height: pixels),
                                                    projectsGlobe: asset.showsGlobe && pixels == side)
            if let request = media.imageRequest(for: descriptor), let image = media.pipeline?.cache.cachedImage(for: request, caches: [.memory])?.image {
                return image
            }
        }
        return nil
    }

    private func loadLocalTransitionImage(into imageView: UIImageView, destinationID: String,
                                          asset: TimelineAssetSummary, frame: CGRect,
                                          scale: TimelineSemanticScale, surface: UIView)
    {
        guard let media = input?.media, let pipeline = media.pipeline else { return }
        let descriptor = thumbnailDescriptor(asset: asset, frame: frame, scale: scale)
        guard let pixels = descriptor.targetPixels,
              media.viewerThumbnailFallbackRequest(for: asset, targetPixels: pixels) != nil,
              let request = media.imageRequest(for: descriptor) else { return }
        // Only an already-managed local file may be decoded for the apron.
        // No server request or decode completion gates the gesture or commit.
        let imageTask = pipeline.imageTask(with: request)
        let task = Task { @MainActor [weak self, weak imageView, weak surface] in
            let response = try? await withTaskCancellationHandler { try await imageTask.response } onCancel: { imageTask.cancel() }
            guard !Task.isCancelled, let self, let surface, transitionSurface === surface,
                  let imageView, let response else { return }
            media.retainTimelineThumbnail(response.container, descriptor: descriptor, cacheType: response.cacheType)
            fillTransitionImage(response.image, into: imageView, destinationID: destinationID, surface: surface)
            if let index = itemIndexes[destinationID],
               let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell
            {
                configure(IndexPath(item: index, section: 0), cell: cell)
            }
        }
        localTransitionTasks.append(task)
    }

    private func fillTransitionImage(_ image: UIImage, into imageView: UIImageView,
                                     destinationID: String, surface: UIView)
    {
        guard transitionSurface === surface, imageView.image == nil else { return }
        handoffImages[destinationID] = image
        let duration = imageView is TimelineSemanticTransitionImageView ? RemmichCoverPlaceholder.fadeDuration : 0.12
        UIView.transition(with: imageView, duration: UIAccessibility.isReduceMotionEnabled ? 0 : duration,
                          options: [.transitionCrossDissolve, .allowUserInteraction])
        {
            imageView.image = image
        }
    }

    private func imageRect(item: TimelineSemanticProjection.Item, scale: TimelineSemanticScale, asset: TimelineAssetSummary) -> CGRect {
        guard scale == .natural else { return item.frame }
        return TimelineThumbnailGeometry.renderedImageRect(in: item.frame.size, aspectRatio: asset.thumbnailAspectRatio, naturalAspectProgress: 1)
            .offsetBy(dx: item.frame.minX, dy: item.frame.minY)
    }

    private func radius(_ scale: TimelineSemanticScale) -> CGFloat {
        scale == .square ? 0 : scale == .natural ? DesignMetrics.compactCornerRadius : DesignMetrics.defaultCornerRadius
    }

    private func placeholderCaption(for item: TimelineSemanticProjection.Item, scale: TimelineSemanticScale) -> RemmichCoverPlaceholder.Caption? {
        guard !scale.isAssets, let group = catalog?.groups[scale]?[item.nodeIndex] else { return nil }
        return .init(title: group.route.navigationTitle, count: group.assets.count, isFeatured: item.isFeatured)
    }

    private func distance(_ frame: CGRect, offset: CGFloat) -> CGFloat {
        hypot(frame.midX - pinchCentroid.x, frame.midY - offset - pinchCentroid.y)
    }

    private func addTransition(_ snapshot: UIView, start: CGRect, end: CGRect, incoming: Bool, disappears: Bool,
                               startRadius: CGFloat, endRadius: CGFloat, to surface: UIView, hosted: Bool = false, badge: Bool = false)
    {
        if hosted {
            snapshot.layer.setAffineTransform(.identity)
        }
        snapshot.frame = hosted ? end : start
        if hosted {
            snapshot.layer.setAffineTransform(Self.transitionTransform(from: end, to: start))
        }
        snapshot.clipsToBounds = true
        snapshot.layer.cornerRadius = startRadius
        if let header = snapshot as? TimelineSemanticCollectionCell {
            header.setPresentationVisible(!incoming)
        } else {
            snapshot.alpha = incoming ? 0 : 1
        }
        let container = snapshot is TimelineSemanticCollectionCell ? surface : transitionMediaSurface ?? surface
        if reflowOrigin != nil, container !== surface {
            snapshot.layer.zPosition = TimelineSemanticTransitionPolicy.elevation(from: start, to: end, badge: badge)
        }
        container.addSubview(snapshot)
        if !hosted {
            snapshot.setNeedsLayout()
            snapshot.layoutIfNeeded()
        }
        transitionItems.append(TransitionItem(view: snapshot, start: start, end: end, incoming: incoming,
                                              disappears: disappears, startRadius: startRadius, endRadius: endRadius,
                                              usesLayerTransform: hosted))
        transitionItems[transitionItems.count - 1].relayoutsContent = snapshot is TimelineSemanticTransitionImageView
    }

    static func transitionTransform(from base: CGRect, to target: CGRect) -> CGAffineTransform {
        CGAffineTransform(a: target.width / max(1, base.width), b: 0,
                          c: 0, d: target.height / max(1, base.height),
                          tx: target.midX - base.midX, ty: target.midY - base.midY)
    }

    private func transitionChromeView(_ plan: TransitionChromePlan) -> UIView {
        if let controller = transitionChromeControllers[plan.key],
           transitionChromeKeysInUse.insert(plan.key).inserted
        {
            controller.view.layer.setAffineTransform(.identity)
            controller.view.frame = CGRect(origin: .zero, size: plan.size)
            controller.view.accessibilityIdentifier = nil
            transitionHostingControllers.append(controller)
            return controller.view
        }

        let controller: UIHostingController<AnyView>
        if transitionHostingControllerPool.indices.contains(transitionHostingControllerCursor) {
            controller = transitionHostingControllerPool[transitionHostingControllerCursor]
            controller.rootView = plan.content
        } else {
            controller = UIHostingController(rootView: plan.content)
            controller.safeAreaRegions = []
            controller.view.backgroundColor = .clear
            transitionHostingControllerPool.append(controller)
        }
        transitionHostingControllerCursor += 1
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        controller.view.layer.setAffineTransform(.identity)
        controller.view.frame = CGRect(origin: .zero, size: plan.size)
        controller.view.accessibilityIdentifier = nil
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        transitionHostingControllers.append(controller)
        return controller.view
    }

    private func headerAppearance(at index: Int, frames: [CGRect], headers: [Int], top: CGFloat) -> HeaderAppearance {
        .init(
            opacity: TimelinePinnedDayHeaderGeometry.opacity(at: index, frames: frames, headers: headers, top: top),
            backgroundOpacity: TimelinePinnedDayHeaderGeometry.backgroundOpacity(at: index, frames: frames, headers: headers, top: top)
        )
    }

    private func transitionHeaderView(
        for item: TimelineSemanticProjection.Item,
        catalog: TimelineSemanticCatalog,
        appearance: HeaderAppearance
    ) -> TimelineSemanticCollectionCell {
        let cell = TimelineSemanticCollectionCell(frame: CGRect(origin: .zero, size: item.frame.size))
        cell.nodeID = item.id
        cell.setHeaderContent(
            title: dayHeaderTitle(item, catalog: catalog),
            count: "\(item.assetRange.count.formatted()) items",
            naturalY: item.frame.minY, pinned: false
        )
        cell.setHeaderOpacity(appearance.opacity)
        cell.setHeaderBackgroundOpacity(appearance.backgroundOpacity)
        return cell
    }

    private func dayHeaderTitle(_ item: TimelineSemanticProjection.Item, catalog: TimelineSemanticCatalog) -> String {
        let date = catalog.assets[item.assetRange.lowerBound].timelineLocalDate
        if input?.media.savedPhotosLibrary != nil, date == .distantPast {
            return "Unknown Save Date"
        }
        return TimelineGallery.dateRange(from: date, to: catalog.assets[item.assetRange.upperBound - 1].timelineLocalDate)
    }

    private func transitionChromePlan(
        for item: TimelineSemanticProjection.Item,
        scale: TimelineSemanticScale,
        catalog: TimelineSemanticCatalog
    ) -> TransitionChromePlan? {
        if item.isHeader {
            return nil // Transition headers reuse the native steady-state renderer.
        }

        if !scale.isAssets {
            guard let groups = catalog.groups[scale], groups.indices.contains(item.nodeIndex) else { return nil }
            let group = groups[item.nodeIndex]
            let title = group.route.navigationTitle
            let count = group.assets.count
            return makeTransitionChromePlan(
                role: "group",
                identity: "\(scale.rawValue):\(item.id)",
                signature: "\(title)|\(count)|\(item.isFeatured)",
                size: item.frame.size,
                content: PhotosRangeCardChrome(title: title, count: count, isFeatured: item.isFeatured)
            )
        }

        guard catalog.assets.indices.contains(item.assetRange.lowerBound) else { return nil }
        let asset = catalog.assets[item.assetRange.lowerBound]
        guard hasAssetOverlay(asset) else { return nil }
        return badgeTransitionChromePlan(
            asset: asset,
            size: imageRect(item: item, scale: scale, asset: asset).size
        )
    }

    private func hasAssetOverlay(_ asset: TimelineAssetSummary) -> Bool {
        TimelineAssetOverlay.isVisible(for: asset, savedToPhotos: input?.media.exports.saved(asset) ?? false,
                                       isDownloading: input?.media.exports.isDownloading(asset) ?? false)
    }

    private func badgeTransitionChromePlan(asset: TimelineAssetSummary, size: CGSize) -> TransitionChromePlan {
        let saved = input?.media.exports.saved(asset) ?? false
        let downloading = input?.media.exports.isDownloading(asset) ?? false
        return makeTransitionChromePlan(
            role: "badge",
            identity: asset.id,
            signature: "\(asset.isFavorite)|\(asset.livePhotoVideoID != nil)|\(asset.projectionType ?? "")|\(asset.stack?.assetCount ?? 0)|\(asset.mediaKind == .video)|\(asset.durationMilliseconds ?? -1)|\(input?.hiddenLivePhotoID == asset.id)|\(saved)|\(downloading)",
            size: size,
            content: TimelineAssetOverlay(
                asset: asset,
                hiddenLivePhotoBadgeAssetID: input?.hiddenLivePhotoID,
                savedToPhotos: saved,
                isDownloading: downloading
            )
        )
    }

    private func makeTransitionChromePlan(
        role: String,
        identity: String,
        signature: String,
        size: CGSize,
        content: some View
    ) -> TransitionChromePlan {
        let displayScale = traitCollection.displayScale
        let colorScheme: ColorScheme = traitCollection.userInterfaceStyle == .dark ? .dark : .light
        let key = TransitionChromeKey(
            role: role,
            identity: identity,
            signature: signature,
            widthPixels: max(1, Int((size.width * displayScale).rounded())),
            heightPixels: max(1, Int((size.height * displayScale).rounded())),
            interfaceStyle: traitCollection.userInterfaceStyle.rawValue,
            contentSizeCategory: traitCollection.preferredContentSizeCategory.rawValue
        )
        return TransitionChromePlan(
            key: key,
            content: AnyView(content.environment(\.colorScheme, colorScheme)),
            size: size
        )
    }

    private func renderProgress(_ progress: CGFloat) {
        renderedProgress = progress
        for item in transitionItems {
            if let tile = item.view as? TimelineSemanticTransitionImageView {
                tile.placeholderView.progress = progress
                tile.setNeedsLayout()
            }
            let frame = CGRect(x: mix(item.start.minX, item.end.minX, progress), y: mix(item.start.minY, item.end.minY, progress),
                               width: mix(item.start.width, item.end.width, progress), height: mix(item.start.height, item.end.height, progress))
            if item.usesLayerTransform {
                item.view.layer.setAffineTransform(Self.transitionTransform(from: item.end, to: frame))
            } else {
                let changesSize = item.view.bounds.size != frame.size
                item.view.frame = frame
                if item.relayoutsContent, changesSize || item.view is TimelineSemanticTransitionImageView {
                    item.view.setNeedsLayout()
                    item.view.layoutIfNeeded()
                }
            }
            item.view.layer.cornerRadius = mix(item.startRadius, item.endRadius, progress)
            let opacity: CGFloat = if item.isChrome || reflowOrigin != nil {
                item.incoming ? progress : item.disappears ? 1 - progress : 1
            } else {
                item.incoming ? min(1, progress * 2) : item.disappears ? max(0, 1 - progress * 1.5) : 1
            }
            if let header = item.view as? TimelineSemanticCollectionCell,
               let start = item.startHeaderAppearance, let end = item.endHeaderAppearance
            {
                // isHidden is discrete. Let label alpha and the glass mask
                // carry the outgoing pill until the surface is removed.
                header.setPresentationVisible(true)
                header.setHeaderOpacity(mix(start.opacity, end.opacity, progress) * opacity)
                header.setHeaderBackgroundOpacity(mix(start.backgroundOpacity, end.backgroundOpacity, progress) * opacity)
            } else {
                item.view.alpha = opacity
            }
        }
    }

    private func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    private func densityDescription(for scale: TimelineSemanticScale) -> String {
        let count = showsRankedResults
            ? TimelineSemanticProjection.searchGridMetrics(width: lastSize.width, isPhone: traitCollection.userInterfaceIdiom == .phone, scale: scale).columns
            : TimelineGridOrder.timelineColumnCount(availableSize: lastSize)
        return scale == .natural ? "Natural Aspect · ~\(count) per row" : "Square · \(count) per row"
    }

    private func showDensityHint() {
        densityHint?.removeFromSuperview()
        var configuration = UIButton.Configuration.glass()
        configuration.title = densityDescription(for: scale)
        configuration.buttonSize = .small
        let hint = UIButton(configuration: configuration)
        hint.isUserInteractionEnabled = false
        hint.isAccessibilityElement = false
        hint.sizeToFit()
        hint.center = CGPoint(x: view.bounds.midX, y: view.bounds.height - collection.contentInset.bottom - hint.bounds.midY - 12)
        hint.alpha = 0
        view.addSubview(hint)
        densityHint = hint
        UIView.animate(withDuration: 0.15) { hint.alpha = 1 } completion: { _ in
            UIView.animate(withDuration: 0.2, delay: 1.2, options: .curveEaseOut) {
                hint.alpha = 0
            } completion: { _ in hint.removeFromSuperview() }
        }
    }

    private func settle(commit: Bool, notify: Bool = true) {
        let progress = gesture?.progress ?? 0
        gesture = nil
        let reflow = reflowOrigin != nil
        let reversing = reflow && scale == target?.scale
        let endpoint: CGFloat = commit != reversing ? 1 : 0
        if commit, let destination = reversing ? reflowOrigin : target {
            install(destination, focusing: focusAssetIndex, viewportY: pinchCentroid.y, latest: false, anchored: reflow)
            // UICollectionView rounds installed cell geometry to display
            // pixels. Use those actual endpoints before settling the labels.
            for index in transitionItems.indices {
                let moving = transitionItems[index].view
                if reflow, let id = transitionItems[index].assetID, let itemIndex = itemIndexes[id],
                   let native = collection.cellForItem(at: IndexPath(item: itemIndex, section: 0))
                {
                    if !reversing {
                        transitionItems[index].end = collection.convert(native.frame, to: view)
                    }
                    continue
                }
                guard !reversing, let header = moving as? TimelineSemanticCollectionCell,
                      let id = header.nodeID, let itemIndex = itemIndexes[id],
                      let native = collection.cellForItem(at: IndexPath(item: itemIndex, section: 0)) else { continue }
                transitionItems[index].end = collection.convert(native.frame, to: view)
                transitionItems[index].endHeaderAppearance = HeaderAppearance(
                    opacity: headerOpacity(at: itemIndex), backgroundOpacity: headerBackgroundOpacity(at: itemIndex)
                )
            }
            if notify {
                // A SwiftUI refresh queued before the pinch committed can
                // still carry the previous layout. Keep its other updates.
                if reflow {
                    deferredInput?.scale = destination.scale
                }
                input?.scaleChanged(destination.scale)
            }
            if reflow, UIAccessibility.isVoiceOverRunning == false {
                showDensityHint()
            }
        }
        guard !UIAccessibility.isReduceMotionEnabled, transitionSurface != nil else { finishPresentation(); return }
        let duration = 0.16 + Double(commit ? 1 - progress : progress) * 0.18
        let animator = reflow
            ? UIViewPropertyAnimator(duration: TimelineSemanticTransitionPolicy.reflowDuration, curve: .easeInOut)
            : UIViewPropertyAnimator(duration: duration, dampingRatio: 1)
        animator.addAnimations { [weak self] in
            self?.renderProgress(endpoint)
        }
        self.animator = animator
        animator.addCompletion { [weak self] _ in self?.finishPresentation() }
        animator.startAnimation()
    }

    private func cancelTracking() {
        guard gesture != nil else { return }
        settle(commit: false)
    }

    private func finishPresentation() {
        guard !isPresentationCrossfading else { return }
        // Explicit finish invokes completions while the animator is stopped.
        if animator?.state == .active {
            animator?.stopAnimation(true)
        }
        animator = nil
        if reflowOrigin != nil {
            UIView.performWithoutAnimation {
                isInstalling = true
                correctLayoutAnchor()
                lastOffset = collection.contentOffset.y
                isInstalling = false
            }
            completePresentationCleanup()
            return
        }
        guard let surface = transitionSurface else {
            completePresentationCleanup()
            return
        }
        collection?.alpha = 1
        for path in collection.indexPathsForVisibleItems {
            guard let projection, projection.items.indices.contains(path.item),
                  let cell = collection.cellForItem(at: path) else { continue }
            (cell as? TimelineSemanticCollectionCell)?.setPresentationVisible(!projection.items[path.item].isHeader)
        }
        if !scale.isAssets {
            // Swap identical logos in one frame. Compositing two translucent
            // copies during the media fade would briefly darken the placeholder.
            for item in transitionItems {
                (item.view as? TimelineSemanticTransitionImageView)?.hidePlaceholderForHandoff()
            }
        }
        guard !UIAccessibility.isReduceMotionEnabled else {
            completePresentationCleanup(surface: surface)
            return
        }
        isPresentationCrossfading = true
        let mediaSurface = transitionMediaSurface
        let fade = UIViewPropertyAnimator(duration: 0.18, curve: .easeOut) {
            mediaSurface?.alpha = 0
        }
        animator = fade
        fade.addCompletion { [weak self, weak surface] _ in
            guard let self, let surface, transitionSurface === surface else { return }
            completePresentationCleanup(surface: surface)
        }
        fade.startAnimation()
    }

    private func completePresentationCleanup(surface: UIView? = nil) {
        if let surface, transitionSurface !== surface {
            return
        }
        if animator?.state == .active {
            animator?.stopAnimation(true)
        }
        animator = nil
        isPresentationCrossfading = false
        localTransitionTasks.forEach { $0.cancel() }
        localTransitionTasks = []
        transitionSurface?.removeFromSuperview()
        transitionSurface = nil
        transitionMediaSurface = nil
        if collection != nil, !scale.isAssets {
            for cell in collection.visibleCells.compactMap({ $0 as? TimelineSemanticCollectionCell }) {
                let isVisible = deferredInput?.isActive ?? input?.isActive ?? false
                cell.coverVisibility?.setVisible(isVisible, deferred: isUpdatingSwiftUI)
            }
        }
        transitionItems = []
        reflowOrigin = nil
        reflowStart = 0
        renderedProgress = 0
        transitionHostingControllers = []
        transitionChromeKeysInUse = []
        target = nil
        input?.transitionScaleChanged(scale)
        collection?.alpha = 1
        collection?.panGestureRecognizer.isEnabled = true
        collection?.visibleCells.forEach { ($0 as? TimelineSemanticCollectionCell)?.setPresentationVisible(true) }
        handoffImages = [:]
        if let deferred = deferredInput {
            deferredInput = nil
            update(deferred)
        }
        publishViewport()
    }

    @objc private func applicationWillResignActive() {
        if collection.isDragging || collection.isDecelerating {
            persistBrowsingPosition()
        }
        interrupted()
    }

    private func interrupted() {
        densityHint?.removeFromSuperview()
        cancelLatestScroll()
        collection?.setContentOffset(collection.contentOffset, animated: false)
        gesture = nil
        cancelTransitionWarmup()
        windowExpansionTask?.cancel()
        windowExpansionTask = nil
        completePresentationCleanup()
    }

    func stop() {
        stopStartupPhotoDisplayCheck()
        if let runtime = input?.runtime {
            runtime.browsingAnchor = currentBrowsingAnchor() ?? preGroupingAnchor ?? runtime.browsingAnchor
        }
        interrupted()
        windowExpansionTask?.cancel()
        windowExpansionTask = nil
        loadOlderTask?.cancel()
        loadOlderTask = nil
        viewportTask?.cancel()
        viewportTask = nil
        cancelTransitionChromeWarmup(resetCache: true)
        transitionPrefetcher?.stopPrefetching()
        transitionPrefetcher = nil
        warmedRequests = [:]
        warmPipeline = nil
        transitionHostingControllers = []
        transitionHostingControllerPool = []
        transitionHostingControllerCursor = 0
        deferredInput = nil
        input = nil
        preGroupingAnchor = nil
        pendingRootReturn = nil
        completeProjections.removeAll()
        collection?.visibleCells.forEach { ($0 as? TimelineSemanticCollectionCell)?.clearContent() }
    }

    func captureRootReturnOrigin() {
        if let anchor = currentBrowsingAnchor() {
            preGroupingAnchor = anchor
        }
    }

    private func currentBrowsingAnchor() -> TimelineRootReturnAnchor? {
        guard projection?.scale.isAssets == true,
              let item = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)), let catalog else { return nil }
        // update() may already hold the destination scale. Measure the
        // bookmark's edge against the still-installed asset projection.
        let atLatest = projection.map { $0.nodeRange.upperBound == catalog.count(at: $0.scale) } == true
            && layout.height - collection.contentOffset.y - collection.bounds.height + collection.contentInset.bottom < 24
        return TimelineRootReturnAnchor(
            assetID: catalog.assets[representativeIndex(item)].id,
            viewportFraction: (item.frame.midY - collection.contentOffset.y) / max(1, collection.bounds.height),
            atLatest: atLatest, atTop: collection.contentOffset.y <= -collection.contentInset.top + 1
        )
    }

    func prepareRootReturn(assetID: String?) {
        finishPresentation()
        if let assetID, catalog?.assetIndexes[assetID] != nil {
            pendingRootReturn = .init(assetID: assetID, viewportFraction: 0.5, atLatest: false, atTop: false)
        } else if let anchor = preGroupingAnchor, catalog?.assetIndexes[anchor.assetID] != nil {
            pendingRootReturn = anchor
        } else {
            pendingRootReturn = nil
        }
    }

    func changeScale(coarser: Bool) {
        guard gesture == nil, let next = nextPinchScale(coarser: coarser),
              let focused = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)) else { return }
        if next.isAssets, takeOverReflow() {
            settle(commit: true)
            return
        }
        if transitionSurface != nil {
            completePresentationCleanup()
        }
        focusAssetIndex = representativeIndex(focused)
        pinchCentroid = CGPoint(x: collection.bounds.width / 2, y: focused.frame.midY - collection.contentOffset.y)
        prepareTransition(to: next)
        settle(commit: true)
        if UIAccessibility.isVoiceOverRunning {
            let index = projection?.items.firstIndex { !$0.isHeader && $0.assetRange.contains(focusAssetIndex) }
            let cell = index.flatMap { collection.cellForItem(at: IndexPath(item: $0, section: 0)) }
            UIAccessibility.post(notification: .layoutChanged, argument: cell ?? collection)
        }
    }

    @objc private func coarsen() -> Bool {
        changeScale(coarser: true); return true
    }

    @objc private func refine() -> Bool {
        changeScale(coarser: false); return true
    }

    @objc private func refreshRequested() {
        guard let input else { return }
        Task { [weak self] in
            await input.refresh()
            self?.collection.refreshControl?.endRefreshing()
        }
    }

    func scrollViewWillBeginDragging(_: UIScrollView) {
        cancelLatestScroll()
        guard input?.isActive == true, gesture == nil, animator == nil else { return }
        publishScrollGestureBoundary()
        cancelTransitionWarmup()
        olderExpansionRearmOffset = nil
        newerExpansionRearmOffset = nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isInstalling, gesture == nil, animator == nil, input?.isActive == true else { return }
        if scrollView.contentOffset.y != lastOffset {
            layoutAnchor = nil
        }
        let now = CACurrentMediaTime()
        if let previous = scrollSampleTimestamp, now > previous {
            scrollVelocity = (scrollView.contentOffset.y - lastOffset) / (now - previous)
        }
        scrollSampleTimestamp = now
        updateVisibleHeaderAppearances()
        let gap = bottomGap(for: scrollView)
        input?.scrolled(scrollView.contentOffset.y - lastOffset, gap, scrollView.isDragging || scrollView.isDecelerating)
        lastOffset = scrollView.contentOffset.y
        scheduleViewportPublication()
        scheduleWindowExpansion()
    }

    private func bottomGap(for scrollView: UIScrollView) -> CGFloat {
        isAtLatest ? 0 : max(25, layout.height - scrollView.contentOffset.y - scrollView.bounds.height + scrollView.contentInset.bottom)
    }

    private func publishScrollGestureBoundary() {
        guard let collection, input?.isActive == true else { return }
        input?.scrolled(0, bottomGap(for: collection), false)
    }

    private func headerOpacity(at index: Int) -> CGFloat {
        TimelinePinnedDayHeaderGeometry.opacity(
            at: index,
            frames: layout.frames,
            headers: layout.headerIndices,
            top: collection.contentOffset.y + layout.pinnedHeaderTopInset
        )
    }

    private func headerBackgroundOpacity(at index: Int) -> CGFloat {
        TimelinePinnedDayHeaderGeometry.backgroundOpacity(
            at: index,
            frames: layout.frames,
            headers: layout.headerIndices,
            top: collection.contentOffset.y + layout.pinnedHeaderTopInset
        )
    }

    private func updateVisibleHeaderAppearances() {
        guard scale.isAssets, let projection else { return }
        for path in collection.indexPathsForVisibleItems
            where projection.items.indices.contains(path.item) && projection.items[path.item].isHeader
        {
            guard let cell = collection.cellForItem(at: path) as? TimelineSemanticCollectionCell else { continue }
            cell.setHeaderOpacity(headerOpacity(at: path.item))
            cell.setHeaderBackgroundOpacity(headerBackgroundOpacity(at: path.item))
        }
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        applyOpeningHistoryAfterScroll()
        persistBrowsingPosition()
        publishScrollGestureBoundary()
        viewportTask?.cancel()
        viewportTask = nil
        publishViewport()
        loadOlderIfNeeded()
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            applyOpeningHistoryAfterScroll()
            persistBrowsingPosition()
            publishScrollGestureBoundary()
            viewportTask?.cancel()
            viewportTask = nil
            publishViewport(); loadOlderIfNeeded()
        }
    }

    private func persistBrowsingPosition() {
        guard let input, input.isActive, view.window != nil, input.runtime.pendingBrowsingPosition == nil,
              let save = input.browsingPositionChanged, let anchor = currentBrowsingAnchor(),
              let catalog, let index = catalog.assetIndexes[anchor.assetID]
        else { return }
        let atLibraryEnd = anchor.atLatest && !input.isOpeningWindow
        save(atLibraryEnd ? nil : catalog.assets[index], min(1, max(0, anchor.viewportFraction)))
    }

    private func applyOpeningHistoryAfterScroll() {
        guard gesture == nil, animator == nil, input?.isOpeningWindow == true,
              let deferredInput, !deferredInput.isOpeningWindow else { return }
        update(deferredInput)
    }

    private func loadOlderIfNeeded() {
        guard !showsRankedResults, loadOlderTask == nil, gesture == nil, animator == nil,
              projection?.nodeRange.lowerBound == 0,
              collection.contentOffset.y < collection.bounds.height,
              let input, input.isActive else { return }
        loadOlderTask = Task { [weak self] in
            await input.loadOlder()
            self?.loadOlderTask = nil
        }
    }

    private func publishViewport() {
        guard let input, input.isActive, let catalog, let projection, collection != nil,
              gesture == nil, animator == nil, transitionSurface == nil, !isInstalling else { return }
        publishNearingEnd()
        let visibleItems = collection.indexPathsForVisibleItems.compactMap { path -> TimelineSemanticProjection.Item? in
            guard projection.items.indices.contains(path.item) else { return nil }
            let item = projection.items[path.item]
            return item.isHeader ? nil : item
        }
        let indexes = visibleItems.map(representativeIndex)
        let assets = indexes.map { catalog.assets[$0] }
        let ids = Set(assets.map(\.id))
        if !collection.isDragging, !collection.isDecelerating,
           let item = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        {
            input.focusChanged(catalog.assets[representativeIndex(item)])
        }
        let side = scale.isAssets
            ? visibleItems.map { max($0.frame.width, $0.frame.height) }.max().map { min(2048, max(1, Int(($0 * traitCollection.displayScale).rounded(.up)))) } ?? 1
            : 900
        let target = MediaPixelSize(width: side, height: side)
        if !collection.isDragging, !collection.isDecelerating {
            scheduleTransitionWarmup()
        }
        guard ids != lastVisibleIDs || target != lastPublishedTarget || scale != lastPublishedScale else { return }
        lastVisibleIDs = ids
        lastPublishedTarget = target
        lastPublishedScale = scale
        input.visibleAssetsChanged(assets, target, scale)
    }

    private func publishNearingEnd() {
        guard let input, input.isActive, let nearingEnd = input.nearingEnd, projection != nil,
              gesture == nil, animator == nil, transitionSurface == nil, !isInstalling,
              layout.height - collection.bounds.maxY + collection.contentInset.bottom <= 56 else { return }
        nearingEnd()
    }

    private func scheduleTransitionWarmup() {
        guard transitionWarmTask == nil else { return }
        transitionWarmTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(70))
            } catch {
                return
            }
            guard let self else { return }
            transitionWarmTask = nil
            guard !Task.isCancelled, gesture == nil, animator == nil, transitionSurface == nil,
                  !collection.isDragging, !collection.isDecelerating, input?.isActive == true else { return }
            let interval = Self.signposter.beginInterval("TransitionWarmup", id: Self.signposter.makeSignpostID())
            warmTransitionNeighborhood()
            Self.signposter.endInterval("TransitionWarmup", interval)
        }
    }

    private func cancelTransitionWarmup() {
        transitionWarmTask?.cancel()
        transitionWarmTask = nil
    }

    private func warmTransitionNeighborhood() {
        guard let input, let catalog, let projection, let pipeline = input.media.pipeline,
              let focused = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)) else { return }
        if warmPipeline !== pipeline {
            transitionPrefetcher?.stopPrefetching()
            transitionPrefetcher = ImagePrefetcher(pipeline: pipeline, destination: .memoryCache, maxConcurrentRequestCount: 2)
            warmPipeline = pipeline
            warmedRequests = [:]
        }
        var descriptors: [MediaRequestDescriptor] = []
        var chromePlans = projection.items.filter { $0.frame.intersects(collection.bounds) }.compactMap {
            transitionChromePlan(for: $0, scale: scale, catalog: catalog)
        }
        let adjacentDirections = scale.isAssets ? [true, false] : [false, true]
        for coarser in adjacentDirections {
            guard let nextScale = nextPinchScale(coarser: coarser) else { continue }
            let focus = representativeIndex(focused)
            let next = makeProjection(scale: nextScale, focus: focus)
            let y = offset(for: next, focus: focus, viewportY: focused.frame.midY - collection.contentOffset.y, latest: false)
            let rect = CGRect(origin: CGPoint(x: 0, y: y), size: collection.bounds.size)
            let area = rect.insetBy(dx: 0, dy: -rect.height * 0.25)
            chromePlans += next.items.filter { $0.frame.intersects(area) }.compactMap {
                transitionChromePlan(for: $0, scale: nextScale, catalog: catalog)
            }
            let warmIndexes = TimelineSemanticTransitionPolicy.warmIndexes(
                items: next.items,
                area: area,
                focus: CGPoint(x: area.midX, y: rect.midY)
            )
            descriptors += warmIndexes.map { index in
                let item = next.items[index]
                let asset = catalog.assets[item.assetRange.contains(focus) ? focus : item.assetRange.lowerBound]
                return thumbnailDescriptor(asset: asset, frame: item.frame, scale: nextScale)
            }
        }
        let sourceArea = collection.bounds.insetBy(dx: 0, dy: -collection.bounds.height)
        descriptors += projection.items.filter { !$0.isHeader && $0.frame.intersects(sourceArea) }
            .sorted { abs($0.frame.midY - collection.bounds.midY) < abs($1.frame.midY - collection.bounds.midY) }
            .prefix(24).map { item -> MediaRequestDescriptor in
                let asset = catalog.assets[representativeIndex(item)]
                return thumbnailDescriptor(asset: asset, frame: item.frame, scale: scale)
            }
        var seenDescriptors = Set<MediaRequestDescriptor>()
        let orderedDescriptors = descriptors.filter { seenDescriptors.insert($0).inserted }
        let desired = Set(orderedDescriptors)
        let removed = warmedRequests.filter { !desired.contains($0.key) }.map(\.value)
        transitionPrefetcher?.stopPrefetching(with: removed)
        warmedRequests = warmedRequests.filter { desired.contains($0.key) }
        let additions = orderedDescriptors.compactMap { descriptor -> (MediaRequestDescriptor, ImageRequest)? in
            guard warmedRequests[descriptor] == nil else { return nil }
            return input.media.imageRequest(for: descriptor, priority: .low).map { (descriptor, $0) }
        }
        for (descriptor, request) in additions {
            warmedRequests[descriptor] = request
        }
        transitionPrefetcher?.startPrefetching(with: additions.map(\.1))
        scheduleTransitionChromeWarmup(plans: chromePlans)
    }

    private func scheduleTransitionChromeWarmup(plans: [TransitionChromePlan]) {
        var seen = Set<TransitionChromeKey>()
        let desiredPlans = plans.filter { seen.insert($0.key).inserted }
        let boundedPlans = Array(desiredPlans.prefix(TimelineSemanticTransitionPolicy.warmLimit))
        let desiredKeys = Set(boundedPlans.map(\.key))
        transitionChromeControllers = transitionChromeControllers.filter { desiredKeys.contains($0.key) }

        cancelTransitionChromeWarmup()
        let missingPlans = boundedPlans.filter { transitionChromeControllers[$0.key] == nil }
        guard !missingPlans.isEmpty, gesture == nil, transitionSurface == nil else { return }

        transitionChromeWarmGeneration &+= 1
        let generation = transitionChromeWarmGeneration
        transitionChromeWarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for plan in missingPlans {
                guard !Task.isCancelled, gesture == nil, transitionSurface == nil else { break }
                let controller = UIHostingController(rootView: plan.content)
                controller.safeAreaRegions = []
                controller.view.backgroundColor = .clear
                controller.view.frame = CGRect(origin: .zero, size: plan.size)
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                transitionChromeControllers[plan.key] = controller
                try? await Task.sleep(for: .milliseconds(4))
            }
            if transitionChromeWarmGeneration == generation {
                transitionChromeWarmTask = nil
            }
        }
    }

    private func cancelTransitionChromeWarmup(resetCache: Bool = false) {
        transitionChromeWarmGeneration &+= 1
        transitionChromeWarmTask?.cancel()
        transitionChromeWarmTask = nil
        if resetCache {
            transitionChromeControllers = [:]
            transitionChromeKeysInUse = []
        }
    }

    @objc private func receivedMemoryWarning() {
        interrupted()
        completeProjections.removeAll()
        cancelTransitionChromeWarmup(resetCache: true)
        transitionHostingControllers = []
        transitionHostingControllerPool = []
        transitionHostingControllerCursor = 0
    }

    private func thumbnailSide(in frame: CGRect) -> CGFloat {
        showsRankedResults
            ? max(frame.width, frame.height, TimelineSemanticProjection.searchThumbnailSide(width: lastSize.width, isPhone: traitCollection.userInterfaceIdiom == .phone))
            : max(frame.width, frame.height)
    }

    private func thumbnailDescriptor(asset: TimelineAssetSummary, frame: CGRect, scale: TimelineSemanticScale) -> MediaRequestDescriptor {
        let side = scale.isAssets ? min(2048, max(1, Int((thumbnailSide(in: frame) * traitCollection.displayScale).rounded(.up)))) : 900
        return MediaRequestDescriptor(assetID: asset.id, updatedAt: asset.thumbnailRevision, derivative: .thumbnail,
                                      targetPixels: .init(width: side, height: side), projectsGlobe: scale.isAssets && asset.showsGlobe)
    }

    private func scheduleViewportPublication() {
        guard viewportTask == nil else { return }
        viewportTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            viewportTask = nil
            publishViewport()
        }
    }

    private func scheduleWindowExpansion() {
        guard windowExpansionTask == nil else { return }
        windowExpansionTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            windowExpansionTask = nil
            guard gesture == nil, animator == nil, input?.isActive == true else { return }
            expandWindowIfNeeded()
        }
    }

    private func expandWindowIfNeeded() {
        guard !isExpanding, let projection, let catalog else { return }
        let cells = projection.items.filter { !$0.isHeader }
        guard let firstY = cells.map(\.frame.minY).min(), let lastY = cells.map(\.frame.maxY).max() else { return }
        let viewport = collection.bounds
        let older = viewport.minY - firstY < viewport.height
        let newer = lastY - viewport.maxY < viewport.height
        // Native indicator dragging can jump beyond the materialized window.
        // Rebuild around the destination using metadata, preserving that offset.
        if !cells.contains(where: { $0.frame.intersects(viewport) }) {
            let maximum = maximumOffset(for: layout.height)
            guard viewport.minY >= -collection.contentInset.top, viewport.minY <= maximum else { return }
            _ = completeProjection(at: scale)
            guard let focus = completeProjections[scale]?.nearest(to: viewport.midY) else { return }
            isExpanding = true
            let asset = representativeIndex(focus)
            install(makeProjection(scale: scale, focus: asset), focusing: asset,
                    viewportY: focus.frame.midY - collection.contentOffset.y, latest: false)
            olderExpansionRearmOffset = nil
            newerExpansionRearmOffset = nil
            isExpanding = false
            return
        }
        let expandOlder = older && projection.nodeRange.lowerBound > 0
            && olderExpansionRearmOffset.map { collection.contentOffset.y <= $0 } != false
        let expandNewer = newer && projection.nodeRange.upperBound < catalog.count(at: scale)
            && newerExpansionRearmOffset.map { collection.contentOffset.y >= $0 } != false
        guard expandOlder || expandNewer,
              let focus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)) else { return }
        var lower = expandOlder ? max(0, projection.nodeRange.lowerBound - (scale.isAssets ? 180 : 26)) : projection.nodeRange.lowerBound
        var upper = expandNewer ? min(catalog.count(at: scale), projection.nodeRange.upperBound + (scale.isAssets ? 180 : 26)) : projection.nodeRange.upperBound
        guard lower != projection.nodeRange.lowerBound || upper != projection.nodeRange.upperBound else { return }
        let limit = scale.isAssets ? 1080 : 156
        if upper - lower > limit {
            if expandOlder {
                upper = lower + limit
            } else {
                lower = upper - limit
            }
        }
        isExpanding = true
        let representative = representativeIndex(focus)
        let viewportY = focus.frame.midY - collection.contentOffset.y
        let next = makeProjection(scale: scale, focus: representative, range: lower ..< upper)
        install(next, focusing: representative, viewportY: viewportY, latest: false)
        let rearmDistance = collection.bounds.height * 0.5
        if expandOlder {
            olderExpansionRearmOffset = collection.contentOffset.y - rearmDistance
        }
        if expandNewer {
            newerExpansionRearmOffset = collection.contentOffset.y + rearmDistance
        }
        isExpanding = false
    }

    func openingSource(for asset: TimelineAssetSummary) -> (target: AssetViewerDismissalTarget, image: UIImage?)? {
        guard gesture == nil, animator == nil, scale.isAssets, let projection,
              let index = projection.items.firstIndex(where: { !$0.isHeader && $0.id == asset.id }),
              let target = dismissalTarget(assetID: asset.id, aspectRatio: asset.thumbnailAspectRatio),
              let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell,
              cell.nodeID == asset.id, cell.coverAssetID == asset.id, !cell.isHidden
        else { return nil }
        // Retain the displayed pixels before presentation changes timeline ownership.
        // A valid frame is useful even when its thumbnail has not finished loading.
        let image = cell.coverImageAssetID == asset.id ? cell.coverImage : nil
        return (target, image ?? cachedImage(asset: asset, frame: projection.items[index].frame))
    }

    func revealForViewerReturn(_ asset: TimelineAssetSummary) -> Bool {
        guard scale.isAssets, viewIfLoaded?.window != nil,
              collection.bounds.height > 0, let catalog, let index = catalog.assetIndexes[asset.id]
        else { return false }
        cancelLatestScroll()
        let visible = collection.bounds.inset(by: UIEdgeInsets(
            top: layout.pinnedHeaderTopInset, left: 0,
            bottom: collection.contentInset.bottom, right: 0
        ))
        if projection?.items.first(where: { $0.id == asset.id }).map({ visible.contains($0.frame) }) != true {
            layoutAnchor = nil
            install(makeProjection(scale: scale, focus: index), focusing: index,
                    viewportY: collection.bounds.height / 2, latest: false)
        }
        return dismissalTarget(assetID: asset.id, aspectRatio: asset.thumbnailAspectRatio) != nil
    }

    func dismissalTarget(assetID: String, aspectRatio: Double) -> AssetViewerDismissalTarget? {
        guard scale.isAssets, let projection, let item = projection.items.first(where: { $0.id == assetID }) else { return nil }
        let viewport = showsRankedResults
            ? collection.bounds.inset(by: UIEdgeInsets(top: collection.contentInset.top, left: 0,
                                                       bottom: input?.viewerBottomClearance ?? collection.contentInset.bottom, right: 0))
            : collection.bounds
        guard item.frame.intersects(viewport) else { return nil }
        let fitted = scale == .natural
            ? TimelineThumbnailGeometry.renderedImageRect(in: item.frame.size, aspectRatio: aspectRatio, naturalAspectProgress: 1)
            : CGRect(origin: .zero, size: item.frame.size)
        let frame = collection.convert(fitted.offsetBy(dx: item.frame.minX, dy: item.frame.minY), to: nil)
        return AssetViewerDismissalTarget(imageFrame: frame, cornerRadius: radius(scale), fillsFrame: scale == .square)
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let active = input?.isActive == true
        let hasFocus = focusedItem(at: recognizer.location(in: collection)) != nil
        return active && hasFocus
    }

    func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool {
        // UIKit/SwiftUI ancestor recognizers must not veto the two-finger path.
        // Our one-finger pan is explicitly suspended once the pinch begins.
        true
    }
}
