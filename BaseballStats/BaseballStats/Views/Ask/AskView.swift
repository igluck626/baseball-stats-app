//
//  AskView.swift
//  BaseballStats
//
//  The Ask screen, presented full-screen from the floating button on the
//  tab root. Ask a plain-English question about any player's stats or
//  situational numbers and get one phrased answer back.
//
//  The transcript is a HISTORY, not a chat: each question is answered
//  independently (no memory), so every Q&A is its own CARD — the question
//  is a muted header at the top of the card, the answer is the body. No
//  bubbles, no alignment tricks, no avatars. It reads as "here's what you
//  asked, here's what I found," top to bottom.
//

import SwiftUI

struct AskView: View {
    /// The one-line notice under the examples, ending in a tappable "Privacy Policy".
    static var aiNotice: AttributedString {
        var text = AttributedString("Questions go to our server and to Anthropic's AI to work out the answer, so please leave out personal information. ")
        var link = AttributedString("Privacy Policy")
        link.link = APIClient.baseURL.appendingPathComponent("privacy")
        text.append(link)
        return text
    }

    @Environment(\.dismiss) private var dismiss
    /// The window's Ask state (see `AskSceneState`): the conversation and the
    /// draft outlive this screen, so dismissing and reopening keeps them.
    @ObservedObject private var ask: AskSceneState
    @ObservedObject private var viewModel: AskViewModel
    /// The draft, saved with this run's id so a scene rebuilt mid-run reopens
    /// with it. The conversation is kept in memory only.
    @SceneStorage("scene.ask.draft") private var storedDraft: String?
    @SceneStorage("scene.ask.launchID") private var storedLaunch: String?
    @State private var path = NavigationPath()
    @FocusState private var inputFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Tappable starters, grouped — shown ONLY in the empty state. Once the
    /// user has asked anything, the transcript takes over and these disappear.
    ///
    /// ⚠️ THE CATEGORIES ARE DERIVED FROM THE TOOLS, not invented to look
    /// complete. Each maps to one or more of the sixteen the backend exposes:
    /// a player's numbers (situational / rates / splits), leaders (leaderboard
    /// / rate leaderboard), comparisons, streaks and spans (four tools),
    /// milestones and single-game feats, awards, and teams (team /
    /// head-to-head). If a tool is added, a category or a sample belongs here
    /// with it — this list going stale is exactly what happened between
    /// 2026-07-13 and 2026-09-09, when the page still described three
    /// capabilities and the backend had grown to sixteen.
    ///
    /// ⚠️ EVERY QUESTION HERE WAS RUN AGAINST THE LIVE ENDPOINT and returned a
    /// real answer, 2026-09-09. A sample that declines teaches a reader the
    /// feature does not work, which is worse than showing no sample. Re-run
    /// them if the store or the prompt changes.
    ///
    /// Phrasings favour the shapes the parser handles most reliably — "How
    /// many X does <player> have?" and "What is <player>'s <rate>?" are the
    /// fast path's own templates, so they are both the best-served questions
    /// and the ones worth teaching.
    private struct ExampleGroup: Hashable {
        let title: String
        let questions: [String]
    }

    private let exampleGroups: [ExampleGroup] = [
        .init(title: "A player's numbers", questions: [
            "How many home runs does Aaron Judge have?",
            "What's Aaron Judge's batting average with runners in scoring position?",
        ]),
        .init(title: "Leaders and records", questions: [
            "Who has the most career grand slams?",
            "Who has the lowest career ERA?",
        ]),
        .init(title: "Player against player", questions: [
            "Who has more career home runs, Bonds or Aaron?",
            "Did Judge or Ohtani hit more home runs in 2024?",
        ]),
        .init(title: "Streaks and stretches", questions: [
            "Who has the longest hitting streak?",
            "Most home runs in any 30-game span?",
        ]),
        .init(title: "Milestones and feats", questions: [
            "When did Barry Bonds hit his 756th home run?",
            "Has anyone hit 4 home runs in a game?",
        ]),
        .init(title: "Awards", questions: [
            "How many Cy Youngs does Roger Clemens have?",
            "Who has the most MVPs?",
        ]),
        .init(title: "Teams", questions: [
            "How many World Series have the Yankees won?",
            "What's the Dodgers' record against the Giants?",
        ]),
    ]

    init(ask: AskSceneState) {
        self.ask = ask
        self.viewModel = ask.model
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                backgroundGradient.ignoresSafeArea()
                content
            }
            .navigationTitle("Ask")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Only once there's a conversation to clear, so the empty screen
                // is unchanged.
                if !viewModel.exchanges.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            inputFocused = false
                            path = NavigationPath()
                            viewModel.startOver()
                        } label: {
                            Label("New question", systemImage: "square.and.pencil")
                        }
                        .accessibilityIdentifier("ask.newQuestion")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: PlayerSearchResult.self) { player in
                PlayerProfileView(player: player)
            }
            .safeAreaInset(edge: .bottom) { inputBar }
        }
        .appearanceOverride()
        .onAppear(perform: restoreFromSceneStorage)
        .onChange(of: viewModel.draft) { _, draft in
            storedDraft = draft
            storedLaunch = AppLaunch.id
        }
    }

    /// Once per store: if this window's scene was rebuilt during this run, put its
    /// draft back. Never over a draft already being typed.
    private func restoreFromSceneStorage() {
        guard !ask.restoredFromScene else { return }
        ask.restoredFromScene = true
        if viewModel.draft.isEmpty,
           let draft = SceneRestoration.askDraft(stored: storedDraft, storedLaunch: storedLaunch,
                                                 currentLaunch: AppLaunch.id) {
            viewModel.draft = draft
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if viewModel.exchanges.isEmpty {
            emptyState
        } else {
            transcript
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(viewModel.exchanges) { exchange in
                        AskExchangeCard(
                            exchange: exchange,
                            onSelectCandidate: { candidate in
                                if let id = candidate.mlbam_id {
                                    viewModel.ask(exchange.question, playerId: id)
                                }
                            },
                            onSelectPlayer: { mlbamId in resolveAndPush(mlbamId) },
                            onRetry: { viewModel.retry(exchange.id) }
                        )
                        .id(exchange.id)
                    }
                }
                .padding(.horizontal)
                .padding(.top, 12)
                .padding(.bottom, 12)
                .readableContentWidth()
            }
            // Keep the newest exchange in view as it's added / resolves.
            .onChange(of: viewModel.exchanges.count) {
                if let last = viewModel.exchanges.last {
                    withAnimation(.easeOut) { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private var emptyState: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    // ⚠️ DECORATION ONLY, and it is dropped at the
                    // accessibility sizes. At AX5 the icon, a two-line title
                    // and one sentence fill the screen between them, so every
                    // sample — the entire point of this page — sits below the
                    // fold and the reader meets a wall of prose instead of a
                    // list of what they can ask. Nothing is lost by hiding a
                    // sparkle; a great deal is lost by hiding the samples.
                    if !typeSize.isAccessibilitySize {
                        Image(systemName: "sparkles")
                            .font(.largeTitle)
                            .foregroundStyle(.tint)
                    }
                    Text("Ask about baseball")
                        .font(.title2.weight(.bold))
                    // ⚠️ THE ERA CLAIM HAS TWO FLOORS, and the old copy gave
                    // only the later one — "from 1910 to today" — which is the
                    // play-by-play floor and false for season and career
                    // figures, which reach 1876. A reader told 1910 never asks
                    // about Cap Anson, so the sentence was suppressing
                    // questions the system answers correctly.
                    Text("Ask about a player, a team, or the record book.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 24)

                ForEach(exampleGroups, id: \.self) { group in
                  VStack(alignment: .leading, spacing: 10) {
                    Text(group.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(group.questions, id: \.self) { example in
                        Button {
                            inputFocused = false
                            viewModel.ask(example)
                        } label: {
                            HStack(spacing: 10) {
                                Text(example)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                Image(systemName: "arrow.up.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(Color(.secondarySystemBackground))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                  }
                }

                // ⚠️ BELOW THE SAMPLES, deliberately. This is reference —
                // which modifiers exist, how far back each store reaches —
                // and it was above them, where at the accessibility sizes it
                // filled the screen on its own and pushed every sample off.
                // The samples are what tell a reader what to ask; the floors
                // are a footnote they consult once. Ordering by that reading
                // helps every size, not only the large ones.
                Text("Narrow by season, opponent, handedness, count, or the postseason. Season and career figures from 1876; pitch-by-pitch situations from 1910. Each question is answered on its own.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
                // Questions go to an outside AI (Apple's guideline 5.1.2(i) asks apps to say so);
                // the policy says what is kept, and for how long.
                Text(Self.aiNotice)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .tint(.secondary)
            }
            .padding(.horizontal)
            .padding(.bottom, 12)
            .readableContentWidth()
        }
    }

    // MARK: - Input

    private var inputBar: some View {
        HStack(spacing: 10) {
            // Grows to five lines, so a long question can be read before it's sent.
            TextField("Ask a question…", text: $viewModel.draft, axis: .vertical)
                .lineLimit(1...5)
                .accessibilityIdentifier("ask.draft")
                .textFieldStyle(.plain)
                .submitLabel(.send)
                .focused($inputFocused)
                .onSubmit(viewModel.submitDraft)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(RoundedRectangle(cornerRadius: 22).fill(Color(.secondarySystemBackground)))
                // A field that grows takes Return as a new line; here Return sends.
                .onChange(of: viewModel.draft) { old, new in
                    guard new.count == old.count + 1, new.filter(\.isNewline).count == 1 else { return }
                    viewModel.draft = old
                    viewModel.submitDraft()
                }

            Button(action: viewModel.submitDraft) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
            }
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal)
        .readableContentWidth()   // the field and button; the bar still spans the window
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var canSend: Bool {
        !viewModel.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Navigation

    /// Resolve a leaderboard row's MLBAM id to a full profile record and push
    /// it. Silent no-op if the id doesn't resolve (rare — pre-integration
    /// players without a Lahman row).
    private func resolveAndPush(_ mlbamId: Int) {
        Task { @MainActor in
            if let player = try? await APIClient.shared.getPlayerByMlbId(mlbamId) {
                path.append(player)
            }
        }
    }

    private var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [Color(.systemGroupedBackground), Color(.systemBackground)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - Exchange card

/// One Q&A in the transcript. The question is a muted header at the top of
/// the card; the answer (or its loading / failure state) is the body. This
/// is the styling that makes the screen read as a log of independent lookups
/// rather than a conversation.
struct AskExchangeCard: View {
    let exchange: AskExchange
    let onSelectCandidate: (AskCandidate) -> Void
    let onSelectPlayer: (Int) -> Void
    var onRetry: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "questionmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(exchange.question)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            stateBody
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    @ViewBuilder
    private var stateBody: some View {
        switch exchange.state {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("Looking that up…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

        case .loaded(let response):
            AskAnswerView(
                response: response,
                onSelectCandidate: onSelectCandidate,
                onSelectPlayer: onSelectPlayer
            )

        case .failed(let message):
            // A genuine transport / quota failure — kept calm (secondary
            // text, a plain circle-i), not an alarming red banner.
            Label {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }
            Button("Try Again", action: onRetry)
                .buttonStyle(.bordered)
                .accessibilityIdentifier("ask.tryAgain")
        }
    }
}

// MARK: - Entry point

/// The Ask entry point: a navigation-bar button on Home and Scores, labelled
/// "Ask a question" for VoiceOver. Search has a card for it instead. It reads the window's store from the
/// environment, which both tab roots have (`ContentView` injects `SceneState`).
struct AskNavButton: View {
    @EnvironmentObject private var scene: SceneState

    var body: some View {
        Button { scene.ask.presented = true } label: {
            Image(systemName: "sparkles")
                .font(.body.weight(.semibold))
        }
        .accessibilityLabel("Ask a question")
    }
}
