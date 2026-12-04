import SwiftUI

struct RootView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        TabView(selection: $store.space) {
            ForEach(AurumSpace.allCases) { space in
                NavigationStack {
                    spaceBody(space)
                        .navigationTitle(space.rawValue)
                        .navigationBarTitleDisplayMode(.large)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Text(space.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(AurumTheme.gold)
                            }
                        }
                }
                .tabItem { Text(space.subtitle) }
                .tag(space)
            }
        }
        .tint(AurumTheme.gold)
        .background(AurumTheme.obsidian.ignoresSafeArea())
    }

    @ViewBuilder
    private func spaceBody(_ space: AurumSpace) -> some View {
        switch space {
        case .messages: MessagesView()
        case .letters: LettersView()
        case .memories: MemoriesView()
        case .constellation: ConstellationView()
        case .timeCapsule: TimeCapsuleView()
        case .quiet: QuietSpaceView()
        case .sovereign: SovereignView()
        }
    }
}

struct MessagesView: View {
    @EnvironmentObject private var store: AppStore
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(store.messages) { line in
                        HStack {
                            if line.direction == .out { Spacer(minLength: 40) }
                            Text(line.text)
                                .padding(12)
                                .foregroundStyle(line.direction == .out ? AurumTheme.obsidian : AurumTheme.ivory)
                                .background(line.direction == .out ? AurumTheme.gold : AurumTheme.ink)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            if line.direction == .in { Spacer(minLength: 40) }
                        }
                    }
                }
                .padding()
            }
            HStack {
                TextField("Write a whisper…", text: $draft)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(AurumTheme.ink)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Button("Send") {
                    store.sendText(draft)
                    draft = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(AurumTheme.gold)
                .foregroundStyle(AurumTheme.obsidian)
            }
            .padding()
        }
        .background(AurumTheme.obsidian)
    }
}

struct LettersView: View {
    @EnvironmentObject private var store: AppStore
    var body: some View {
        List {
            if store.letters.isEmpty {
                Text("No letters yet. Compose a sealed letter after binding.")
                    .foregroundStyle(AurumTheme.ivory.opacity(0.7))
            }
            ForEach(store.letters) { letter in
                VStack(alignment: .leading, spacing: 6) {
                    Text(letter.title).font(.headline).foregroundStyle(AurumTheme.gold)
                    Text(letter.body).foregroundStyle(AurumTheme.ivory)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
    }
}

struct MemoriesView: View {
    @EnvironmentObject private var store: AppStore
    var body: some View {
        List(store.memories) { mem in
            VStack(alignment: .leading) {
                HStack {
                    Text(mem.title).font(.headline)
                    if mem.starred { Image(systemName: "star.fill").foregroundStyle(AurumTheme.gold) }
                }
                Text(mem.story).font(.body)
            }
        }
        .scrollContentBackground(.hidden)
        .background(AurumTheme.obsidian)
    }
}

struct ConstellationView: View {
    var body: some View {
        ZStack {
            AurumTheme.obsidian.ignoresSafeArea()
            VStack(spacing: 24) {
                Image(systemName: "sparkle")
                    .font(.system(size: 48))
                    .foregroundStyle(AurumTheme.gold)
                Text("双星")
                    .font(.largeTitle)
                    .foregroundStyle(AurumTheme.ivory)
                Text("Shared stars appear after memories are marked.")
                    .foregroundStyle(AurumTheme.ivory.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
    }
}

struct TimeCapsuleView: View {
    var body: some View {
        ContentUnavailableView("Time Capsule", systemImage: "hourglass", description: Text("Schedule a sealed note. Unlock is client-scheduled, not a cryptographic time-lock claim."))
            .foregroundStyle(AurumTheme.ivory)
            .background(AurumTheme.obsidian)
    }
}

struct QuietSpaceView: View {
    @EnvironmentObject private var store: AppStore
    var body: some View {
        Form {
            Toggle("Hide notification message bodies", isOn: $store.quietHidePreviews)
            Toggle("Dark mode", isOn: Binding(
                get: { store.colorScheme != .light },
                set: { store.colorScheme = $0 ? .dark : .light }
            ))
            Text("No read receipts or presence by default.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

struct SovereignView: View {
    @EnvironmentObject private var store: AppStore
    var body: some View {
        List {
            Section("Identity") {
                LabeledContent("Device", value: store.identity.deviceId)
                LabeledContent("Bound", value: store.bound ? "yes" : "no")
            }
            Section("Safety Number") {
                Text(store.safetyNumber.isEmpty ? "Verify after unique bind" : store.safetyNumber)
                    .font(.system(.body, design: .monospaced))
                Button("Scan invite QR") {}
                Button("Show Safety Number QR") {}
            }
            Section("Status") {
                Text(store.statusLine)
                Text("Protocol default: aurum-iv/2 (Olm). Independent audit: not performed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
