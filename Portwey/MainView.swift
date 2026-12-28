import SwiftUI
import LauncherCore

enum SidebarItem: Hashable {
    case library
    case steam
    case presets
    case bottles
    case runtimes
}

struct MainView: View {
    @Environment(AppState.self) private var appState
    @Environment(GameRunner.self) private var runner
    @Environment(GameLibrary.self) private var library
    @Environment(SetupManager.self) private var setup

    var body: some View {
        @Bindable var appState = appState
        @Bindable var runner = runner

        NavigationSplitView {
            List(selection: $appState.sidebarSelection) {
                Section("Portwey") {
                    Label("Library", systemImage: "square.grid.2x2")
                        .tag(SidebarItem.library)
                    Label("Steam (beta)", systemImage: "cloud")
                        .tag(SidebarItem.steam)
                    Label("Presets", systemImage: "slider.horizontal.3")
                        .tag(SidebarItem.presets)
                    Label("Bottles", systemImage: "shippingbox")
                        .tag(SidebarItem.bottles)
                    Label("Runtimes", systemImage: "cpu")
                        .tag(SidebarItem.runtimes)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
            .safeAreaInset(edge: .bottom) {
                NowPlayingView()
                    .padding(12)
            }
        } detail: {
            switch appState.sidebarSelection ?? .library {
            case .library:
                LibraryView()
            case .steam:
                SteamView()
            case .presets:
                PresetsView()
            case .bottles:
                BottlesView()
            case .runtimes:
                RuntimesView()
            }
        }
        .confirmationDialog(
            "Translate \(runner.translationOffer?.title ?? "this game")?",
            isPresented: Binding(
                get: { runner.translationOffer != nil },
                set: { if !$0 { runner.translationOffer = nil } }
            ),
            titleVisibility: .visible,
            presenting: runner.translationOffer
        ) { game in
            Button("Translate & Play") {
                guard let runtime = setup.runtime else { return }
                Task { await runner.translate(game, runtime: runtime, thenPlay: true) }
            }
            Button("Play Without Translating") {
                playUntranslated(game)
            }
            Button("Don't Ask Again for This Game") {
                var updated = game
                updated.translationPromptDisabled = true
                library.update(updated)
                playUntranslated(updated)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This game's text looks Japanese. Portwey can translate its data files to English with Google Translate (the lines are sent to Google). The original files are backed up and can be restored from the game's Settings.")
        }
        .sheet(isPresented: Binding(
            get: { runner.translationProgress != nil },
            set: { _ in }
        )) {
            TranslationProgressSheet()
                .interactiveDismissDisabled()
        }
    }

    private func playUntranslated(_ game: Game) {
        guard let runtime = setup.runtime else { return }
        Task { await runner.launch(game, runtime: runtime) }
    }
}

private struct TranslationProgressSheet: View {
    @Environment(GameRunner.self) private var runner

    var body: some View {
        VStack(spacing: 14) {
            Text("Translating…")
                .font(.headline)
            ProgressView(value: runner.translationProgress?.fraction ?? 0)
                .frame(width: 320)
            Text(runner.translationProgress?.message ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Cancel", role: .cancel) {
                runner.cancelTranslation()
            }
        }
        .padding(28)
    }
}

// MARK: - Now playing

private struct NowPlayingView: View {
    @Environment(GameRunner.self) private var runner
    @Environment(GameLibrary.self) private var library

    var body: some View {
        if let id = runner.activeGameID, let game = library.games.first(where: { $0.id == id }) {
            HStack(spacing: 10) {
                GameCoverView(game: game, iconSize: 10)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 2) {
                    Text(runner.isRunning(id) ? "Now playing" : "Starting…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(game.title)
                        .font(.callout.bold())
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if runner.isRunning(id) {
                    Button {
                        Task { await runner.stop() }
                    } label: {
                        Image(systemName: "stop.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("Stop")
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
