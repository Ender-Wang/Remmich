// Adapted from Mimich. See GlobeThumbnail.swift for the MIT notice.
import CoreGraphics
import Foundation
import Metal
import MetalKit
import SwiftUI
import UIKit

nonisolated enum SphereTexture {
    static func make(_ image: CGImage, device: any MTLDevice) -> (any MTLTexture)? {
        let width = min(image.width, 4096), height = width / 2
        // ImageIO can return XRGB JPEGs. Normalize the channel order and color space
        // explicitly so the unused byte never becomes a sampled color channel.
        let layout = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: layout),
              let bytes = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard !Task.isCancelled else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        withExtendedLifetime(context) {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: bytes, bytesPerRow: context.bytesPerRow)
        }
        return texture
    }
}

/// One shared pipeline, with textures owned only by the currently presented photo.
nonisolated struct SphereRenderer: Sendable {
    let pipeline: any MTLRenderPipelineState
    let queue: any MTLCommandQueue
    static let shared = SphereRenderer()

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "sphereVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "sphereFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.pipeline = pipeline
        self.queue = queue
    }

    @concurrent static func texture(_ image: CGImage) async -> (any MTLTexture)? {
        guard let renderer = shared, !Task.isCancelled else { return nil }
        return SphereTexture.make(image, device: renderer.queue.device)
    }

    /// A fullscreen triangle. Only the longitude repeats. The same rotation is used by SphereCamera.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    vertex float4 sphereVertex(uint i [[vertex_id]]) {
        return float4(i == 1 ? 3.0f : -1.0f, i == 2 ? 3.0f : -1.0f, 0, 1);
    }
    fragment float4 sphereFragment(float4 position [[position]],
                                   constant float4 &camera [[buffer(0)]],
                                   constant float2 &size [[buffer(1)]],
                                   texture2d<float> photo [[texture(0)]]) {
        float2 p = (2.0f * position.xy - size) / (size.y * camera.w);
        float up = camera.y - p.y * camera.z;
        float depth = camera.z + p.y * camera.y;
        float longitude = camera.x + atan2(p.x, depth);
        float latitude = atan2(up, length(float2(p.x, depth)));
        float2 uv = float2(0.5f + longitude / (2.0f * M_PI_F), 0.5f - latitude / M_PI_F);
        constexpr sampler linearSampler(coord::normalized, s_address::repeat, t_address::clamp_to_edge, filter::linear);
        return photo.sample(linearSampler, uv);
    }
    """
}

struct SphereSurface: UIViewRepresentable, Animatable {
    let texture: any MTLTexture
    var camera: SphereCamera
    let firstFrame: (Bool) -> Void

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { .init(camera.yaw, .init(camera.pitch, camera.zoom)) }
        set { camera = SphereCamera(yaw: newValue.first, pitch: newValue.second.first, zoom: newValue.second.second) }
    }

    func makeUIView(context _: Context) -> Canvas {
        let view = Canvas(frame: .zero, device: texture.device)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Canvas, context _: Context) {
        if !view.reported { view.firstFrame = firstFrame }
        guard view.texture !== texture || view.camera != camera else { return }
        view.texture = texture
        view.camera = camera
        view.setNeedsDisplay()
    }

    static func dismantleUIView(_ view: Canvas, coordinator _: ()) {
        view.firstFrame = nil
        view.texture = nil
        view.releaseDrawables()
    }

    final class Canvas: MTKView {
        var texture: (any MTLTexture)?
        var camera = SphereCamera()
        var firstFrame: ((Bool) -> Void)?
        private(set) var reported = false

        override func layoutSubviews() {
            super.layoutSubviews()
            setNeedsDisplay()
        }

        override func draw(_: CGRect) {
            guard let texture, window != nil, drawableSize.width > 0, drawableSize.height > 0 else { return }
            guard let renderer = SphereRenderer.shared,
                  let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
                  let buffer = renderer.queue.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)
            else {
                Task { @MainActor [weak self] in self?.report(false) }
                return
            }
            var pose = SIMD4<Float>(Float(camera.yaw), Float(sin(camera.pitch)), Float(cos(camera.pitch)), Float(camera.zoom))
            var size = SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height))
            encoder.setRenderPipelineState(renderer.pipeline)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentBytes(&pose, length: MemoryLayout.size(ofValue: pose), index: 0)
            encoder.setFragmentBytes(&size, length: MemoryLayout.size(ofValue: size), index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            if !reported {
                buffer.addCompletedHandler { [weak self] command in
                    let success = command.status == .completed
                    Task { @MainActor in self?.report(success) }
                }
            }
            buffer.present(drawable)
            buffer.commit()
        }

        private func report(_ success: Bool) {
            guard !reported else { return }
            reported = true
            firstFrame?(success)
            firstFrame = nil
        }
    }
}
