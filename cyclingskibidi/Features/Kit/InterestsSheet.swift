//
//  InterestsSheet.swift
//  cyclingskibidi
//
//  "What do you ride for?" (Figma v3 · 01). Shared with guided setup.
//

import SwiftUI

struct InterestsSheet: View {
    @AppStorage(RiderProfile.storageKey) private var raw = ""
    @Environment(\.dismiss) private var dismiss
    @State private var profile = RiderProfile()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("What do you ride for?")
                    .font(.largeTitle.bold())
                    .frame(maxWidth: .infinity, alignment: .leading)

                KitBubble(label: "Kit",
                          text: "Pick a few. I'll choose stops along your routes and learn from where you actually stop.")

                RiderChoices(profile: $profile, group: .interests)
                RiderChoices(profile: $profile, group: .context)
                RiderChoices(profile: $profile, group: .bike)
                RiderChoices(profile: $profile, group: .level)
            }
            .padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            KitButton(title: "Done", icon: "kit-icon-check", style: .primary) {
                if profile.level != RiderProfile.stored.level { profile.levelAnsweredAt = .now }
                raw = profile.encoded
                dismiss()
            }
            .padding(20)
            .background(KitColor.paper)
        }
        .kitScreen()
        .onAppear { profile = RiderProfile.decode(raw) ?? RiderProfile() }
    }
}

struct RiderChoices: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    enum Grouping { case bike, level, interests, context }
    @Binding var profile: RiderProfile
    let group: Grouping

    var showsHeadings = true
    var showsSelection = true
    var onAnswer: (() -> Void)? = nil

    var body: some View {
        switch group {
        case .interests:
            section("What I like", "Picks the places Kit suggests") {
                ForEach(Interest.allCases, id: \.self) { interest in
                    chip(interest.label, interest.kitIcon, on: profile.likes.contains(interest)) {
                        profile.likes.formSymmetricDifference([interest])
                    }
                }
            }
        case .context:
            section("How I'm riding today", "Shapes the route itself") {
                ForEach(RideContext.allCases, id: \.self) { context in
                    chip(context.label, context.kitIcon, on: profile.today.contains(context)) {
                        profile.today.formSymmetricDifference([context])
                    }
                }
            }
        case .bike:
            section("What do you ride?", "Sets your pace and the paths you may use") {
                ForEach(BikeType.allCases, id: \.self) { bike in
                    chip(bike.label, bike.kitIcon, on: showsSelection && profile.bike == bike) {
                        profile.bike = bike
                        onAnswer?()
                    }
                }
            }
        case .level:
            if showsHeadings {
                VStack(alignment: .leading, spacing: 8) {
                    Text("How long can you ride between stops?").font(.headline)
                    let level = Picker("Rider level", selection: $profile.level) {
                        ForEach(RiderLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    if dynamicTypeSize > .large {
                        level.pickerStyle(.menu)
                    } else {
                        level.pickerStyle(.segmented)
                    }
                    Text(profile.level.detail).font(.footnote).foregroundStyle(KitColor.muted)
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(RiderLevel.allCases, id: \.self) { level in
                        chip(level.restDistance, "kit-icon-rest", on: showsSelection && profile.level == level) {
                            profile.level = level
                            onAnswer?()
                        }
                    }
                }
            }
        }
    }

    private func section<Chips: View>(_ title: String, _ subtitle: String, @ViewBuilder chips: () -> Chips) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeadings {
                Text(title).font(.headline)
                Text(subtitle).font(.footnote).foregroundStyle(KitColor.muted)
            }
            if showsHeadings && dynamicTypeSize <= .xLarge {
                FlowLayout(spacing: 8) { chips() }
            } else {
                VStack(alignment: .leading, spacing: 10) { chips() }
            }
        }
    }

    @ViewBuilder
    private func chip(_ title: String, _ icon: String, on: Bool, toggle: @escaping () -> Void) -> some View {
        if !showsHeadings {
            OnboardingAnswer(title: title, icon: icon, selected: on, action: toggle)
        } else {
            Button(action: toggle) {
                Label {
                    Text(title)
                } icon: {
                    Image(on ? "kit-icon-check" : icon).renderingMode(.template).resizable()
                        .frame(width: 16, height: 16).accessibilityHidden(true)
                }
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .foregroundStyle(on ? Color(hex: 0x2B2A27) : KitColor.ink)
                .background(on ? KitColor.sage : KitColor.board, in: Capsule())
                .overlay(Capsule().strokeBorder(KitColor.ink, lineWidth: on ? 2 : 0))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
        }
    }
}

extension Interest {
    /// Kit's pixel mark for each "What I like" chip (Figma v3 · 01).
    var kitIcon: String {
        switch self {
        case .nature: "kit-icon-photo"
        case .food: "kit-icon-food"
        case .architecture: "kit-icon-architecture"
        case .heritage: "kit-icon-heritage"
        case .wildlife: "kit-icon-wildlife"
        case .art: "kit-icon-art"
        case .cafes: "kit-icon-cafe"
        }
    }
}

extension RideContext {
    /// Kit's pixel mark for each "How I'm riding today" chip.
    var kitIcon: String {
        switch self {
        case .kids: "kit-icon-kids"
        case .visiting: "kit-icon-tourist"
        case .quiet: "kit-icon-quiet"
        }
    }
}

#Preview { InterestsSheet() }
