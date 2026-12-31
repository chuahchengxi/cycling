import SwiftUI

struct OnboardingView: View {
    private enum Step: Int, CaseIterable {
        case bike, rest, interests, context, voice, falls, ready

        var previous: Step? { Step(rawValue: rawValue - 1) }
    }

    private enum ScrollTarget { case question }

    @AppStorage(AppSettings.onboarded) private var onboarded = false
    @AppStorage(AppSettings.dictation) private var spoken = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var day = Closures.sg.startOfDay(for: Closures.now)
    @AppStorage(RiderProfile.storageKey) private var profileRaw = ""
    @State private var profile = RiderProfile.stored
    @State private var answered: Set<Step> = []
    @State private var current = Step.bike
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var questionFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                if let previous = current.previous {
                    Button { current = previous } label: {
                        Image(systemName: "chevron.backward").font(.headline)
                            .frame(width: 44, height: 48).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Previous question")
                }
                KitSegmentBar(progress: Double(current.rawValue + 1) / Double(Step.allCases.count),
                              segments: Step.allCases.count)
                    .accessibilityLabel("Conversation progress")
                if current != .ready {
                    Button(action: finish) {
                        Text("Skip")
                            .frame(minWidth: 48, minHeight: 48)
                            .contentShape(Rectangle())
                    }
                    .accessibilityHint("Saves your choices and skips the remaining questions.")
                }
            }
            .buttonStyle(.plain)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 20) {
                        ForEach(Step.allCases.prefix(current.rawValue), id: \.self) { step in
                            VStack(spacing: 14) {
                                KitBubble(label: "Kit", text: prompt(step))
                                Button { current = step } label: {
                                    Text(reply(step))
                                        .font(.body.weight(.medium))
                                        .multilineTextAlignment(.leading)
                                        .padding(.horizontal, 16).padding(.vertical, 12)
                                        .foregroundStyle(KitColor.ink)
                                        .background(KitColor.sage)
                                        .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
                                        .environment(\.colorScheme, .light)
                                }
                                .buttonStyle(.kitPress)
                                .accessibilityHint("Change this answer")
                                .padding(.leading, 36)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }
                        conversation
                            .id(ScrollTarget.question)
                    }
                    .id(day)
                    .padding(.vertical, 20)
                    .padding(.trailing, 4)
                }
                .onChange(of: current) {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.28)) {
                        proxy.scrollTo(ScrollTarget.question, anchor: .top)
                    }
                    questionFocused = true
                }
            }
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .kitScreen()
        .task(id: scenePhase) { try? await refreshRideDay($day) }
        .onChange(of: profile) { profileRaw = profile.encoded }
    }

    private var conversation: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 14) {
                KitAvatar(mood: current == .falls ? .alarmed : .happy, size: 60)
                Text(prompt(current))
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Kit. \(prompt(current))")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($questionFocused)
            }
            .kitCard(shadow: true, padding: 20)

            switch current {
            case .bike:
                RiderChoices(profile: $profile, group: .bike, showsHeadings: false, showsSelection: answered.contains(.bike)) {
                    answered.insert(.bike)
                    current = .rest
                }
            case .rest:
                RiderChoices(profile: $profile, group: .level, showsHeadings: false, showsSelection: answered.contains(.rest)) {
                    answered.insert(.rest)
                    current = .interests
                }
            case .interests:
                RiderChoices(profile: $profile, group: .interests, showsHeadings: false)
                KitButton(title: profile.likes.isEmpty ? "Surprise me" : "Those are my favourites", style: .primary) {
                    current = .context
                }
            case .context:
                RiderChoices(profile: $profile, group: .context, showsHeadings: false)
                KitButton(title: profile.today.isEmpty ? "Nothing special today" : "That’s the plan", style: .primary) {
                    current = .voice
                }
            case .voice:
                Text("You’ll see every alert on screen either way. Turns are always shown on the map.")
                OnboardingAnswer(title: "Just show me", icon: "kit-icon-quiet", selected: answered.contains(.voice) && !spoken) {
                    answered.insert(.voice)
                    spoken = false
                    current = .falls
                }
                OnboardingAnswer(title: "Yes, read them aloud", icon: "kit-icon-sound", selected: answered.contains(.voice) && spoken) {
                    answered.insert(.voice)
                    spoken = true
                    current = .falls
                }
            case .falls:
                Text("If you stay still and don’t respond in 30 seconds, I’ll sound a loud alarm even with voice off. Someone nearby can tap Call 995. I never call automatically.")
                    .font(.callout)
                VStack(spacing: 12) {
                    ForEach([FallSensitivity.normal, .low, .high, .off], id: \.self) { sensitivity in
                        OnboardingAnswer(title: fallReply(sensitivity), selected: answered.contains(.falls) && profile.fallSensitivity == sensitivity) {
                            answered.insert(.falls)
                            profile.fallSensitivity = sensitivity
                            current = .ready
                        }
                    }
                }
            case .ready:
                KitButton(title: "Let’s plan a ride", icon: "kit-icon-bike", style: .primary, action: finish)
            }
        }
    }

    private func prompt(_ step: Step) -> String {
        switch step {
        case .bike:
            return "Hi, I’m Kit! I’ll help you find your way around Singapore.\nWhat are you riding?"
        case .rest:
            let bike = profile.bike
            let response = bike == .rental
                ? "I’ll add \(Int(bike.findBikeSeconds / 60)) minutes to find a rental bike and \(Int(bike.parkBikeSeconds / 60)) to park it."
                : "I’ll plan for your \(bike.phrase)."
            return "\(response) How far do you like to ride before a break?"
        case .interests:
            return "On longer rides outside Fast mode, I’ll look for a rest stop every \(profile.level.restDistance). What else would you stop for? Pick as many as you like."
        case .context:
            let response = profile.likes.isEmpty ? "I’ll pick a few spots along the way." : "I’ll look for spots like that."
            return "\(response) Anything special about today’s ride?"
        case .voice:
            let response = profile.today.contains(.kids) ? "I’ll plan with the kids in mind."
                : profile.today.contains(.quiet) ? "I’ll look for quieter paths."
                : profile.today.contains(.visiting) ? "Welcome to Singapore!"
                : "I’ll watch for hazards along the way."
            return "\(response) Would you like me to read alerts and answers aloud?"
        case .falls:
            let response = spoken ? "I’ll read them out." : "I’ll keep my voice off."
            return "\(response) What kind of fall should I check in about?"
        case .ready:
            let response = profile.fallSensitivity == .off ? "Fall checks are off." : "I’ll check in if I detect a fall."
            return "\(response) Let’s pick a destination! Search on Ride and I’ll plan a route from your location."
        }
    }

    private func reply(_ step: Step) -> String {
        switch step {
        case .bike: profile.bike.label
        case .rest: profile.level.restDistance
        case .interests: profile.likes.isEmpty ? "Surprise me" : Interest.allCases.filter(profile.likes.contains).map(\.label).joined(separator: ", ")
        case .context: profile.today.isEmpty ? "Nothing special today" : RideContext.allCases.filter(profile.today.contains).map(\.label).joined(separator: ", ")
        case .voice: spoken ? "Yes, read them aloud" : "Just show me"
        case .falls: fallReply(profile.fallSensitivity)
        case .ready: ""
        }
    }

    private func fallReply(_ sensitivity: FallSensitivity) -> String {
        switch sensitivity {
        case .normal: "After a hard fall"
        case .low: "Only after a very hard fall"
        case .high: "Even after a softer fall"
        case .off: "Skip fall checks"
        }
    }

    private func finish() {
        if answered.contains(.rest) { profile.levelAnsweredAt = .now }
        profileRaw = profile.encoded
        onboarded = true
    }
}

struct OnboardingAnswer: View {
    let title: String
    var icon: String? = nil
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                if let icon {
                    Image(selected ? "kit-icon-check" : icon)
                        .renderingMode(.template).resizable()
                        .frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(selected ? Color(hex: 0x2B2A27) : KitColor.ink)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .background(selected ? KitColor.sage : KitColor.board)
            .overlay(Rectangle().strokeBorder(KitColor.ink, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.kitPress)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#Preview { OnboardingView() }
