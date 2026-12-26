/*
  Adapted from Mimich (afaa587). This notice also covers the adapted
  camera and Metal code in SphereCamera.swift and SphereRenderer.swift.

 MIT License

 Copyright (c) 2026 Alessandro Craciun

 Permission is hereby granted, free of charge, to any person obtaining a copy
 of this software and associated documentation files (the "Software"), to deal
 in the Software without restriction, including without limitation the rights
 to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 copies of the Software, and to permit persons to whom the Software is
 furnished to do so, subject to the following conditions:

 The above copyright notice and this permission notice shall be included in all
 copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 SOFTWARE.
 */

import CoreGraphics
import Foundation
import ImageIO
import Nuke
import UIKit

nonisolated struct GlobeProcessor: ImageProcessing {
    let identifier = "remmich.globe.v1"
    let cache: (any ImageCaching)?
    let sourceKey: ImageCacheKey

    static func sourceKey(assetID: String, revision: Date, scope: MediaAccountScope) -> ImageCacheKey {
        let source = MediaRequestDescriptor(assetID: assetID, updatedAt: revision, derivative: .thumbnail, targetPixels: nil)
        return ImageCacheKey(key: "sphere-source|" + source.cacheKey(in: scope))
    }

    func process(_ image: UIImage) -> UIImage? {
        project(image, cacheSource: false)
    }

    func process(_ container: ImageContainer, context: ImageProcessingContext) -> ImageContainer {
        var output = container
        // Progressive scans can have the same pixel dimensions as the final image.
        output.image = project(container.image, cacheSource: context.isCompleted && !container.isPreview)
        return output
    }

    private func project(_ image: UIImage, cacheSource: Bool) -> UIImage {
        guard image.imageOrientation == .up, let bitmap = image.cgImage,
              let globe = GlobeThumbnail.project(bitmap) else { return image }
        // Keep the projection input in the same bounded memory cache as the tile.
        // A smaller filmstrip thumbnail should never replace a sharper starting view.
        if cacheSource, let cache, (cache[sourceKey]?.image.cgImage?.width ?? 0) < bitmap.width {
            cache[sourceKey] = ImageContainer(image: image)
        }
        return UIImage(cgImage: globe, scale: image.scale, orientation: .up)
    }
}

/// Orthographic view of the front hemisphere. Runs once per grid rendition on the thumbnail queue.
nonisolated enum GlobeThumbnail {
    static func project(_ image: CGImage) -> CGImage? {
        let side = image.height
        guard SphereMetadata.matchesCanvas(width: image.width, height: side),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let format = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let source = CGContext(data: nil, width: side * 2, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side * 8, space: space, bitmapInfo: format),
            let output = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                   bytesPerRow: side * 4, space: space, bitmapInfo: format),
            let input = source.data?.assumingMemoryBound(to: UInt32.self),
            let pixels = output.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
        source.draw(image, in: CGRect(x: 0, y: 0, width: side * 2, height: side))
        output.clear(CGRect(x: 0, y: 0, width: side, height: side))
        return withExtendedLifetime(source) {
            let radius = Double(side) / 2
            let units = Double(side) / .pi
            for row in 0 ..< side {
                guard !Task.isCancelled else { return nil }
                let y = (Double(row) + 0.5 - radius) / radius
                let halfWidth = radius * sqrt(1 - y * y)
                let start = Int(ceil(radius - halfWidth - 0.5))
                let sourceRow = Int(radius + asin(y) * units) * side * 2
                for column in start ..< (side - start) {
                    let x = (Double(column) + 0.5 - radius) / halfWidth
                    let longitude = asin(max(-1, min(1, x)))
                    let index = sourceRow + Int(Double(side) + longitude * units)
                    pixels[row * side + column] = input[index]
                }
            }
            return output.makeImage()
        }
    }
}

/// Present only on 2:1 candidates. Many server previews have no embedded XMP.
nonisolated struct SphereMetadata: Sendable {
    let fullCanvas: Bool
    let tagged: Bool
    let yaw: Double?
    let pitch: Double?

    static func matchesCanvas(width: Int, height: Int) -> Bool {
        height > 2 && abs(width - 2 * height) <= 2
    }

    init(_ data: Data) {
        let metadata = CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCopyMetadataAtIndex($0, 0, nil) }
        self.init { name in
            guard let metadata else { return nil }
            return CGImageMetadataCopyStringValueWithPath(metadata, nil, "GPano:\(name)" as CFString) as String?
        }
    }

    init(read: (String) -> String?) {
        func number(_ key: String) -> Double? {
            guard let text = read(key), let value = Double(text), value.isFinite else { return nil }
            return value
        }
        func complete(_ axis: String, _ offset: String) -> Bool {
            let full = "FullPano\(axis)Pixels", cropped = "CroppedAreaImage\(axis)Pixels"
            if read(offset) != nil, number(offset) != 0 { return false }
            if read(full) == nil, read(cropped) == nil { return true }
            guard let size = number(full), size > 0, size == number(cropped) else { return false }
            return true
        }
        let fullWidth = number("FullPanoWidthPixels"), fullHeight = number("FullPanoHeightPixels")
        let validSize = (fullWidth == nil && fullHeight == nil) ||
            (fullWidth != nil && fullHeight != nil && abs((fullWidth ?? 0) - (fullHeight ?? 0) * 2) <= 2)
        tagged = read("ProjectionType")?.lowercased() == "equirectangular"
        fullCanvas = validSize && (read("ProjectionType")?.lowercased() ?? "equirectangular") == "equirectangular"
            && complete("Width", "CroppedAreaLeftPixels") && complete("Height", "CroppedAreaTopPixels")
        yaw = number("InitialViewHeadingDegrees").map {
            ($0 - (number("PoseHeadingDegrees") ?? 180)).remainder(dividingBy: 360) * .pi / 180
        }
        pitch = number("InitialViewPitchDegrees").map { min(90, max(-90, $0)) * .pi / 180 }
    }
}
