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
    /// A callout's close: a tap on the bare map closes it and does nothing else.
    var onDismiss: (() -> Void)?
    /// Drawn above its coordinate (bottom edge on it) and over every other pin: Kit's card for a tapped place.
    var callout = false
    /// Drawn above the other pins, under an open card (numbered stops).
    var onTop = false

    /// Kit's card for a place, pointing down at it, moving with the map.
    static func callout(for s: Sight, onClose: @escaping () -> Void, onMore: @escaping () -> Void) -> MapPin {
        MapPin(id: "callout-\(s.id.uuidString)", coordinate: s.coordinate, title: s.name,
               look: .view(AnyView(VStack(spacing: -2) {
                   PassBySightCard(sight: s, onClose: onClose, onMore: onMore)
                   CalloutTail().fill(KitColor.ink).frame(width: 20, height: 11)
               }.frame(width: 300))),
               onDismiss: onClose, callout: true)
    }

    /// Fingers are wide: a tap this close to a pin's centre was meant for the pin.
    static let reach: CGFloat = 34
    /// The pin a tap was meant for: the nearest one within reach.
    static func hit(_ tap: CGPoint, _ pins: [(pin: MapPin, at: CGPoint)]) -> MapPin? {
        pins.map { ($0.pin, hypot($0.at.x - tap.x, $0.at.y - tap.y)) }.filter { $0.1 <= reach }.min { $0.1 < $1.1 }?.0
    }

    #if DEBUG
    static func selfCheckTaps() {
        func pin(_ id: String) -> MapPin { MapPin(id: id, coordinate: .init(), look: .view(AnyView(EmptyView()))) }
        let pins = [(pin: pin("a"), at: CGPoint(x: 100, y: 100)), (pin: pin("b"), at: CGPoint(x: 150, y: 100))]
        assert(hit(CGPoint(x: 100, y: 130), pins)?.id == "a", "a near miss is still the pin's")
        assert(hit(CGPoint(x: 128, y: 100), pins)?.id == "b", "the nearer of two")
        assert(hit(CGPoint(x: 100, y: 140), pins) == nil, "a clear tap on the map is the map's")
    }
    #endif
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
    enum Kind { case region(MKCoordinateRegion), camera(MKMapCamera), bounds(MKMapRect, CGFloat) }
    var kind: Kind
    var token = UUID()
    static func == (a: MapFocus, b: MapFocus) -> Bool { a.token == b.token }

    static func nearby(_ center: CLLocationCoordinate2D) -> MKCoordinateRegion {
        MKCoordinateRegion(center: center, latitudinalMeters: 1200, longitudinalMeters: 1200)
    }

    static func region(_ r: MKCoordinateRegion) -> MapFocus { MapFocus(kind: .region(r)) }
    /// A tilted camera looking along `heading` (the ride view).
    static func camera(center: CLLocationCoordinate2D, heading: Double, distance: Double, pitch: Double) -> MapFocus {
        MapFocus(kind: .camera(MKMapCamera(lookingAtCenter: center, fromDistance: distance, pitch: pitch, heading: heading)))
    }
    /// Fit the route in the space above the collapsed sheet, including short trips.
    static func fit(_ coords: [CLLocationCoordinate2D], sheetHeight: CGFloat) -> MapFocus? {
        guard let first = coords.first else { return nil }
        let point = MKMapPoint(first)
        let radius = 125 * MKMapPointsPerMeterAtLatitude(first.latitude)
        var rect = MKMapRect(x: point.x, y: point.y, width: 1, height: 1)
        for coord in coords.dropFirst() {
            rect = rect.union(MKMapRect(origin: MKMapPoint(coord), size: .init(width: 1, height: 1)))
        }
        rect = rect.insetBy(dx: min(0, rect.width / 2 - radius), dy: min(0, rect.height / 2 - radius))
        return MapFocus(kind: .bounds(rect, sheetHeight))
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
    var onMoveFinished: (() -> Void)?
    /// Turns with a twist of two fingers. Off except on a ride: names are part of the map picture, so they'd turn too.
    var rotates = false
    /// After sunset on a ride: the dark tiles, as in dark mode.
    var night = false
    /// What floats over the map inside its safe area (title bar, bottom sheet): a place's card opens clear of it.
    var covered = UIEdgeInsets.zero

    /// How far to pan so `card` sits inside `clear`; a card too tall for it keeps its top (the close button) in view.
    nonisolated static func pan(_ card: CGRect, into clear: CGRect) -> CGPoint {
        func shift(_ a: CGFloat, _ b: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { a < lo || b - a > hi - lo ? a - lo : max(0, b - hi) }
        return CGPoint(x: shift(card.minX, card.maxX, clear.minX, clear.maxX), y: shift(card.minY, card.maxY, clear.minY, clear.maxY))
    }

    #if DEBUG
    static func selfCheckPan() {
        let clear = CGRect(x: 0, y: 100, width: 400, height: 500)
        assert(pan(CGRect(x: 50, y: 150, width: 300, height: 300), into: clear) == .zero, "a card in the clear stays put")
        assert(pan(CGRect(x: 50, y: 60, width: 300, height: 300), into: clear) == CGPoint(x: 0, y: -40), "out from under the title bar")
        assert(pan(CGRect(x: 150, y: 400, width: 300, height: 300), into: clear) == CGPoint(x: 50, y: 100), "up from the sheet, in from the side")
        assert(pan(CGRect(x: 0, y: 200, width: 300, height: 600), into: clear).y == 100, "too tall: the close button stays in view")
    }
    #endif

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = TurningMapView()
        map.delegate = context.coordinator
        // The whole base map is the bundled tile pack: nothing is fetched, so it draws with no signal.
        context.coordinator.parent = self
        context.coordinator.applyTheme(map)
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = false   // planning maps stay north-up; on a ride it would poke out from behind the turn banner
        map.isRotateEnabled = rotates
        map.cameraBoundary = MKMapView.CameraBoundary(coordinateRegion: TilePack.coverage)
        map.cameraZoomRange = MKMapView.CameraZoomRange(minCenterCoordinateDistance: 150, maxCenterCoordinateDistance: 90_000)
        let fallback = MapFocus.nearby(.init(latitude: 1.293, longitude: 103.852))
        map.setRegion(initialRegion ?? fallback, animated: false)
        map.isUserInteractionEnabled = interactive
        context.coordinator.observeGestures(on: map)
        let coordinator = context.coordinator
        map.registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (map: MKMapView, _) in
            coordinator.applyTheme(map)
        }

        map.registerForTraitChanges([UITraitVerticalSizeClass.self]) { (map: MKMapView, _) in coordinator.turned(map) }
        // An iPad has the same size class both ways round, so its map says itself when it turned.
        if UIDevice.current.userInterfaceIdiom == .pad { map.onTurn = { [weak map] in if let map { coordinator.refit(map) } } }

        // The native control, left as iOS draws it (restyling the tracking button made it
        // flip between pill and square).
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
        }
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
        c.applyTheme(map)
        c.sync(lines: lines, discs: discs, on: map)
        c.sync(pins: pins, on: map)
        if let focus, focus != c.applied {
            c.applied = focus
            if map.bounds.isEmpty {
                DispatchQueue.main.async { [weak map, weak c] in
                    guard let map, let c, c.applied == focus else { return }
                    c.move(map, to: focus, animated: false)
                }
            } else {
                c.move(map, to: focus, animated: c.hasAppeared)
            }
        }
        c.hasAppeared = true
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var parent: OfflineMap?
        var applied: MapFocus?
        var hasAppeared = false
        private var movedByHand = false

        /// Fit the route to the map's new shape, unless the rider has moved it since.
        func refit(_ map: MKMapView) {
            if !movedByHand, let applied, case .bounds = applied.kind { move(map, to: applied, animated: false) }
            turned(map)
        }

        func move(_ map: MKMapView, to focus: MapFocus, animated: Bool) {
            let animate = animated && !UIAccessibility.isReduceMotionEnabled
            movedByHand = false
            if map.userTrackingMode != .none { map.setUserTrackingMode(.none, animated: false) }
            switch focus.kind {
            case .camera(let camera):
                map.setCamera(camera, animated: animate)
            case .region(let region):
                map.setRegion(region, animated: animate)
            case .bounds(let rect, let sheet):
                let height = map.bounds.height
                let top = min(map.safeAreaInsets.top + 100, height * 0.28)
                let bottom = min(sheet + map.safeAreaInsets.bottom + 36, height * 0.52)
                map.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: top, left: 38, bottom: bottom, right: 38), animated: animate)
            }
        }

        // Observe gestures alongside MapKit without depending on its private view hierarchy.
        func observeGestures(on map: MKMapView) {
            let doubleTap = UITapGestureRecognizer()
            doubleTap.numberOfTapsRequired = 2
            let zoomOut = UITapGestureRecognizer()
            zoomOut.numberOfTouchesRequired = 2
            for gesture in [UIPanGestureRecognizer(), UIPinchGestureRecognizer(), UIRotationGestureRecognizer(), doubleTap, zoomOut] as [UIGestureRecognizer] {
                gesture.cancelsTouchesInView = false
                gesture.delegate = self
                gesture.addTarget(self, action: #selector(moved(_:)))
                map.addGestureRecognizer(gesture)
            }
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.require(toFail: doubleTap)
            map.addGestureRecognizer(tap)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

        private var activeGestures = Set<ObjectIdentifier>()

        @objc private func moved(_ gesture: UIGestureRecognizer) {
            switch gesture.state {
            case .began:
                movedByHand = true
                activeGestures.insert(ObjectIdentifier(gesture))
                parent?.onUserMove?()
            case .ended, .cancelled:
                if gesture is UITapGestureRecognizer { movedByHand = true; parent?.onUserMove?() }
                activeGestures.remove(ObjectIdentifier(gesture))
                if activeGestures.isEmpty { parent?.onMoveFinished?() }
            default: break
            }
        }

        let location = CLLocationManager()
        private var overlaySignature = ""
        private var drawnLines: [MapLine] = []
        private var annotations: [String: PinAnnotation] = [:]

        func sync(lines: [MapLine], discs: [MapDisc], on map: MKMapView) {
            // Re-add overlays only when they really changed: a ride redraws on every fix.
            func key(_ c: CLLocationCoordinate2D?) -> String { c.map { "\($0.latitude),\($0.longitude)" } ?? "-" }
            let sig = lines.map { "\($0.coords.count)|\(key($0.coords.first))|\(key($0.coords.last))|\($0.color)|\($0.width)|\($0.dashed)" }.joined(separator: ";")
                + "#" + discs.map { "\(key($0.center))|\($0.radius)|\($0.color)" }.joined(separator: ";")
            // A reroute can replace interior vertices without changing the endpoints or count.
            if sig == overlaySignature && zip(lines, drawnLines).allSatisfy({ current, old in
                current.coords.elementsEqual(old.coords) { $0.latitude == $1.latitude && $0.longitude == $1.longitude }
            }) { return }
            drawnLines = lines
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
                    if case .marker(let symbol, let tint) = pin.look,
                       case .marker(let oldSymbol, let oldTint) = a.pin.look,
                       symbol != oldSymbol || tint != oldTint || pin.title != a.pin.title,
                       let marker = map.view(for: a) as? MKMarkerAnnotationView {
                        marker.glyphImage = UIImage(systemName: symbol)
                        marker.markerTintColor = tint
                        marker.accessibilityLabel = pin.title
                    }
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

        /// Light or dark tiles: dark mode, or a ride after sunset. Swapped under the lines and pins.
        func applyTheme(_ map: MKMapView) {
            let want = map.traitCollection.userInterfaceStyle == .dark || parent?.night == true ? OfflineTileOverlay.dark : OfflineTileOverlay.light
            let have = map.overlays.compactMap { $0 as? OfflineTileOverlay }
            guard have != [want] else { return }
            map.removeOverlays(have)
            map.insertOverlay(want, at: 0, level: .aboveLabels)
        }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let map = g.view as? MKMapView else { return }
            let pt = g.location(in: map)
            // A tap on a pin is the pin's, not the map's.
            if sequence(first: map.hitTest(pt, with: nil), next: { $0?.superview }).contains(where: { $0 is MKAnnotationView }) { return }
            // Nor is one that just missed it.
            let tappable = annotations.values.filter { $0.pin.onTap != nil }.map { (pin: $0.pin, at: map.convert($0.coordinate, toPointTo: map)) }
            if let pin = MapPin.hit(pt, tappable) { pin.onTap?(); return }
            if let open = annotations.values.first(where: { $0.pin.onDismiss != nil }) { open.pin.onDismiss?(); return }
            parent?.onTap?(map.convert(pt, toCoordinateFrom: map))
        }

        func mapView(_ map: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let t = overlay as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay: t) }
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
                // Route flags stand over other pins, but never over a place's card.
                v.zPriority = (a.pin.id == "start" || a.pin.id == "finish" || a.pin.onTop) ? MKAnnotationViewZPriority(rawValue: MKAnnotationViewZPriority.max.rawValue - 1) : .defaultUnselected
                return v
            case .view(let content):
                let v = MKAnnotationView(annotation: a, reuseIdentifier: nil)
                let host = UIHostingController(rootView: content)
                host.view.backgroundColor = .clear
                host.safeAreaRegions = []   // a pin near the screen's edge isn't a screen: it keeps all its room
                let size = host.sizeThatFits(in: CGSize(width: 340, height: 800))
                host.view.frame = CGRect(origin: .zero, size: size)
                v.frame = host.view.frame
                v.addSubview(host.view)
                v.displayPriority = .required
                if a.pin.onTop { v.zPriority = MKAnnotationViewZPriority(rawValue: MKAnnotationViewZPriority.max.rawValue - 2) }
                if a.pin.callout {
                    v.centerOffset = CGPoint(x: 0, y: -size.height / 2 - 18)   // tail tip just above the place's badge
                    v.zPriority = .max
                    v.isAccessibilityElement = false   // VoiceOver reaches the card's own text and buttons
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
            showCard(views.first { ($0.annotation as? PinAnnotation)?.pin.callout == true }, on: map)
        }

        private var turnedAt = Date.distantPast
        /// The phone turned: an open card goes back in the clear, now and after any reframing that follows.
        func turned(_ map: MKMapView) {
            turnedAt = .now
            Task { [weak self, weak map] in
                try? await Task.sleep(for: .milliseconds(700))
                if let self, let map { self.showOpenCard(on: map) }
            }
        }
        private func showOpenCard(on map: MKMapView) {
            let card = map.annotations.first { ($0 as? PinAnnotation)?.pin.callout == true }
            showCard(card.flatMap(map.view(for:)), on: map)
        }

        /// The map moves the card without SwiftUI noticing, so VoiceOver would look for its buttons where
        /// they used to be. A nudge there and back makes it report where they are now.
        private func reportCard(on map: MKMapView) {
            let card = map.annotations.first { ($0 as? PinAnnotation)?.pin.callout == true }
            guard let v = card.flatMap(map.view(for:)), let view = v.subviews.first else { return }
            for frame in [v.bounds.offsetBy(dx: 0, dy: 1), v.bounds] {
                view.frame = frame
                view.layoutIfNeeded()
            }
        }

        private func showCard(_ v: MKAnnotationView?, on map: MKMapView) {
            guard let v else { return }
            let clear = map.bounds.inset(by: map.safeAreaInsets).inset(by: parent?.covered ?? .zero).insetBy(dx: 8, dy: 8)
            // No taller than the space for it: the card scrolls its details instead (a phone on its side).
            if let host = objc_getAssociatedObject(v, &hostKey) as? UIHostingController<AnyView> {
                let size = host.sizeThatFits(in: CGSize(width: 340, height: max(160, clear.height)))
                if size != v.bounds.size {
                    v.bounds.size = size
                    host.view.frame = v.bounds
                    v.centerOffset = CGPoint(x: 0, y: -size.height / 2 - 18)
                }
            }
            let d = OfflineMap.pan(v.convert(v.bounds, to: map), into: clear)
            guard abs(d.x) >= 1 || abs(d.y) >= 1 else { return }
            let now = map.convert(map.centerCoordinate, toPointTo: map)
            let mid = CGPoint(x: now.x + d.x, y: now.y + d.y)
            map.setCenter(map.convert(mid, toCoordinateFrom: map), animated: true)
        }

        func mapView(_ map: MKMapView, regionDidChangeAnimated animated: Bool) {
            parent?.onRegionChange?(map.region)
            if Date.now.timeIntervalSince(turnedAt) < 2 { showOpenCard(on: map) }
            reportCard(on: map)
        }
    }
}

nonisolated(unsafe) private var hostKey: UInt8 = 0

/// Tells when it went from upright to sideways or back.
private final class TurningMapView: MKMapView {
    var onTurn: (() -> Void)?
    private var wide: Bool?
    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty else { return }
        let now = bounds.width > bounds.height
        defer { wide = now }
        if let wide, wide != now { DispatchQueue.main.async { [weak self] in self?.onTurn?() } }
    }
}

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
/// Tiles are palette PNGs in the light style; a dark tile is the same PNG with
/// each palette colour swapped for its pair from the pack's night table.
nonisolated final class TilePack: @unchecked Sendable {
    static let shared = TilePack()
    /// Must match scripts/map/tiles.py.
    static let minZ = 11, maxZ = 16
    static let coverage = MKCoordinateRegion(center: .init(latitude: 1.34, longitude: 103.85),
                                             span: .init(latitudeDelta: 0.28, longitudeDelta: 0.50))

    private let data: Data
    private var index: [UInt64: (offset: Int, length: Int)] = [:]
    /// Light RGB -> dark RGB, one pair per palette colour.
    private var night: [UInt32: UInt32] = [:]
    private let scaled = NSCache<NSNumber, NSData>()

    init(url: URL? = Bundle.main.url(forResource: "tiles", withExtension: "pack")) {
        data = url.flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) } ?? Data()
        guard data.count >= 12, data.prefix(4) == Data("TPK2".utf8) else { return }
        data.withUnsafeBytes { raw in
            let count = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian)
            let pairs = Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian)
            func rgb(_ at: Int) -> UInt32 { UInt32(raw[at]) << 16 | UInt32(raw[at + 1]) << 8 | UInt32(raw[at + 2]) }
            for i in 0..<pairs { night[rgb(12 + i * 6)] = rgb(12 + i * 6 + 3) }
            for i in 0..<count {
                let o = 12 + pairs * 6 + i * 20
                func u32(_ at: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o + at, as: UInt32.self).littleEndian) }
                index[Self.key(Int(raw[o]), u32(4), u32(8))] = (u32(12), u32(16))
            }
        }
    }

    var isEmpty: Bool { index.isEmpty }
    var count: Int { index.count }

    private static func key(_ z: Int, _ x: Int, _ y: Int) -> UInt64 { UInt64(z) << 56 | UInt64(x) << 28 | UInt64(y) }

    /// PNG bytes for a tile; the sea tile outside coverage; nil above the shallowest zoom.
    func tile(z: Int, x: Int, y: Int, dark: Bool = false) -> Data? {
        if z >= Self.maxZ, let png = VectorMap.shared.tile(z: z, x: x, y: y, dark: dark) { return png }
        if z > Self.maxZ { return deeper(z: z, x: x, y: y, dark: dark) }
        guard let e = index[Self.key(z, x, y)] ?? index[Self.key(0, 0, 0)] else { return nil }   // else the sea
        let png = data.subdata(in: e.offset..<e.offset + e.length)
        return dark ? darkened(png) : png
    }

    /// The same PNG with its PLTE colours swapped for their night pairs (and the chunk's CRC redone).
    private func darkened(_ png: Data) -> Data {
        var out = png
        var at = 8   // after the signature: length, type, data, crc per chunk
        while at + 12 <= out.count {
            let len = out[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            guard at + 12 + len <= out.count else { break }
            if out[at + 4..<at + 8].elementsEqual("PLTE".utf8) {
                for p in stride(from: at + 8, to: at + 8 + len - 2, by: 3) {
                    let c = UInt32(out[p]) << 16 | UInt32(out[p + 1]) << 8 | UInt32(out[p + 2])
                    guard let d = night[c] else { continue }
                    out[p] = UInt8(d >> 16 & 0xFF); out[p + 1] = UInt8(d >> 8 & 0xFF); out[p + 2] = UInt8(d & 0xFF)
                }
                let crc = Self.crc32(out[at + 4..<at + 8 + len])
                for i in 0..<4 { out[at + 8 + len + i] = UInt8(crc >> (24 - 8 * i) & 0xFF) }
                break
            }
            at += 12 + len
        }
        return out
    }

    private static let crcTable: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
    }
    static func crc32(_ bytes: Data) -> UInt32 {
        ~bytes.reduce(~UInt32(0)) { crcTable[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }

    private func deeper(z: Int, x: Int, y: Int, dark: Bool) -> Data? {
        let k = NSNumber(value: Self.key(z, x, y) | (dark ? 1 << 63 : 0))
        if let hit = scaled.object(forKey: k) { return hit as Data }
        let d = z - Self.maxZ, n = 1 << d
        guard let parent = tile(z: Self.maxZ, x: x >> d, y: y >> d, dark: dark), let img = UIImage(data: parent) else { return nil }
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
        // Central Singapore at z14 is bundled; deeper zooms redraw vectors; far away is sea.
        let n = 1 << 14
        let x = Int((103.85 + 180) / 360 * Double(n))
        let y = Int((1 - asinh(tan(1.29 * .pi / 180)) / .pi) / 2 * Double(n))
        assert(p.index[key(14, x, y)] != nil, "central Singapore tile missing at z14")
        assert(p.tile(z: 14, x: x, y: y).flatMap(UIImage.init(data:)) != nil, "tile bytes aren't a PNG")
        for zoom in 16...22 {
            let shift = zoom - 14
            let day = VectorMap.shared.tile(z: zoom, x: x << shift, y: y << shift, dark: false)
            let night = VectorMap.shared.tile(z: zoom, x: x << shift, y: y << shift, dark: true)
            assert(day.flatMap(UIImage.init(data:))?.cgImage?.width == 512 && day != night && night != nil,
                   "missing day or night vector geometry at zoom \(zoom)")
        }
        assert(p.tile(z: 14, x: 0, y: 0) != nil, "outside coverage must fall back to the sea tile")
        // Night: the sea turns dark, a busy tile still decodes, and the CRC matches a known value.
        assert(crc32(Data("IEND".utf8)) == 0xAE426082, "crc32 wrong")
        assert(!p.night.isEmpty, "tiles.pack has no night table")
        func brightness(_ png: Data?) -> CGFloat {
            guard let png, let img = UIImage(data: png)?.cgImage, let px = img.cropping(to: CGRect(x: 128, y: 128, width: 1, height: 1)) else { return -1 }
            let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(px, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let d = ctx.data!.assumingMemoryBound(to: UInt8.self)
            return (CGFloat(d[0]) + CGFloat(d[1]) + CGFloat(d[2])) / 765
        }
        assert(brightness(p.tile(z: 14, x: 0, y: 0)) > 0.6 && brightness(p.tile(z: 14, x: 0, y: 0, dark: true)) < 0.25, "night sea isn't dark")
        assert(p.tile(z: 14, x: x, y: y, dark: true).flatMap(UIImage.init(data:)) != nil, "dark tile isn't a PNG")
        assert(p.tile(z: 18, x: x << 4, y: y << 4, dark: true).flatMap(UIImage.init(data:)) != nil, "dark overzoom tile broken")
    }
}

nonisolated final class OfflineTileOverlay: MKTileOverlay, @unchecked Sendable {
    static let light = OfflineTileOverlay(dark: false)
    /// Dark mode and riding after sunset (the ride's `night`).
    static let dark = OfflineTileOverlay(dark: true)
    let dark: Bool
    private init(dark: Bool) {
        self.dark = dark
        super.init(urlTemplate: nil)
        canReplaceMapContent = true
        minimumZ = TilePack.minZ
        maximumZ = 22   // the closest camera (150 m) asks for z21 on a phone; past the maximum MapKit asks for nothing and the map is blank
    }
    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        // Never answer before this call returns: MapKit then leaves some tiles undrawn for good.
        DispatchQueue.global(qos: .userInitiated).async { [dark] in
            result(TilePack.shared.tile(z: path.z, x: path.x, y: path.y, dark: dark), nil)
        }
    }
}
