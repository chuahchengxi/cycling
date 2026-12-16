import UIKit

/// Local Web Mercator cells built by scripts/map/vectors.py. Geometry is decoded once
/// per neighbourhood and drawn at the requested scale, never enlarged from a bitmap.
nonisolated final class VectorMap: @unchecked Sendable {
    static let shared = VectorMap()
    private let data: Data
    private var index: [Int: Range<Int>] = [:]
    private let cells = NSCache<NSNumber, Cell>()
    private let images = NSCache<NSNumber, NSData>()

    private init() {
        cells.totalCostLimit = 16 * 1024 * 1024
        images.totalCostLimit = 12 * 1024 * 1024
        data = Bundle.main.url(forResource: "vectors", withExtension: "pack")
            .flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) } ?? Data()
        guard data.count >= 20, data.prefix(4) == Data("VEC1".utf8) else { return }
        data.withUnsafeBytes { raw in
            func word(_ i: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: i, as: UInt32.self).littleEndian) }
            let count = word(4)
            guard count <= (data.count - 20) / 16 else { return }
            for i in 0..<count {
                let p = 20 + i * 16, start = word(p+8), end = start + word(p+12)
                guard start >= 20 + count * 16, end <= data.count else { continue }
                index[word(p) << 16 | word(p+4)] = start..<end
            }
        }
    }

    private struct Layer {
        let width: CGFloat
        let casing, covered: Bool
        let colors: [UIColor]
        let paths: [CGPath]
    }

    private struct Label {
        let zoom: Int
        let angle: CGFloat
        let point: CGPoint
        let colors: [UIColor]
        let text: String
    }

    private final class Cell {
        let layers: [Layer]
        let labels: [Label]

        init?(_ raw: UnsafeRawBufferPointer) {
            var layers = [Layer](), labels = [Label]()
            var i = 0
            func short() -> Int {
                defer { i += 2 }
                return Int(raw.loadUnaligned(fromByteOffset: i, as: UInt16.self).littleEndian)
            }
            func point() -> CGPoint {
                let x = Int16(truncatingIfNeeded: short()), y = Int16(truncatingIfNeeded: short())
                return CGPoint(x: CGFloat(x)/64, y: CGFloat(y)/64)
            }
            func color() -> UIColor {
                defer { i += 3 }
                return VectorMap.color(raw, i)
            }
            while i < raw.count, raw[i] != 255 {
                guard i + 14 <= raw.count else { return nil }
                let width = CGFloat(raw[i])/2, flags = raw[i+1]
                i += 2
                let colors = [color(), color(), color(), color()]
                var paths = [CGPath]()
                while true {
                    guard i + 4 <= raw.count else { return nil }
                    let bytes = Int(raw.loadUnaligned(fromByteOffset: i, as: UInt32.self).littleEndian)
                    i += 4
                    if bytes == 0 { break }
                    let end = i + 2 + bytes
                    guard end <= raw.count else { return nil }
                    let path = CGMutablePath()
                    for _ in 0..<short() {
                        guard i + 2 <= end else { return nil }
                        let count = short()
                        guard count > 0, i + 4 * count <= end else { return nil }
                        path.move(to: point())
                        for _ in 1..<count { path.addLine(to: point()) }
                        if width == 0 { path.closeSubpath() }
                    }
                    guard i == end else { return nil }
                    paths.append(path)
                }
                layers.append(Layer(width: width, casing: flags & 1 != 0, covered: flags & 2 != 0,
                                    colors: colors, paths: paths))
            }
            guard i < raw.count else { return nil }
            i += 1
            while i < raw.count {
                guard i + 13 <= raw.count else { return nil }
                let zoom = Int(raw[i]), angle = CGFloat(Int8(bitPattern: raw[i+1])) * .pi / 180
                i += 2
                let anchor = point(), size = Int(raw[i])
                i += 1
                let colors = [color(), color()]
                guard i + size <= raw.count else { return nil }
                let text = String(decoding: raw[i..<i+size], as: UTF8.self)
                labels.append(Label(zoom: zoom, angle: angle, point: anchor, colors: colors, text: text))
                i += size
            }
            self.layers = layers
            self.labels = labels
        }
    }

    private static func color(_ raw: UnsafeRawBufferPointer, _ i: Int) -> UIColor {
        UIColor(red: CGFloat(raw[i])/255, green: CGFloat(raw[i+1])/255, blue: CGFloat(raw[i+2])/255, alpha: 1)
    }

    func tile(z: Int, x: Int, y: Int, dark: Bool) -> Data? {
        guard (16...20).contains(z), x >= 0, y >= 0, x < 1 << z, y < 1 << z else { return nil }
        let key = NSNumber(value: (dark ? 1 << 52 : 0) | z << 44 | x << 22 | y)
        if let image = images.object(forKey: key) { return image as Data }
        let shift = z - 16, n = 1 << shift
        let cellKey = (x >> shift) << 16 | (y >> shift)
        guard let range = index[cellKey] else { return nil }
        let cell: Cell
        if let cached = cells.object(forKey: NSNumber(value: cellKey)) {
            cell = cached
        } else {
            guard let decoded = data.withUnsafeBytes({ Cell(UnsafeRawBufferPointer(rebasing: $0[range])) }) else { return nil }
            cell = decoded
            cells.setObject(cell, forKey: NSNumber(value: cellKey), cost: range.count * 8)
        }
        let theme = dark ? 1 : 0
        let sea = data.withUnsafeBytes { Self.color($0, 8 + 3 * theme) }
        let halo = data.withUnsafeBytes { Self.color($0, 14 + 3 * theme) }
        let scale = CGFloat(n)
        let viewport = CGRect(x: CGFloat(x % n) * 256 / scale, y: CGFloat(y % n) * 256 / scale,
                              width: 256 / scale, height: 256 / scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        format.preferredRange = .standard
        let result = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format).pngData { context in
            let g = context.cgContext
            g.setFillColor(sea.cgColor)
            g.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            g.scaleBy(x: scale, y: scale)
            g.translateBy(x: -viewport.minX, y: -viewport.minY)
            g.setLineCap(.round)
            g.setLineJoin(.round)
            let clip = viewport.insetBy(dx: -8, dy: -8)
            for layer in cell.layers {
                let fill = layer.colors[theme*2].cgColor, edge = layer.colors[theme*2+1].cgColor
                if layer.width > 0 {
                    let width = layer.width / sqrt(scale)
                    let stroke = CGMutablePath()
                    for path in layer.paths where clip.intersects(path.boundingBoxOfPath) { stroke.addPath(path) }
                    if layer.casing {
                        g.setStrokeColor(edge)
                        g.setLineWidth(width + 1.5 / scale)
                        g.addPath(stroke)
                        g.strokePath()
                    }
                    g.setStrokeColor(fill)
                    g.setLineWidth(width)
                    g.addPath(stroke)
                    g.strokePath()
                } else {
                    g.setFillColor(fill)
                    g.setStrokeColor(edge)
                    g.setLineWidth(0.75 / scale)
                    for path in layer.paths where clip.intersects(path.boundingBoxOfPath) {
                        g.addPath(path)
                        g.drawPath(using: layer.casing ? .eoFillStroke : .eoFill)
                        if layer.covered {
                            g.saveGState()
                            g.addPath(path)
                            g.clip(using: .evenOdd)
                            g.setStrokeColor(halo.withAlphaComponent(0.7).cgColor)
                            for offset in stride(from: -256, through: 256, by: 4) {
                                let x = viewport.minX + CGFloat(offset) / scale
                                g.move(to: CGPoint(x: x, y: viewport.minY))
                                g.addLine(to: CGPoint(x: x + viewport.width, y: viewport.maxY))
                            }
                            g.strokePath()
                            g.restoreGState()
                        }
                    }
                }
            }
            for label in cell.labels where label.zoom <= z {
                guard viewport.insetBy(dx: -160/scale, dy: -160/scale).contains(label.point) else { continue }
                let font = UIFont.systemFont(ofSize: label.zoom == 16 ? 15 : 13, weight: .medium)
                let text = label.text as NSString
                let size = text.size(withAttributes: [.font: font])
                g.saveGState()
                g.translateBy(x: label.point.x, y: label.point.y)
                g.rotate(by: label.angle)
                g.scaleBy(x: 1/scale, y: 1/scale)
                text.draw(at: CGPoint(x: -size.width/2, y: -size.height/2),
                          withAttributes: [.font: font, .foregroundColor: label.colors[theme],
                                           .strokeColor: halo, .strokeWidth: -2])
                g.restoreGState()
            }
        }
        images.setObject(result as NSData, forKey: key, cost: result.count)
        return result
    }
}
