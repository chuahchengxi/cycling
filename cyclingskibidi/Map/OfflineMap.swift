//
//  OfflineMap.swift
//  cyclingskibidi
//
//  The app's one map: an MKMapView whose whole base map is our bundled tile
//  pack (scripts/map/tiles.py), so it draws with no connection. SwiftUI's Map
//  can't host a tile overlay, hence the UIKit wrapper. Content is declarative:
//  lines, discs and pins, diffed on update so a ride's per-fix redraw is cheap.
//

import SwiftUI
import MapKit

struct MapLine {
    var coords: [CLLocationCoordinate2D]
    var color: UIColor = .systemBlue
    var width: CGFloat = 6
    var dashed = false
}

struct MapDisc {
    var center: CLLocationCoordinate2D
    var radius: Double
    var color: UIColor
}

struct MapPin: Identifiable {
    enum Look { case marker(symbol: String, tint: UIColor), view(AnyView) }
    let id: String
    var coordinate: CLLocationCoordinate2D
    var title = ""
    var look: Look
    var onTap: (() -> Void)?
    /// Drawn above its coordinate (bottom edge on it) and over every other pin: Kit's card for a tapped place.
    var callout = false
    /// Drawn above a callout too (route pins: start, finish, numbered stops).
    var onTop = false

    /// Kit's card for a place, pointing down at it, moving with the map.
    static func callout(for s: Sight, onClose: @escaping () -> Void, onMore: @escaping () -> Void) -> MapPin {
        MapPin(id: "callout-\(s.id.uuidString)", coordinate: s.coordinate, title: s.name,
               look: .view(AnyView(VStack(spacing: -2) {
                   PassBySightCard(sight: s, onClose: onClose, onMore: onMore)
                   CalloutTail().fill(KitColor.ink).frame(width: 20, height: 11)
               }.frame(width: 300))),
               callout: true)
    }
}

/// The little triangle under a callout, pointing at its place.
struct CalloutTail: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in p.move(to: .init(x: r.minX, y: r.minY)); p.addLine(to: .init(x: r.maxX, y: r.minY)); p.addLine(to: .init(x: r.midX, y: r.maxY)); p.closeSubpath() }
    }
}

/// Where the camera should go. A new value (new `token`) is applied once; the
/// rider is free to pan afterwards.
struct MapFocus: Equatable {
    enum Kind { case user(heading: Bool), region(MKCoordinateRegion), camera(MKMapCamera) }
    var kind: Kind
    var token = UUID()
    static func == (a: MapFocus, b: MapFocus) -> Bool { a.token == b.token }

    static func user(heading: Bool = false) -> MapFocus { MapFocus(kind: .user(heading: heading)) }
    static func region(_ r: MKCoordinateRegion) -> MapFocus { MapFocus(kind: .region(r)) }
    /// A tilted camera looking along `heading` (the ride view).
    static func camera(center: CLLocationCoordinate2D, heading: Double, distance: Double, pitch: Double) -> MapFocus {
        MapFocus(kind: .camera(MKMapCamera(lookingAtCenter: center, fromDistance: distance, pitch: pitch, heading: heading)))
    }
    /// Frame a line with a little air round it.
    static func fit(_ coords: [CLLocationCoordinate2D], pad: Double = 1.4, minSpan: Double = 0.005) -> MapFocus? {
        guard let la0 = coords.map(\.latitude).min(), let la1 = coords.map(\.latitude).max(),
              let lo0 = coords.map(\.longitude).min(), let lo1 = coords.map(\.longitude).max() else { return nil }
        return .region(MKCoordinateRegion(
            center: .init(latitude: (la0 + la1) / 2, longitude: (lo0 + lo1) / 2),
            span: .init(latitudeDelta: max((la1 - la0) * pad, minSpan), longitudeDelta: max((lo1 - lo0) * pad, minSpan))))
    }
}

/// Start and end flags for a recorded track.
func endPins(_ coords: [CLLocationCoordinate2D]) -> [MapPin] {
    guard let a = coords.first, let b = coords.last else { return [] }
    return [MapPin(id: "start", coordinate: a, title: "Start", look: .marker(symbol: "flag.fill", tint: .systemGreen)),
            MapPin(id: "end", coordinate: b, title: "End", look: .marker(symbol: "flag.checkered", tint: .systemRed))]
}

struct OfflineMap: UIViewRepresentable {
    var lines: [MapLine] = []
    var discs: [MapDisc] = []
    var pins: [MapPin] = []
    var focus: MapFocus?
    /// Where the map opens, for maps that don't move the camera afterwards.
    var initialRegion: MKCoordinateRegion?
    var showsUser = false
    var showsUserButton = false
    var interactive = true
    var onTap: ((CLLocationCoordinate2D) -> Void)?
    var onRegionChange: ((MKCoordinateRegion) -> Void)?
    /// The rider panned, zoomed or rotated the map by hand.
    var onUserMove: (() -> Void)?
    /// After sunset on a ride: dim the tiles as dark mode does.
    var night = false

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        // The whole base map is the bundled tile pack: nothing is fetched, so it draws with no signal.
        map.addOverlay(OfflineTileOverlay.shared, level: .aboveLabels)
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = false   // our own compass, placed under the locate button so they never overlap
        map.isRotateEnabled = true
        map.cameraBoundary = MKMapView.CameraBoundary(coordinateRegion: TilePack.coverage)
        map.cameraZoomRange = MKMapView.CameraZoomRange(minCenterCoordinateDistance: 150, maxCenterCoordinateDistance: 90_000)
        map.setRegion(initialRegion ?? TilePack.coverage, animated: false)
        map.isUserInteractionEnabled = interactive
        map.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:))))
        let coordinator = context.coordinator
        map.registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (map: MKMapView, _) in
            coordinator.applyDim(map)
        }

        // Native controls, left as iOS draws them (restyling the tracking button made it
        // flip between pill and square). The compass sits under the locate button.
        let compass = MKCompassButton(mapView: map)
        compass.compassVisibility = .adaptive
        compass.translatesAutoresizingMaskIntoConstraints = false
        map.addSubview(compass)
        var compassTop = compass.topAnchor.constraint(equalTo: map.safeAreaLayoutGuide.topAnchor, constant: 10)
        if showsUserButton {
            // On a Liquid Glass disc, so it reads as a button rather than a stray arrow.
            let glass = UIVisualEffectView()
            if #available(iOS 26, *) {
                let effect = UIGlassEffect()
                effect.isInteractive = true
                glass.effect = effect
                glass.cornerConfiguration = .capsule()
            } else {
                glass.effect = UIBlurEffect(style: .systemThinMaterial)
                glass.layer.cornerRadius = 24
                glass.clipsToBounds = true
            }
            glass.translatesAutoresizingMaskIntoConstraints = false
            let button = MKUserTrackingButton(mapView: map)
            button.translatesAutoresizingMaskIntoConstraints = false
            glass.contentView.addSubview(button)
            map.addSubview(glass)
            NSLayoutConstraint.activate([
                glass.widthAnchor.constraint(equalToConstant: 48), glass.heightAnchor.constraint(equalToConstant: 48),
                button.centerXAnchor.constraint(equalTo: glass.centerXAnchor), button.centerYAnchor.constraint(equalTo: glass.centerYAnchor),
                glass.trailingAnchor.constraint(equalTo: map.safeAreaLayoutGuide.trailingAnchor, constant: -12),
                glass.topAnchor.constraint(equalTo: map.safeAreaLayoutGuide.topAnchor, constant: 12),
            ])
            compassTop = compass.topAnchor.constraint(equalTo: glass.bottomAnchor, constant: 10)
            NSLayoutConstraint.activate([compass.centerXAnchor.constraint(equalTo: glass.centerXAnchor)])
        } else {
            NSLayoutConstraint.activate([compass.trailingAnchor.constraint(equalTo: map.safeAreaLayoutGuide.trailingAnchor, constant: -10)])
        }
        compassTop.isActive = true
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.parent = self
        map.isUserInteractionEnabled = interactive
        if showsUser != map.showsUserLocation {
            if showsUser { c.location.requestWhenInUseAuthorization() }
            map.showsUserLocation = showsUser
        }
        c.applyDim(map)
        c.sync(lines: lines, discs: discs, on: map)
        c.sync(pins: pins, on: map)
        if let focus, focus != c.applied {
            c.applied = focus
            switch focus.kind {
            case .user(let heading): map.setUserTrackingMode(heading ? .followWithHeading : .follow, animated: true)
            case .camera(let cam):
                map.setCamera(cam, animated: c.hasAppeared)
            case .region(let r):
                // Before the first layout the map has no size and would fit the region to nothing.
                if map.bounds.isEmpty {
                    DispatchQueue.main.async { map.setRegion(map.regionThatFits(r), animated: false) }
                } else {
                    map.setRegion(map.regionThatFits(r), animated: c.hasAppeared)
                }
            }
        }
        c.hasAppeared = true
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: OfflineMap?
        var applied: MapFocus?
        var hasAppeared = false
        let location = CLLocationManager()
        private var overlaySignature = ""
        private var annotations: [String: PinAnnotation] = [:]

        func sync(lines: [MapLine], discs: [MapDisc], on map: MKMapView) {
            // Re-add overlays only when they really changed: a ride redraws on every fix.
            func key(_ c: CLLocationCoordinate2D?) -> String { c.map { "\($0.latitude),\($0.longitude)" } ?? "-" }
            let sig = lines.map { "\($0.coords.count)|\(key($0.coords.first))|\(key($0.coords.last))|\($0.color)|\($0.width)|\($0.dashed)" }.joined(separator: ";")
                + "#" + discs.map { "\(key($0.center))|\($0.radius)|\($0.color)" }.joined(separator: ";")
            guard sig != overlaySignature else { return }
            overlaySignature = sig
            map.removeOverlays(map.overlays.filter { !($0 is MKTileOverlay) })
            for l in lines where l.coords.count > 1 {
                let p = StyledLine(coordinates: l.coords, count: l.coords.count)
                p.style = l
                map.addOverlay(p, level: .aboveLabels)
            }
            for d in discs {
                let c = StyledDisc(center: d.center, radius: d.radius)
                c.color = d.color
                map.addOverlay(c, level: .aboveLabels)
            }
        }

        func sync(pins: [MapPin], on map: MKMapView) {
            let wanted = Dictionary(pins.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for (id, a) in annotations where wanted[id] == nil {
                map.removeAnnotation(a); annotations[id] = nil
            }
            for pin in pins {
                if let a = annotations[pin.id] {
                    a.pin = pin
                    if a.coordinate.latitude != pin.coordinate.latitude || a.coordinate.longitude != pin.coordinate.longitude {
                        a.coordinate = pin.coordinate
                    }
                    if case .view(let v) = pin.look, let host = map.view(for: a)?.subviews.first?.next as? UIHostingController<AnyView> {
                        host.rootView = v
                    }
                } else {
                    let a = PinAnnotation(pin)
                    annotations[pin.id] = a
                    map.addAnnotation(a)
                }
            }
        }

        func dim(_ map: MKMapView) -> CGFloat {
            NightTileRenderer.dim(dark: map.traitCollection.userInterfaceStyle == .dark || parent?.night == true,
                                  increaseContrast: map.traitCollection.accessibilityContrast == .high)
        }

        func applyDim(_ map: MKMapView) {
            (map.renderer(for: OfflineTileOverlay.shared) as? NightTileRenderer)?.dim = dim(map)
        }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let map = g.view as? MKMapView, let onTap = parent?.onTap else { return }
            let pt = g.location(in: map)
            // A tap on a pin is the pin's, not the map's.
            if sequence(first: map.hitTest(pt, with: nil), next: { $0?.superview }).contains(where: { $0 is MKAnnotationView }) { return }
            let coord = map.convert(pt, toCoordinateFrom: map)
            onTap(coord)
        }

        func mapView(_ map: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let t = overlay as? MKTileOverlay { let r = NightTileRenderer(tileOverlay: t); r.dim = dim(map); return r }
            if let l = overlay as? StyledLine {
                let r = MKPolylineRenderer(polyline: l)
                r.strokeColor = l.style.color
                r.lineWidth = l.style.width
                r.lineCap = .round; r.lineJoin = .round
                // Square dashes, 10 on / 7 off at 6 pt (Figma's 9.8 / 7 at 7 pt): round caps made blobs.
                if l.style.dashed {
                    r.lineCap = .butt
                    r.lineDashPattern = [10, 7].map { NSNumber(value: $0 * Double(l.style.width) / 6) }
                }
                return r
            }
            if let c = overlay as? StyledDisc {
                let r = MKCircleRenderer(circle: c)
                r.fillColor = c.color
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ map: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let a = annotation as? PinAnnotation else { return nil }   // the user dot stays MapKit's
            switch a.pin.look {
            case .marker(let symbol, let tint):
                let v = MKMarkerAnnotationView(annotation: a, reuseIdentifier: nil)
                v.glyphImage = UIImage(systemName: symbol)
                v.markerTintColor = tint
                v.titleVisibility = .hidden
                v.displayPriority = .required
                v.zPriority = .max   // start / finish flags stay above a place's card pointing nearby
                return v
            case .view(let content):
                let v = MKAnnotationView(annotation: a, reuseIdentifier: nil)
                let host = UIHostingController(rootView: content)
                host.view.backgroundColor = .clear
                let size = host.sizeThatFits(in: CGSize(width: 340, height: 800))
                host.view.frame = CGRect(origin: .zero, size: size)
                v.frame = host.view.frame
                v.addSubview(host.view)
                v.displayPriority = .required
                if a.pin.onTop { v.zPriority = .max }
                if a.pin.callout {
                    v.centerOffset = CGPoint(x: 0, y: -size.height / 2 - 18)   // tail tip just above the place's badge
                    v.zPriority = MKAnnotationViewZPriority(rawValue: MKAnnotationViewZPriority.max.rawValue - 1)   // under the flags only
                }
                v.accessibilityLabel = a.pin.title
                objc_setAssociatedObject(v, &hostKey, host, .OBJC_ASSOCIATION_RETAIN)
                return v
            }
        }

        func mapView(_ map: MKMapView, didSelect annotation: MKAnnotation) {
            guard let a = annotation as? PinAnnotation else { return }
            map.deselectAnnotation(a, animated: false)
            a.pin.onTap?()
        }

        /// A callout near the edge pans the map just enough to show all of it.
        func mapView(_ map: MKMapView, didAdd views: [MKAnnotationView]) {
            guard let v = views.first(where: { ($0.annotation as? PinAnnotation)?.pin.callout == true }) else { return }
            let safe = map.bounds.inset(by: map.safeAreaInsets).insetBy(dx: 8, dy: 8)
            let f = v.frame
            let dx = f.minX < safe.minX ? f.minX - safe.minX : f.maxX > safe.maxX ? f.maxX - safe.maxX : 0
            let dy = f.minY < safe.minY ? f.minY - safe.minY : 0
            guard dx != 0 || dy != 0 else { return }
            let mid = CGPoint(x: map.bounds.midX + dx, y: map.bounds.midY + dy)
            map.setCenter(map.convert(mid, toCoordinateFrom: map), animated: true)
        }

        func mapView(_ map: MKMapView, regionWillChangeAnimated animated: Bool) {
            // A gesture, not our own camera moves: the map's own recognizers are mid-touch.
            let byHand = map.subviews.first?.gestureRecognizers?.contains { $0.state == .began || $0.state == .changed } ?? false
            if byHand { parent?.onUserMove?() }
        }

        func mapView(_ map: MKMapView, regionDidChangeAnimated animated: Bool) {
            parent?.onRegionChange?(map.region)
        }
    }
}

nonisolated(unsafe) private var hostKey: UInt8 = 0

private final class PinAnnotation: NSObject, MKAnnotation {
    var pin: MapPin
    @objc dynamic var coordinate: CLLocationCoordinate2D
    var title: String? { pin.title }
    init(_ pin: MapPin) { self.pin = pin; coordinate = pin.coordinate }
}

private final class StyledLine: MKPolyline { var style = MapLine(coords: []) }
private final class StyledDisc: MKCircle { var color: UIColor = .systemRed }

// MARK: - Bundled tiles

/// The bundled raster tiles: `tiles.pack` is a small index plus the PNGs back
/// to back (format in scripts/map/tiles.py). Deeper zooms crop and scale the
/// deepest bundled tile, so the map never runs out of detail-less blanks.
nonisolated final class TilePack: @unchecked Sendable {
    static let shared = TilePack()
    /// Must match scripts/map/tiles.py.
    static let minZ = 11, maxZ = 16
    static let coverage = MKCoordinateRegion(center: .init(latitude: 1.34, longitude: 103.85),
                                             span: .init(latitudeDelta: 0.28, longitudeDelta: 0.50))

    private let data: Data
    private var index: [UInt64: (offset: Int, length: Int)] = [:]
    private let scaled = NSCache<NSNumber, NSData>()

    init(url: URL? = Bundle.main.url(forResource: "tiles", withExtension: "pack")) {
        data = url.flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) } ?? Data()
        guard data.count >= 8, data.prefix(4) == Data("TPK1".utf8) else { return }
        data.withUnsafeBytes { raw in
            let count = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian)
            for i in 0..<count {
                let o = 8 + i * 20
                func u32(_ at: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o + at, as: UInt32.self).littleEndian) }
                index[Self.key(Int(raw[o]), u32(4), u32(8))] = (u32(12), u32(16))
            }
        }
    }

    var isEmpty: Bool { index.isEmpty }
    var count: Int { index.count }

    private static func key(_ z: Int, _ x: Int, _ y: Int) -> UInt64 { UInt64(z) << 56 | UInt64(x) << 28 | UInt64(y) }

    /// PNG bytes for a tile; the sea tile outside coverage; nil above the shallowest zoom.
    func tile(z: Int, x: Int, y: Int) -> Data? {
        if z > Self.maxZ { return deeper(z: z, x: x, y: y) }
        if let e = index[Self.key(z, x, y)] { return data.subdata(in: e.offset..<e.offset + e.length) }
        return index[Self.key(0, 0, 0)].map { data.subdata(in: $0.offset..<$0.offset + $0.length) }   // sea
    }

    private func deeper(z: Int, x: Int, y: Int) -> Data? {
        let k = NSNumber(value: Self.key(z, x, y))
        if let hit = scaled.object(forKey: k) { return hit as Data }
        let d = z - Self.maxZ, n = 1 << d
        guard let parent = tile(z: Self.maxZ, x: x >> d, y: y >> d), let img = UIImage(data: parent) else { return nil }
        let side = img.size.width / CGFloat(n)
        let crop = CGRect(x: CGFloat(x & (n - 1)) * side, y: CGFloat(y & (n - 1)) * side, width: side, height: side)
        let out = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).pngData { ctx in
            ctx.cgContext.interpolationQuality = .medium
            img.draw(in: CGRect(x: -crop.minX * CGFloat(n), y: -crop.minY * CGFloat(n),
                                width: img.size.width * CGFloat(n), height: img.size.height * CGFloat(n)))
        }
        scaled.setObject(out as NSData, forKey: k)
        return out
    }

    /// A picture of `region` stitched from the bundled tiles, and where a coordinate lands
    /// on it. For still maps (route cards): MKMapSnapshotter would fetch Apple's map.
    func picture(of region: MKCoordinateRegion, size: CGSize) -> (image: UIImage, point: (CLLocationCoordinate2D) -> CGPoint)? {
        guard !isEmpty, size.width > 0, size.height > 0 else { return nil }
        func world(_ lat: Double, _ lon: Double) -> CGPoint {   // web-mercator pixels at zoom 0
            CGPoint(x: (lon + 180) / 360 * 256, y: (1 - asinh(tan(lat * .pi / 180)) / .pi) / 2 * 256)
        }
        let c = region.center, h = region.span.latitudeDelta / 2, w = region.span.longitudeDelta / 2
        let a = world(c.latitude + h, c.longitude - w), b = world(c.latitude - h, c.longitude + w)
        // Fit both sides; the zoom's fractional part scales the tiles up a little.
        let fit = log2(min(size.width / (b.x - a.x), size.height / (b.y - a.y)))
        let zoom = min(max(fit, Double(Self.minZ)), 18)
        let z = Int(zoom.rounded(.down)), k = pow(2, zoom)
        let centre = world(c.latitude, c.longitude)
        let origin = CGPoint(x: centre.x * k - size.width / 2, y: centre.y * k - size.height / 2)
        let side = 256 * pow(2, zoom - Double(z))
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            for ty in Int(origin.y / side)...Int((origin.y + size.height) / side) {
                for tx in Int(origin.x / side)...Int((origin.x + size.width) / side) {
                    guard let png = tile(z: z, x: tx, y: ty), let t = UIImage(data: png) else { continue }
                    t.draw(in: CGRect(x: CGFloat(tx) * side - origin.x, y: CGFloat(ty) * side - origin.y, width: side, height: side))
                }
            }
        }
        return (image, { p in let q = world(p.latitude, p.longitude); return CGPoint(x: q.x * k - origin.x, y: q.y * k - origin.y) })
    }

    static func selfCheck() {
        let p = TilePack.shared
        let shot = p.picture(of: MKCoordinateRegion(center: .init(latitude: 1.29, longitude: 103.85), latitudinalMeters: 2000, longitudinalMeters: 2000),
                             size: CGSize(width: 300, height: 150))
        assert(shot?.image.size == CGSize(width: 300, height: 150), "route card picture")
        let mid = shot?.point(.init(latitude: 1.29, longitude: 103.85))
        assert(mid.map { abs($0.x - 150) < 1 && abs($0.y - 75) < 1 } ?? false, "the centre lands mid-picture")
        assert(!p.isEmpty, "tiles.pack missing from the bundle")
        // Central Singapore at z14 is bundled; a deeper zoom is scaled from z16; far away is sea.
        let n = 1 << 14
        let x = Int((103.85 + 180) / 360 * Double(n))
        let y = Int((1 - asinh(tan(1.29 * .pi / 180)) / .pi) / 2 * Double(n))
        assert(p.index[key(14, x, y)] != nil, "central Singapore tile missing at z14")
        assert(p.tile(z: 14, x: x, y: y).flatMap(UIImage.init(data:)) != nil, "tile bytes aren't a PNG")
        assert(p.tile(z: 18, x: x << 4, y: y << 4).flatMap(UIImage.init(data:))?.size.width == 256, "overzoom tile wrong")
        assert(p.tile(z: 14, x: 0, y: 0) != nil, "outside coverage must fall back to the sea tile")
    }
}

nonisolated final class OfflineTileOverlay: MKTileOverlay, @unchecked Sendable {
    static let shared = OfflineTileOverlay()
    private init() {
        super.init(urlTemplate: nil)
        canReplaceMapContent = true
        minimumZ = TilePack.minZ
        maximumZ = 20
    }
    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        result(TilePack.shared.tile(z: path.z, x: path.x, y: path.y), nil)
    }
}

/// The light tiles with a translucent ink layer on top, for dark mode and riding after sunset:
/// cheaper than a second 45 MB dark pack. Only the tiles dim; route lines and pins draw above.
/// ponytail: a real night palette (tiles.py) would look better; ship it if riders ask.
final class NightTileRenderer: MKTileOverlayRenderer {
    /// Read on MapKit's drawing threads; set on main, a stale frame at worst.
    nonisolated(unsafe) var dim: CGFloat = 0 { didSet { if dim != oldValue { setNeedsDisplay() } } }
    static let ink: UInt32 = 0x2B2A27

    nonisolated override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        super.draw(mapRect, zoomScale: zoomScale, in: context)
        guard dim > 0 else { return }
        context.setFillColor(red: 0x2B / 255, green: 0x2A / 255, blue: 0x27 / 255, alpha: dim)
        context.fill(rect(for: mapRect))
    }

    /// Increase Contrast dims less so tile labels keep 4.5:1 against their halo.
    nonisolated static func dim(dark: Bool, increaseContrast: Bool) -> CGFloat { dark ? (increaseContrast ? 0.3 : 0.45) : 0 }

    static func selfCheck() {
        func blend(_ c: UInt32, _ a: Double) -> UInt32 {
            [16, 8, 0].reduce(0) { acc, sh in
                let v = Double((c >> UInt32(sh)) & 0xFF) * (1 - a) + Double((ink >> UInt32(sh)) & 0xFF) * a
                return acc | UInt32(v.rounded()) << UInt32(sh)
            }
        }
        // tiles.py: labels are at most #505050 (stations) on a white halo.
        let label: UInt32 = 0x505050, halo: UInt32 = 0xFFFFFF
        let high = KitColor.contrast(blend(label, Double(dim(dark: true, increaseContrast: true))), blend(halo, Double(dim(dark: true, increaseContrast: true))))
        let normal = KitColor.contrast(blend(label, Double(dim(dark: true, increaseContrast: false))), blend(halo, Double(dim(dark: true, increaseContrast: false))))
        assert(high >= 4.5, "Increase Contrast night labels must keep 4.5:1: \(high)")
        assert(normal >= 3, "night labels must keep 3:1 (bold 12 pt+): \(normal)")
        assert(dim(dark: false, increaseContrast: true) == 0, "no dimming by day")
    }
}
