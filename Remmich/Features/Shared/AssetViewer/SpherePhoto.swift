import CoreGraphics
import Foundation
import Metal
import Nuke
import SwiftUI
import UIKit

nonisolated struct ViewerPhotoMode: Equatable {
    enum Sphere: Equatable {
        case waiting, unavailable, flat, active
    }

    var sphere = Sphere.waiting
    var interacted = false
    var action = 0

    var sphereReady: Bool { sphere == .active || sphere == .flat }

    func waitsForSphere(tagged: Bool, zoomed: Bool) -> Bool {
        tagged && sphere == .waiting && !interacted && !zoomed
    }

    mutating func firstFrame(zoomed: Bool) {
        guard !sphereReady else { return }
        sphere = interacted || zoomed ? .flat : .active
    }

    static func isCandidate(type: String?, filename: String?, metadata: SphereMetadata) -> Bool {
        guard metadata.fullCanvas else { return false }
        if let type, !type.isEmpty {
            return type.uppercased() == "EQUIRECTANGULAR"
        }
        return metadata.tagged || filename?.lowercased().hasSuffix(".insp") == true
    }
}

struct SpherePhoto: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: UIImage
    let type: String?
    let filename: String?
    let pipeline: ImagePipeline?
    let request: ImageRequest?
    let settled: Bool
    let zoomed: Bool
    let showingInfo: Bool
    let toggleChrome: () -> Void
    @Binding var mode: ViewerPhotoMode

    @State private var texture: (any MTLTexture)?
    @State private var home = SphereCamera()
    @State private var camera = SphereCamera()
    @State private var ready = false
    @GestureState private var pinch: MagnifyGesture.Value?
    @GestureState private var drag: CGSize = .zero

    private struct Source: Hashable {
        let image: ObjectIdentifier
        let type: String?
        let insp: Bool
    }

    var body: some View {
        GeometryReader { geometry in
            if let texture {
                let size = geometry.size
                let active = mode.sphere == .active
                Color.clear
                    .overlay {
                        SphereSurface(texture: texture, camera: pose(in: size)) { success in
                            if success {
                                ready = true
                            } else {
                                invalidate()
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 3)
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            if pinch == nil {
                                camera = camera.dragged(value.translation, in: size)
                            }
                        }, isEnabled: !showingInfo)
                    .simultaneousGesture(MagnifyGesture()
                        .updating($pinch) { value, state, _ in state = value }
                        .onEnded { camera = camera.zoomed(to: camera.zoom * $0.magnification, around: $0.startLocation, in: size) },
                        isEnabled: !showingInfo)
                    .onTapGesture(count: 2) { reset() }
                    .onTapGesture(perform: toggleChrome)
                    .accessibilityElement()
                    .accessibilityLabel("360° photo")
                    .accessibilityAction(named: "Look left") { camera = camera.looking(x: -.pi / 6, y: 0) }
                    .accessibilityAction(named: "Look right") { camera = camera.looking(x: .pi / 6, y: 0) }
                    .accessibilityAction(named: "Look up") { camera = camera.looking(x: 0, y: .pi / 6) }
                    .accessibilityAction(named: "Look down") { camera = camera.looking(x: 0, y: -.pi / 6) }
                    .accessibilityAction(named: "Reset View", reset)
                    .opacity(active ? 1 : ready ? 0 : 0.001)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: active)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
            }
        }
        .onChange(of: ready && settled, initial: true) { _, canEnter in
            if canEnter { mode.firstFrame(zoomed: zoomed) }
        }
        .task(id: Source(image: ObjectIdentifier(image), type: type, insp: filename?.lowercased().hasSuffix(".insp") == true)) {
            await prepare()
        }
    }

    private func pose(in size: CGSize) -> SphereCamera {
        if let pinch {
            return camera.zoomed(to: camera.zoom * pinch.magnification, around: pinch.startLocation, in: size)
        }
        return camera.dragged(drag, in: size)
    }

    private func reset() {
        var destination = home
        destination.yaw = camera.yaw + (home.yaw - camera.yaw).remainder(dividingBy: 2 * .pi)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            camera = destination
        }
    }

    private func invalidate() {
        mode.sphere = .unavailable
        ready = false
        texture = nil
    }

    private func prepare() async {
        guard let bitmap = image.cgImage, image.imageOrientation == .up,
              SphereMetadata.matchesCanvas(width: bitmap.width, height: bitmap.height)
        else {
            invalidate()
            return
        }
        let metadata = await Self.metadata(pipeline: pipeline, request: request)
        guard !Task.isCancelled else { return }
        guard ViewerPhotoMode.isCandidate(type: type, filename: filename, metadata: metadata) else {
            invalidate()
            return
        }
        let next = await SphereRenderer.texture(bitmap)
        guard !Task.isCancelled else { return }
        guard let next else {
            if texture == nil { invalidate() }
            return
        }
        let initial = SphereCamera(yaw: metadata.yaw ?? home.yaw, pitch: metadata.pitch ?? home.pitch)
        // Late heading metadata can refine Reset View without moving a visible camera.
        if !ready, camera == home, drag == .zero, pinch == nil { camera = initial }
        home = initial
        texture = next
    }

    @concurrent private static func metadata(pipeline: ImagePipeline?, request: ImageRequest?) async -> SphereMetadata {
        if let pipeline, var request {
            request.thumbnail = nil
            request.processors = []
            if let data = pipeline.cache.cachedData(for: request) {
                return SphereMetadata(data)
            }
        }
        return SphereMetadata { _ in nil }
    }
}
