# Night Riding Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The app knows when it gets dark (calculated on the phone, no network). Before a ride that will run past sunset, Kit says so and offers a lit route. At sunset during a ride, Kit reminds the rider to turn on their lights. After dark the map is dimmed for night eyes.

**Depends on:** `08-bike-profiles` Task 2 (the `lit`/`unlit` edge flags in `roads.bin`).

**Architecture:**
- `Sun.swift` holds the NOAA solar-position equations (about 40 lines, pure and `nonisolated`): `Sun.sunset(on: Date, at: Coord) -> Date` and `sunrise`. Singapore's sunset only moves between about 18:50 and 19:20 over the year, which makes the selfCheck bounds easy.
- **Brief:** if `now + route.currentExpectedSeconds` passes sunset, show a Kit bubble: "This ride ends about 25 min after sunset. Lights on." It has a **Lit route** button, which re-plans with `lit: true`.
- **Routing:** `Routing.plan(... lit: Bool)`. When it's on, `RoadGraph` multiplies the cost of `unlit` edges by 3 and of unknown edges by 1.3. Park connectors count as lit (they mostly are; tag this `ponytail:` and check against OSM `lit` coverage).
- **Ride:** `RideRecorder` sets `isDark` when the time crosses sunset, and gives a one-off `onAlarmWarn`-style nudge, "Sunset: lights on", on the phone and the watch.
- **Map at night:** `OfflineTileOverlay` serves the same light tiles. In dark mode or after sunset, `OfflineMap` lays a translucent dark layer over the tiles (an `MKTileOverlayRenderer` subclass that draws a 45 % ink rect after `super.draw`). That's cheaper than shipping a second 45 MB dark tile pack. A proper dark pack is a later option: `tiles.py` with a night palette.

**Tech Stack:** Swift/SwiftUI/MapKit, iOS 18+, `selfCheck()` asserts.

## Global Constraints

- Fully offline (memory `offline-first`).
- The law: Singapore requires a white front light and a red rear light between 7 pm and 7 am. Check the current LTA wording, put it in the copy, and cite it in Credits. Use "lights on" copy, not a lecture.
- Never block a ride. Night is information plus an offer.
- The dimming respects Increase Contrast: dim less, so labels keep 4.5:1. Check this with `KitColor.contrast`.

## Review Focus

1. **Time zones and DST:** calculate in UTC and display in `Closures.sg`, Singapore time (`Routing/Closures.swift`). A phone set to another time zone must still get the right sunset.
2. **Rides that start after dark:** the bubble says "It's dark: lights on" with no "ends after sunset" maths.
3. **Lit routing doesn't explode distance:** cap the extra at 30 %, as the scenic slider does. If lit routing costs more than that, keep the shorter route and say so.
4. **Dimming must not hide our own lines and pins.** The overlay is the tile renderer only; route lines are drawn above it.

---

### Task 1: Sun

**Files:** Create `cyclingskibidi/Routing/Sun.swift`; wire up the selfCheck in `App/cyclingskibidiApp.swift` (`runSelfChecks`)

- [ ] NOAA equations (declination, equation of time, hour angle at −0.833°).
- [ ] selfCheck: Singapore on 2026-06-21 sets at 19:10 ± 5 min SGT and on 2026-11-30 at 19:00 ± 8 min; sunrise comes before sunset; the polar fallback returns nil and doesn't crash.

### Task 2: Brief bubble and lit re-plan

**Files:** Modify `Features/Routes/SheetView.swift`, `RouteDetailView.swift`, `Routing/Routing.swift`, `Routing/RoadGraph.swift`

- [ ] `Routing.plan(... lit:)` and the `RoadGraph` cost factor (needs the `08` flags).
- [ ] A `KitBubble` in the collapsed brief when the ride passes sunset, with a **Lit route** button that calls `replan(lit: true)`.
- [ ] selfCheck: with an unlit shortcut and a lit detour 10 % longer, `lit: true` picks the detour.

### Task 3: Sunset nudge mid-ride

**Files:** Modify `Features/Navigate/RideRecorder.swift`, `NavigateView.swift`

- [ ] `RideRecorder.isDark`, plus a one-off `onSunset` callback (injectable `now` already exists, line 42, for tests).
- [ ] NavigateView shows a small Kit banner, "Sunset: lights on", for 8 s, gives a phone tap, and sends a watch warn via `WatchLink.warn`-style.
- [ ] selfCheck with an injected clock: it fires once at sunset and never again after a pause and resume.

### Task 4: Night map

**Files:** Modify `cyclingskibidi/Map/OfflineMap.swift`

- [ ] `NightTileRenderer: MKTileOverlayRenderer` draws the tile, then fills an ink rectangle at 0.45 alpha (0.3 with Increase Contrast).
- [ ] Use it when `traitCollection.userInterfaceStyle == .dark` or `isDark`, and re-render when that changes.
- [ ] Screenshot the brief and the ride in both looks.
