import CoreGraphics
import Foundation

/// The row sequence starts at the newest asset, or rank zero for Search.
/// Only the timeline reverses the vertical order when emitting frames.
nonisolated struct TimelineGallery {
    let width: CGFloat
    let columns: Int
    let spacing: CGFloat

    var target: CGFloat {
        max(1, (width - CGFloat(columns - 1) * spacing) / CGFloat(columns))
    }

    private struct Row {
        let indices: Range<Int>
        let height: CGFloat
    }

    private struct Section {
        let indices: Range<Int>
        let rows: [Row]
    }

    private static func ratio(_ asset: TimelineAssetSummary) -> CGFloat {
        let value = asset.thumbnailAspectRatio
        return value.isFinite && value > 0 ? CGFloat(value) : 1
    }

    private func rows(_ range: Range<Int>, assets: [TimelineAssetSummary], ranked: Bool) -> [Row] {
        var result: [Row] = []
        var start = 0
        while start < range.count {
            var end = start
            var sum: CGFloat = 0
            var height = CGFloat.greatestFiniteMagnitude
            while end < range.count {
                let index = ranked ? range.lowerBound + end : range.upperBound - end - 1
                let next = sum + Self.ratio(assets[index])
                let fit = (width - CGFloat(end - start) * spacing) / next
                if end > start, fit <= 0 || height - target < target - fit {
                    break
                }
                height = fit
                sum = next
                end += 1
                if height <= target { break }
            }
            let indices = ranked
                ? (range.lowerBound + start) ..< (range.lowerBound + end)
                : (range.upperBound - end) ..< (range.upperBound - start)
            result.append(Row(indices: indices, height: end == range.count ? min(target, height) : height))
            start = end
        }
        return result
    }

    /// Build from newest to oldest. Only the last row (displayed at the top)
    /// can absorb earlier dates. Keep each date under a single sticky header.
    private func sections(_ catalog: TimelineSemanticCatalog) -> [Section] {
        let assets = catalog.assets
        guard catalog.showsDayHeaders else {
            return [Section(indices: assets.indices, rows: rows(assets.indices, assets: assets, ranked: catalog.preservesSearchRanking))]
        }
        let days = catalog.groups[.day, default: []]
        var result: [Section] = []
        var upper = days.count
        while upper > 0 {
            var lower = upper - 1
            let day = days[lower].assets
            var sectionRows = rows(day, assets: assets, ranked: false)
            var boundary = sectionRows.removeLast()
            var sum = boundary.indices.reduce(CGFloat.zero) { $0 + Self.ratio(assets[$1]) }
            // Catalog dates are capture-local midnights represented in UTC.
            packing: while lower > 0, days[lower].date.timeIntervalSince(days[lower - 1].date) < 7 * 86400 {
                let earlier = days[lower - 1].assets
                let combined = earlier.lowerBound ..< boundary.indices.upperBound
                let available = width - CGFloat(combined.count - 1) * spacing
                let minimumHeight = target * 0.9
                for index in earlier {
                    sum += Self.ratio(assets[index])
                    if sum * minimumHeight > available { break packing }
                }
                boundary = Row(indices: combined, height: min(target, available / sum))
                lower -= 1
            }
            sectionRows.append(boundary)
            result.append(Section(indices: boundary.indices.lowerBound ..< day.upperBound, rows: sectionRows))
            upper = lower
        }
        return result.reversed()
    }

    func projection(catalog: TimelineSemanticCatalog, inset: CGFloat) -> TimelineSemanticProjection {
        typealias Projection = TimelineSemanticProjection
        let ranked = catalog.preservesSearchRanking
        let assets = catalog.assets
        var items: [Projection.Item] = []
        items.reserveCapacity(assets.count + catalog.count(at: .day))
        var y: CGFloat = ranked ? Projection.searchTopPadding : 0
        for section in sections(catalog) {
            let range = section.indices
            if catalog.showsDayHeaders, let index = catalog.index(containing: range.lowerBound, scale: .day) {
                let day = catalog.groups[.day]![index]
                let id = range == day.assets ? day.id : "\(day.id):\(assets[range.upperBound - 1].id)"
                items.append(.init(id: "header:\(id)", nodeIndex: range.lowerBound, assetRange: range,
                                   frame: CGRect(x: 0, y: y, width: width + 2 * inset, height: 36),
                                   isHeader: true, isFeatured: false))
                y += 36
            }
            let rows = section.rows
            for offset in rows.indices {
                let row = rows[ranked ? offset : rows.count - offset - 1]
                var x = inset
                for position in row.indices {
                    let index = ranked ? position : row.indices.upperBound - 1 - (position - row.indices.lowerBound)
                    let asset = assets[index]
                    let frame = CGRect(x: x, y: y, width: row.height * Self.ratio(asset), height: row.height)
                    items.append(.init(id: asset.id, nodeIndex: index, assetRange: index ..< index + 1,
                                       frame: frame, isHeader: false, isFeatured: false))
                    x = frame.maxX + spacing
                }
                y += row.height + spacing
            }
        }
        return Projection(scale: .natural, nodeRange: assets.indices, items: items,
                          height: y - spacing + Projection.bottomPadding)
    }

    static func dateRange(from start: Date, to end: Date, locale: Locale = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        if calendar.isDate(start, inSameDayAs: end) {
            return TimelineCaptureDateFormatting.string(from: start, dateStyle: .long, timeStyle: .none, locale: locale)
        }
        var style = Date.IntervalFormatStyle().month(.abbreviated).day().year()
        style.timeZone = calendar.timeZone
        style.locale = locale
        let interval = (start ..< end).formatted(style)
        guard locale.language.languageCode == "en" else { return interval }
        let separator = calendar.isDate(start, equalTo: end, toGranularity: .month) ? "–" : " – "
        return interval.components(separatedBy: "–").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: separator)
    }
}
