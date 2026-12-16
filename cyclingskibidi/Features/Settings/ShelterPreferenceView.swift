import SwiftUI

struct ShelterPreferenceView: View {
    @AppStorage(ShelterPreference.storageKey) private var preferShelter = false

    var body: some View {
        Section {
            Toggle("Prefer sheltered routes", isOn: $preferShelter)
        } footer: {
            Text("When it rains, turn this on to favour covered paths on rides and walks. Routes may be longer. Uses offline LTA maps.")
        }
    }
}
