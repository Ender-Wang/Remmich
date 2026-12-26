// Adapted from Mimich. See GlobeThumbnail.swift for the MIT notice.
import CoreGraphics
import Foundation

/// A perspective camera inside a unit sphere. Forward points at the center of the texture.
nonisolated struct SphereCamera: Equatable {
    var yaw: Double = 0
    var pitch: Double = 0
    var zoom: Double = 1

    static let maximumZoom = 1 / tan(Double.pi / 24) // Vertical field of view from 90° to 15°.

    func looking(x: Double, y: Double) -> Self {
        Self(yaw: (yaw + x).remainder(dividingBy: 2 * .pi),
             pitch: min(.pi / 2, max(-.pi / 2, pitch + y)), zoom: zoom)
    }

    func dragged(_ delta: CGSize, in size: CGSize) -> Self {
        let radians = 2 * atan(1 / zoom) / max(1, size.height)
        return looking(x: -delta.width * radians, y: delta.height * radians)
    }

    func direction(x: Double, y: Double) -> (longitude: Double, latitude: Double) {
        let depth = cos(pitch) - y * sin(pitch)
        return (yaw + atan2(x, depth), atan2(sin(pitch) + y * cos(pitch), hypot(x, depth)))
    }

    func zoomed(to value: Double, around point: CGPoint?, in size: CGSize) -> Self {
        let target = min(Self.maximumZoom, max(1, value))
        guard let point, size.height > 0, target != zoom else {
            return Self(yaw: yaw, pitch: pitch, zoom: target)
        }
        let dx = (2 * point.x - size.width) / size.height
        let dy = 1 - 2 * point.y / size.height
        let ray = direction(x: dx / zoom, y: dy / zoom)
        let x = dx / target, y = dy / target
        // Solve for the new pitch first, then rotate in longitude to keep the pointer's ray fixed.
        let sine = sin(ray.latitude) * sqrt(1 + x * x / (1 + y * y))
        let angle = asin(min(1, max(-1, sine)))
        let alternate = (angle < 0 ? -Double.pi : Double.pi) - angle
        let closest = [angle, alternate].map { $0 - atan(y) }
            .min { abs($0 - pitch) < abs($1 - pitch) } ?? pitch
        var result = looking(x: 0, y: closest - pitch)
        result.zoom = target
        return result.looking(x: ray.longitude - result.direction(x: x, y: y).longitude, y: 0)
    }
}
