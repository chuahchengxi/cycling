# QA fixes handoff — 30 Nov 2026

Branch: `main` (was `origin/main` at `66a2bb1`: no group ride, no watchOS, TPK2 map pack).
Work done in order: **UI → places/personas → timing**. All source edits listed below.
Nothing from `.agents/`, `.superpowers/` or `skills-lock.json` was touched.

## Sources (QA reports this work is based on)

Four read-only subagents were run earlier in the session. Their scratch output lives in
`/private/var/folders/f2/5nz2lh8n3_5274n6_h9zw3xm0000gn/T/opencode/`:

- `timing-qa/` — ETA / moving time / ascent / sync findings.
- `places-qa/` — persona, place-note and search findings.
- `ui-qa/` — 48 normal + 8 large-text screenshots, `ui-qa/*.png`.
- `routing-qa/` — Python re-implementation against the bundled graphs; findings below are **not fixed**.

## 1. UI fixes (source + verification)

| Problem | File | Change |
|---|---|---|
| Route brief collapsed at largest Dynamic Type; "13..." truncated, "Uphill" stacked by character | `cyclingskibidi/Features/Routes/SheetView.swift` | `summary` and `summaryFigures` now use `ViewThatFits(in: .horizontal)` with vertical fallbacks; removed `ModeTag(...).fixedSize()`; `climb` uses `ViewThatFits` with `uphill`/`downhill` helpers, `.lineLimit(2)`. |
| "Start ride" was a native green capsule | `SheetView.swift` | Replaced with `KitButton(title: "Start ride", icon: "kit-icon-play", style: .primary)`. |
| Pinned Start button covered expanded-brief content | `SheetView.swift` | Footer `.background(KitColor.paper)` and `.frame(maxWidth: .infinity)`; scroll bottom padding 90 → 120. |
| Stats picker labels wrapped across dividers; captions hyphenated; units clipped | `cyclingskibidi/Features/Stats/StatsView.swift` | Segment label `.lineLimit(1).minimumScaleFactor(0.6)`; stat captions `.font(.caption2).lineLimit(2)`; value+unit are one concatenated `Text` with `.lineLimit(2).minimumScaleFactor(0.6)`; ride subtitle `.lineLimit(2)`. |
| Alarm label chip icon overlapped wrapped text; "80    m" had a full-width gap; third button under the bottom tape | `cyclingskibidi/Features/Navigate/KitAlarm.swift` | `@ScaledMetric labelIcon`, label `.lineLimit(2)`, numerals split into value/`m` `Text`s, ScrollView bottom padding 28 → 80. |
| Onboarding copy hidden behind page dots at large text | `cyclingskibidi/Features/Settings/OnboardingView.swift` | `@ScaledMetric(relativeTo: .body) pageFooterSpace = 120` instead of fixed 40. |
| Obstacle tiles broke words mid-syllable at large text | `cyclingskibidi/Features/Navigate/NavigateView.swift` | `@ScaledMetric kindIcon`, single-column `GridItem` at accessibility sizes, label `.fixedSize(horizontal: false, vertical: true)`. |
| "Alarm colours" title duplicated | `cyclingskibidi/Features/Settings/SettingsView.swift` | `.labelsHidden()` on the inline Picker. |
| Finished cards were native rounded, captions/values clipped | `cyclingskibidi/Features/Navigate/FinishedView.swift` | `KitColor.board` + 2 pt ink square border; captions 2 lines; value `minimumScaleFactor(0.5)`. |
| Rest-stop markers drew over the tapped-place callout | `cyclingskibidi/Map/OfflineMap.swift` | `zPriority = .max` only for start/finish/`onTop`; others `.defaultUnselected`. |
| Last Ride row sat under the glass tab bar | `cyclingskibidi/Features/Routes/QuickRideView.swift` | scroll content `.padding(.bottom, 60)`. |

**Verified:** `WAIT=15 zsh .superpowers/sdd/fix/run.sh` → `LAUNCH CLEAN`.
Screenshots after fixes (normal + `content_size accessibility-extra-extra-extra-large`):
`.../opencode/ui-verify/`, `.../opencode/ui-verify2/`, `.../opencode/ui-verify3/`.
Restored simulator content size to `medium` afterwards.
Still visible at AX5: the onboarding first page needs a small scroll to clear the page dots,
and the alarm's third button needs a scroll; both are reachable.

## 2. Places / personas fixes

- `cyclingskibidi/Features/Kit/Kit.swift`: `score` now boosts `profile.today` persona tags
  (`kids`/`quiet`/`visiting`) by 2.5 when no liked interest matches; `avoidCircles` no longer
  steers around a place whose persona tag matches today's context (e.g. "With kids" → Admiralty
  Park's 26 slides). Added self-checks for both.
- `cyclingskibidi/Features/Routes/Discovery.swift`: search haystack now includes the researched
  note, dish names, stall names and `best_time`; aliases extended (`public`, `washroom`, `wc`,
  `bathroom`, `rack`, `refill`, `bottle`, `masjid`, `hindu`, `chapel`, `synagogue`, `monastery`,
  `train`, `bus`, `interchange`, `bib gourmand`, `michelin`). `SightSheet.about` now synthesises
  a line from stalls/dishes/best time instead of saying "I don't have notes on it yet". Added
  self-checks for the new aliases.
- `cyclingskibidi/places_overlay.json`: moved the Chan Chor Min Tong note to the correctly named
  twin `w1217461283` (the `w1217461284` hall keeps a shorter accurate note); Sembawang Park
  "a section of the jetty/lawn" instead of full closure; Changi Village bike parking/queues
  reworded to what the source supports; East Coast Park 9 am claim removed; Amoy "six stalls"
  → "four ... listed here"; Soek Seng 1954 marked `"status":"closed"`; Hindhede carpark-trail
  closure 1 Sep–31 Dec 2026 added; Windsor `dismount` → `park_and_walk` plus "bicycles not
  allowed inside; park at Venus Drive"; Mandai Wildlife Bridge persona `wildlife` only.
- `cyclingskibidi/places.json`: MegaZip capitalisation; Fountain of Wealth `reservoir` → `attraction`;
  "Masjid Tememggong" → "Masjid Temenggong".
- **Checked, no change needed:** Masjid Sultan (`w155990076`) already has Sunday hours
  `[6,600,720]` and `[6,840,960]`, so the reported P0 Sunday "Closed today" bug is not present
  in this version.

## 3. Timing fixes

- `cyclingskibidi/Routing/Routing.swift`: `duration(..., walk:)` costs footpath metres at 5 km/h
  instead of cycling pace; `plan.expected` and `currentExpectedSeconds` include `walkSegments`;
  `Route.apply` sets `bikeRaw` first and stores `plan.expected` (fixes ETA saved for the wrong
  bike). Self-checks for walk cost and stored bike ETA added.
- `cyclingskibidi/Routing/Providers.swift`: `movingTime(from:)` sums sampled moving intervals
  (drops >30 s GPS gaps and stopped time) and is used for both HealthKit and GPX imports instead
  of `workout.duration` / last timestamp; HealthKit sync now pages through all workouts in
  100-workout batches (predicate end date walks backwards) instead of only fetching the newest
  100; imported altitude is smoothed before `Geo.climb`. Added `Providers.selfCheck()`.
- `cyclingskibidi/Models/Geo.swift`: `smooth(_:window:)` moving average; self-check proves raw
  ±4 m jitter invents >20 m climb while smoothed data invents <1 m.
- `cyclingskibidi/Features/Navigate/RideRecorder.swift`: ride finish smooths GPS altitude and
  uses a 4 m gate; speed/maxSpeed/rollingSpeed are no longer updated while paused.
- `cyclingskibidi/Features/Stats/StatsView.swift`: Week/Month/Year boundaries use `Closures.sg`
  (UTC+8) rather than the phone's calendar.
- `cyclingskibidi/App/cyclingskibidiApp.swift`: calls `Providers.selfCheck()`.

**Verified:** `WAIT=15 zsh .superpowers/sdd/fix/run.sh` → `LAUNCH CLEAN` after each phase and
finally after all phases. JSON validity checked with `python3 -c "import json; ..."` on both
`places.json` and `places_overlay.json`.

## Known issues NOT fixed (for the next agent)

From `routing-qa/` (all read-only findings, with concrete inputs in that folder):

1. **P1** `PCNGraph.extra()` / `PCNRouting.isClosed` test edge *endpoints* only. A rider's
   40 m "Path closed" mark at the midpoint of the 857 m PCN edge between
   `(1.3510492, 103.9268015)` and `(1.3578246, 103.9304767)` is ignored; the route passes
   0 m from it. Fix: split long edges (~25 m) or test point-to-segment distance.
2. **P2** `Geo.snap` (`Models/Geo.swift:271`) uses a strict lateral tie-break, so the return leg
   of an out-and-back snaps to the outbound leg; `distanceAlong` freezes ~244 m behind.
3. **P3** `RoadGraph.walkedRuns` `minimum: 15` drops short footway stretches, so a PAB rides a
   13 m footpath with no walk-your-bike zone (LTA prohibits this at any length).
4. **P4** PCN 6 m grid quantisation merges vertices up to 8.1 m apart and separates nodes 1.18 m
   apart in different components.
5. **P6/P7** `selfCheckScenic` only prints the bent ratio (never asserts); PAB self-check never
   asserts walked metres > 0; `RouteDetailView.stopIndex` uses `>` not `>=` at exact equality.

From `timing-qa/`: GPX dedup key uses a relative first timestamp (always 0), so two files with
the same name and point count collide — latent because `makeRide()` is not wired to the UI.

From `ui-qa/`: see "Still visible at AX5" above.

## How to re-verify quickly

```sh
cd "/Users/chengxi/Downloads/Xcode/xcode lol/cyclingskibidi"
WAIT=15 zsh .superpowers/sdd/fix/run.sh          # build + all runtime self-checks; expect LAUNCH CLEAN
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
MODES="light dark" DELAY=7 OUT=/tmp/qa zsh .superpowers/sdd/fix/shots.sh detail detail-full stats onboarding alarm-hazard mark finished
xcrun simctl ui <SIM> content_size accessibility-extra-extra-extra-large   # then repeat shots.sh
xcrun simctl ui <SIM> content_size medium                                  # restore
```

Note: `xcodebuild` sometimes rewrites `project.pbxproj` (LastUpgradeCheck / DEVELOPMENT_TEAM /
STRING_CATALOG_GENERATE_SYMBOLS). Those are automatic Xcode settings, not intentional work —
restore with `git checkout -- cyclingskibidi.xcodeproj/project.pbxproj` before committing.
