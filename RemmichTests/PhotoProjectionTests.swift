import CoreGraphics
import Foundation
import Nuke
import Testing
import UIKit
@testable import Remmich

struct PhotoProjectionTests {
    private func asset(ratio: Double, projection: String? = nil, kind: TimelineMediaKind = .image) -> TimelineAssetSummary {
        let date = Date(timeIntervalSinceReferenceDate: 0)
        return TimelineAssetSummary(
            id: "wide", ownerID: "owner", capturedAt: date, uploadedAt: date,
            localOffsetHours: 0, mediaKind: kind, durationMilliseconds: nil, aspectRatio: ratio,
            isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
            projectionType: projection, thumbhash: nil, thumbnailRevision: date
        )
    }

    @Test func onlyTaggedSpheresReserveASquareInNaturalAspect() throws {
        let sphere = asset(ratio: 2, projection: "equirectangular")
        #expect(sphere.showsGlobe)
        #expect(sphere.aspectRatio == 2)
        #expect(!asset(ratio: 2).showsGlobe)
        #expect(!asset(ratio: 2, projection: "CYLINDRICAL").showsGlobe)
        #expect(!asset(ratio: 2, projection: "EQUIRECTANGULAR", kind: .video).showsGlobe)
        #expect(!asset(ratio: 1.5, projection: "EQUIRECTANGULAR").showsGlobe)
        let layout = TimelineGallery(width: 400, columns: 4, spacing: 4)
        let projection = layout.projection(catalog: TimelineSemanticCatalog(assets: [sphere]), inset: 0)
        let frame = try #require(projection.items.first { !$0.isHeader }?.frame)
        #expect(frame.width == frame.height)
        #expect(TimelineAssetThumbnail.thumbnailDescriptor(for: sphere, points: 100, scale: 2).projectsGlobe)
    }

    @Test @MainActor func globeRetainsTheSharpestCompletedThumbnailForOpening() {
        let cache = ImageCache(costLimit: 1024 * 1024, countLimit: 4)
        let sphere = asset(ratio: 2, projection: "EQUIRECTANGULAR")
        let scope = MediaAccountScope(session: .fixture)
        let key = GlobeProcessor.sourceKey(assetID: sphere.id, revision: sphere.thumbnailRevision, scope: scope)
        let processor = GlobeProcessor(cache: cache, sourceKey: key)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let request = ImageRequest(url: nil)
        for (width, preview) in [(128, true), (128, false), (64, false)] {
            let size = CGSize(width: width, height: width / 2)
            let source = UIGraphicsImageRenderer(size: size, format: format).image { context in
                context.fill(CGRect(origin: .zero, size: size))
            }
            let input = ImageContainer(image: source, isPreview: preview)
            let response = ImageResponse(container: input, request: request)
            let tile = processor.process(input, context: .init(request: request, response: response, isCompleted: !preview))
            #expect(tile.image.size.width == tile.image.size.height)
            #expect(tile.isPreview == preview)
            if preview {
                #expect(cache[key] == nil)
            } else {
                #expect(cache[key]?.image.size == CGSize(width: 128, height: 64))
            }
        }
        let updated = GlobeProcessor.sourceKey(assetID: sphere.id, revision: sphere.thumbnailRevision.addingTimeInterval(1), scope: scope)
        #expect(cache[updated] == nil)
    }

    @Test func panoramaFillsHeightAndBoundsBothEndsAfterRotation() throws {
        #expect(asset(ratio: 2.5).isPanorama)
        #expect(!asset(ratio: 2.49).isPanorama)
        #expect(!asset(ratio: 3, kind: .video).isPanorama)
        for viewport in [CGSize(width: 402, height: 874), CGSize(width: 874, height: 402)] {
            let fit = try #require(PanoramaFit(ratio: 4, viewport: viewport))
            #expect(abs(fit.rect(center: 0.5).height - viewport.width / 4) < 0.001)
            #expect(fit.rect(center: 0).minX == 0)
            #expect(abs(fit.rect(center: 1).maxX - viewport.width) < 0.001)
            #expect(abs(fit.rect(center: 0.6).midX / viewport.width - 0.6) < 0.001)
            #expect(PanoramaFit(ratio: 2, viewport: viewport) == nil)
            #expect(PanoramaFit(ratio: 100, viewport: viewport) == nil)
        }
    }

    @Test func fullCanvasAndProjectionAreBothRequired() {
        let empty = SphereMetadata { _ in nil }
        #expect(!ViewerPhotoMode.isCandidate(type: nil, filename: "flat.jpg", metadata: empty))
        #expect(ViewerPhotoMode.isCandidate(type: nil, filename: "pano.InSp", metadata: empty))
        #expect(!ViewerPhotoMode.isCandidate(type: "CUBEFACE", filename: "pano.insp", metadata: empty))
        var tags = ["ProjectionType": "equirectangular", "FullPanoWidthPixels": "4000", "FullPanoHeightPixels": "2000",
                    "CroppedAreaImageWidthPixels": "4000", "CroppedAreaImageHeightPixels": "2000",
                    "InitialViewHeadingDegrees": "210", "InitialViewPitchDegrees": "15"]
        let metadata = SphereMetadata { tags[$0] }
        #expect(ViewerPhotoMode.isCandidate(type: nil, filename: nil, metadata: metadata))
        #expect(abs((metadata.yaw ?? 0) - .pi / 6) < 0.0001)
        tags["CroppedAreaLeftPixels"] = "20"
        let cropped = SphereMetadata { tags[$0] }
        #expect(!ViewerPhotoMode.isCandidate(type: "EQUIRECTANGULAR", filename: nil, metadata: cropped))
    }

    @Test func taggedOpeningWaitsForTheCameraUnlessProjectionFails() {
        var mode = ViewerPhotoMode()
        #expect(mode.waitsForSphere(tagged: true, zoomed: false))
        #expect(!mode.waitsForSphere(tagged: false, zoomed: false))
        #expect(!mode.waitsForSphere(tagged: true, zoomed: true))
        mode.sphere = .unavailable
        #expect(!mode.waitsForSphere(tagged: true, zoomed: false))
        #expect(!mode.sphereReady)
        mode.firstFrame(zoomed: false)
        #expect(mode.sphereReady && mode.sphere == .active)
        mode.sphere = .flat
        #expect(mode.sphereReady && !mode.waitsForSphere(tagged: true, zoomed: false))
    }

    @Test func lateFrameCannotOverrideFlatOrZoom() {
        var mode = ViewerPhotoMode()
        mode.firstFrame(zoomed: false)
        #expect(mode.sphere == .active)
        mode.sphere = .flat
        mode.firstFrame(zoomed: false)
        #expect(mode.sphere == .flat)
        mode = ViewerPhotoMode(interacted: true)
        mode.firstFrame(zoomed: false)
        #expect(mode.sphere == .flat)
        mode = ViewerPhotoMode()
        mode.firstFrame(zoomed: true)
        #expect(mode.sphere == .flat)
    }

    @Test func pinchKeepsTheSameRayAndDraggingWrapsOnlyLongitude() {
        let camera = SphereCamera(yaw: 3.1, pitch: 0.28)
        let zoom = camera.zoomed(to: 3, around: CGPoint(x: 900, y: 150), in: CGSize(width: 1200, height: 600))
        let a = camera.direction(x: 1, y: 0.5)
        let b = zoom.direction(x: 1 / zoom.zoom, y: 0.5 / zoom.zoom)
        #expect(abs((a.longitude - b.longitude).remainder(dividingBy: 2 * .pi)) < 0.00001)
        #expect(abs(a.latitude - b.latitude) < 0.00001)
        #expect(camera.looking(x: 0.2, y: 3).yaw < 0)
        #expect(camera.looking(x: 0, y: 3).pitch == .pi / 2)
    }

    @Test func globeHasTransparentCornersAndCorrectOrientation() throws {
        let context = try #require(CGContext(data: nil, width: 128, height: 64, bitsPerComponent: 8,
                                             bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 64))
        context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        context.fill(CGRect(x: 64, y: 32, width: 64, height: 32))
        let source = try #require(context.makeImage())
        let globe = try #require(GlobeThumbnail.project(source))
        #expect(globe.width == 64 && globe.height == 64)
        #expect(GlobeThumbnail.project(globe) == nil)
        let bytes = try #require(globe.dataProvider?.data) as Data
        #expect(bytes[3] == 0)
        #expect(bytes[20 * globe.bytesPerRow + 40 * 4 + 1] == 255)
        #expect(bytes[40 * globe.bytesPerRow + 40 * 4] == 255)
    }
}
