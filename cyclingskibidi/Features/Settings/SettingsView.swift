//
//  SettingsView.swift
//  cyclingskibidi
//
//  Everything a rider may want to change after the first launch: what Kit picks for,
//  how alarms look and sound, fall detection, and resets. Values live in AppStorage.
//

import SwiftUI

/// AppStorage keys outside the rider profile.
nonisolated enum AppSettings {
    static let autoPause = "autoPause"
    static let autoRecenter = "autoRecenter"
    static let batterySaver = "rideBatterySaver"
    static let turnHaptics = "turnHaptics"
    static let onboarded = "onboarded"
    static let warnBeep = "alarmWarnBeep"     // beep + buzz at 250 m, before an alarm takes over
    static let dictation = "spokenDictation"  // Kit reads warnings and answers aloud; on by default

    /// Read outside a view (the recorder's warn callback). Missing = on.
    static func flag(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}

/// Colours for the full-screen alarms. Presets only, so every one is checked for WCAG AA:
/// a free colour picker could make the alarm text unreadable.
nonisolated enum AlertScheme: String, CaseIterable, Identifiable {
    case kit, highVisibility, colourBlind

    static let storageKey = "alertScheme"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .kit: "Kit (ochre and terracotta)"
        case .highVisibility: "High visibility (yellow and red)"
        case .colourBlind: "Colour-blind safe (orange and blue)"
        }
    }

    /// Fills for hazard alarms and for no-access alarms (expressway, closure, walk).
    var fills: (obstacle: UInt32, noAccess: UInt32) {
        switch self {
        case .kit: (0xC5AF76, 0xB78773)
        case .highVisibility: (0xFFD60A, 0xC8102E)
        case .colourBlind: (0xE69F00, 0x005A9C)
        }
    }

    static let ink: UInt32 = 0x2B2A27, white: UInt32 = 0xFFFFFF

    /// Ink or white, whichever reads better on `fill`.
    static func text(on fill: UInt32) -> UInt32 {
        KitColor.contrast(ink, fill) >= KitColor.contrast(white, fill) ? ink : white
    }

    static var current: AlertScheme {
        AlertScheme(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .kit
    }

    static func selfCheck() {
        for s in allCases {
            for fill in [s.fills.obstacle, s.fills.noAccess] {
                assert(KitColor.contrast(text(on: fill), fill) >= 4.5, "\(s) alarm text fails WCAG AA on \(String(fill, radix: 16))")
                // Button outlines use the text colour; the filled button is ink, outlined so it reads on dark fills.
                assert(KitColor.contrast(text(on: fill), fill) >= 3, "\(s) button outlines fail non-text contrast")
            }
            assert(s.fills.obstacle != s.fills.noAccess, "\(s): hazard and no-access alarms must differ")
        }
        assert(text(on: 0xC5AF76) == ink && text(on: 0xC8102E) == white, "text colour follows the fill")
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""
    @AppStorage(AlertScheme.storageKey) private var scheme: AlertScheme = .kit
    @AppStorage(AppSettings.warnBeep) private var warnBeep = true
    @AppStorage(AppSettings.dictation) private var dictation = true
    @AppStorage(AppSettings.onboarded) private var onboarded = true
    @AppStorage(RideStat.storageKey) private var rideStats = ""

    @AppStorage(AppSettings.autoPause) private var autoPause = false
    @AppStorage(AppSettings.autoRecenter) private var autoRecenter = true
    @AppStorage(AppSettings.batterySaver) private var batterySaver = false
    @AppStorage(AppSettings.turnHaptics) private var turnHaptics = true

    @State private var showInterests = false
    @State private var showCredits = false
    @State private var confirmForget = false
    @State private var replayWelcome = false

    private var profile: Binding<RiderProfile> {
        Binding(get: { RiderProfile.decode(profileRaw) ?? RiderProfile() }, set: { profileRaw = $0.encoded })
    }

    var body: some View {
        NavigationStack {
            // Grouped, not inset: square rows, in step with Kit's square corners.
            List {
                Section("Your riding") {
                    Button { showInterests = true } label: {
                        LabeledContent {
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        } label: {
                            Text("Interests and rider level").foregroundStyle(.primary)
                            Text(ridingSummary).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Picker("What you ride", selection: profile.bike) {
                        ForEach(BikeType.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }

                ShelterPreferenceView()
                Section {
                    Toggle("Auto-pause at stops", isOn: $autoPause)
                    Toggle("Recenter after 12 seconds", isOn: $autoRecenter)
                    Toggle("Turn vibrations", isOn: $turnHaptics)
                    Toggle("Battery saver", isOn: $batterySaver)
                } header: {
                    Text("Navigation")
                } footer: {
                    Text("One tap for left, two for right, three for a U-turn. Battery saver uses a flat, north-up map and moves the camera less often. GPS recording and alerts stay active.")
                }

                Section {
                    Picker("Alarm colours", selection: $scheme) {
                        ForEach(AlertScheme.allCases) { s in
                            HStack(spacing: 10) {
                                swatch(s.fills.obstacle)
                                swatch(s.fills.noAccess)
                                Text(s.label)
                            }
                            .tag(s)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()   // the section header is the only title
                } header: {
                    Text("Alarm colours")
                } footer: {
                    Text("The first colour is for hazards riders marked, the second for expressways, closures and walk-your-bike stretches.")
                }

                Section {
                    let shown = RideStat.decode(rideStats)
                    ForEach(RideStat.allCases) { stat in
                        Toggle(stat.title, isOn: Binding(
                            get: { shown.contains(stat) },
                            set: { on in rideStats = RideStat.encode(on ? shown + [stat] : shown.filter { $0 != stat }) }))
                        // At least one, at most four: what fits across the box.
                        .disabled(shown.contains(stat) ? shown.count == 1 : shown.count >= RideStat.maxShown)
                    }
                } header: {
                    Text("During a ride")
                } footer: {
                    Text("Pick up to \(RideStat.maxShown) figures for the box under the next turn. The moving time always shows.")
                }

                Section {
                    Toggle("Beep and buzz before an alarm", isOn: $warnBeep)
                    Toggle("Kit speaks (dictation)", isOn: $dictation)
                } header: {
                    Text("Sounds")
                } footer: {
                    Text("Turn Kit's voice off for silence: warnings and answers like the nearest water still appear on screen. The help alarm always rings, even on silent and through the loudspeaker. Directions are on screen only.")
                }

                Section {
                    Picker("Fall detection", selection: profile.fallSensitivity) {
                        ForEach(FallSensitivity.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                } header: {
                    Text("Safety")
                } footer: {
                    Text("If you fall hard and lie still, you get 30 seconds to say you're OK before a loud alarm rings with a button to call 995. Nothing is ever sent or called without a tap. High notices softer falls; Low only the hardest.")
                }

                Section {
                    let learned = profile.wrappedValue.weights.filter { $0.value != 0 }.sorted { $0.value > $1.value }
                    if learned.isEmpty {
                        Text("Nothing yet. Stop at or skip Kit's picks on a ride and it learns what you like.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(learned, id: \.key) { category, weight in
                        let icon = Discovery.icon(for: category)
                        LabeledContent {
                            Text(weight > 0 ? "Picks more" : "Picks fewer")
                                .foregroundStyle(weight > 0 ? KitColor.accentStrong : KitColor.terracotta)
                        } label: {
                            Label(icon.label, systemImage: icon.symbol)
                        }
                    }
                    KitButton(title: "Forget what Kit has learned", icon: "kit-icon-close", style: .destructive) { confirmForget = true }
                        .disabled(learned.isEmpty)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    Text("What Kit has learned")
                } footer: {
                    Text("Kit learns from where you stop and skip. Forgetting keeps your interests.")
                }

                Section {
                    VStack(spacing: 12) {
                        KitButton(title: "Credits and data sources", icon: "kit-icon-chevron", style: .secondary) { showCredits = true }
                        KitButton(title: "Show the welcome again", icon: "kit-icon-play", style: .secondary) { replayWelcome = true; dismiss() }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                }
            }
            .listStyle(.grouped)
            .kitScreen(ink: false)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $showInterests) { InterestsSheet() }
            .sheet(isPresented: $showCredits) { CreditsView() }
            .confirmationDialog("Forget what Kit has learned?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { withAnimation { profile.wrappedValue.weights = [:] } }
            } message: {
                Text("Kit's picks go back to your interests alone.")
            }
        }
        // Only once this sheet has gone, so the welcome cover isn't stacked on it.
        .onDisappear { if replayWelcome { onboarded = false } }
    }

    private var ridingSummary: String {
        let p = profile.wrappedValue
        let likes = p.likes.isEmpty ? "No interests picked" : Interest.allCases.filter(p.likes.contains).map(\.label).joined(separator: ", ")
        return "\(likes) · \(p.level.label)"
    }

    private func swatch(_ hex: UInt32) -> some View {
        Rectangle().fill(Color(hex: hex)).frame(width: 22, height: 22)
            .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
            .accessibilityHidden(true)
    }
}

#Preview { SettingsView() }
