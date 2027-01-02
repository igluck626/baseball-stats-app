//
//  PostseasonBracketView.swift
//  BaseballStats
//
//  Playoff History — a by-year postseason bracket, reached from Search →
//  Baseball History, or from a past year's standings. Phase 2a renders ONLY the modern (1995+) DS → LCS → WS
//  bracket; other eras show a graceful "coming soon" placeholder (the era
//  branch lives in `resolvePostseasonBracket`).
//
//  Reuses the Award Voting toolbar-year pattern: a `.menu` year Picker in the
//  nav bar drives an in-place re-fetch via `.task(id: selectedYear)`.
//

import Combine
import SwiftUI

@MainActor
final class PostseasonBracketViewModel: ObservableObject {
    enum AvailabilityState: Equatable {
        case loading
        case loaded
        case failed(String)
    }
    enum BracketState {
        case loading
        case loaded(PostseasonBracketLayout)
        case failed(String)
    }
    enum ChampionsState {
        case loading
        case loaded([WorldSeriesChampion])
        case failed(String)
    }
    /// Top-level toggle: a single year's bracket vs. the all-years champions list.
    enum Mode: String, CaseIterable, Identifiable {
        case bracket, list
        var id: String { rawValue }
        var label: String { self == .bracket ? "Bracket" : "List" }
    }

    @Published var mode: Mode = .list
    @Published var availabilityState: AvailabilityState = .loading
    @Published private(set) var years: [Int] = []
    @Published var selectedYear: Int = 0
    @Published var bracketState: BracketState = .loading
    @Published var championsState: ChampionsState = .loading

    private let api: APIClient

    /// The year asked for (from that year's standings): opens on its bracket.
    /// nil opens on the champions list, as from Search.
    private let openingYear: Int?

    init(openingYear: Int? = nil, api: APIClient = .shared) {
        self.openingYear = openingYear
        self.api = api
        if openingYear != nil { mode = .bracket }
    }

    /// The year to open on: the one asked for if it had a postseason, else the newest.
    static func firstYear(openingYear: Int?, years: [Int]) -> Int? {
        openingYear.flatMap { years.contains($0) ? $0 : nil } ?? years.first
    }

    /// Fetch all World Series champions once (List mode).
    func loadChampions() async {
        championsState = .loading
        do {
            let response = try await api.getPostseasonChampions()
            championsState = .loaded(response.champions)
        } catch {
            championsState = .failed(error.localizedDescription)
        }
    }

    /// Tap-through from the champions list: jump to that year's bracket.
    func showBracket(for year: Int) {
        selectedYear = year
        mode = .bracket
    }

    /// Load the year list once and pick the year to open on.
    func loadAvailable() async {
        availabilityState = .loading
        do {
            let response = try await api.getPostseasonAvailable()
            years = response.years
            guard let first = Self.firstYear(openingYear: openingYear, years: years) else {
                availabilityState = .failed("No postseason data is available.")
                return
            }
            selectedYear = first
            availabilityState = .loaded
        } catch {
            availabilityState = .failed(error.localizedDescription)
        }
    }

    /// Fetch + assemble the bracket for the selected year. Driven by
    /// `.task(id: selectedYear)`, so changing the year re-fetches in place and
    /// cancels any in-flight load.
    func loadBracket() async {
        guard selectedYear != 0 else { return }
        bracketState = .loading
        do {
            let response = try await api.getPostseason(year: selectedYear)
            guard !Task.isCancelled else { return }     // replaced by a newer load (see LeaderboardsViewModel.load)
            bracketState = .loaded(
                resolvePostseasonBracket(year: response.year, series: response.series)
            )
        } catch {
            guard !Task.isCancelled else { return }
            bracketState = .failed(error.localizedDescription)
        }
    }
}

/// Pushed to show Playoff History: `year`'s bracket, or the champions list when
/// nil. Codable so the path can be saved with the scene.
struct PostseasonBracketDestination: Hashable, Codable {
    var year: Int? = nil
}

struct PostseasonBracketView: View {
    @StateObject private var vm: PostseasonBracketViewModel

    /// The page's measured width: one page or two (`SideBySide`).
    @State private var width: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// The champions stay on the left and the chosen year's bracket is beside them. An
    /// upright iPad gives the bracket its whole width, which holds every round; an
    /// unfolded Duo keeps the list and opens on the World Series (Isaac, 2026-12-31).
    private var twoPanes: Bool {
        (!SideBySide.tabsFloat || width >= 1000) && SideBySide.twoPanes(width: width, regular: horizontalSizeClass == .regular && verticalSizeClass == .regular,
                            accessibilityText: typeSize.isAccessibilitySize)
    }

    init(openingYear: Int? = nil) {
        _vm = StateObject(wrappedValue: PostseasonBracketViewModel(openingYear: openingYear))
    }

    var body: some View {
        ZStack {
            backgroundGradient
            if width > 0 { content }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .navigationTitle("Playoff History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Year picker is only meaningful for a single-year bracket — it's
                // hidden in List mode, which spans every year. Beside the list it
                // reaches a year far down it, and 1892, which had no World Series.
                if twoPanes || vm.mode == .bracket, case .loaded = vm.availabilityState {
                    yearMenu
                }
            }
        }
        .task { if vm.years.isEmpty { await vm.loadAvailable() } }
        .task(id: vm.selectedYear) { await vm.loadBracket() }
        // Load the champions list lazily the first time List mode is shown.
        .task(id: twoPanes || vm.mode == .list) {
            if twoPanes || vm.mode == .list, case .loading = vm.championsState {
                await vm.loadChampions()
            }
        }
    }

    private var backgroundGradient: some View {
        LinearGradient(
            colors: [Color(.systemGray6), Color(.systemBackground)],
            startPoint: .top, endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    /// Toolbar year picker — `Picker(.menu).labelsHidden()`, identical to Award
    /// Voting / Leaderboards. Options are the available years, newest first.
    private var yearMenu: some View {
        Picker("Year", selection: $vm.selectedYear) {
            ForEach(vm.years, id: \.self) { year in
                Text(String(year)).tag(year)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
    }

    /// Bracket / List toggle — segmented, matching Leaderboards / Award Voting.
    private var modePicker: some View {
        Picker("View", selection: $vm.mode) {
            // List first (left) to match the default-on-open mode.
            ForEach([PostseasonBracketViewModel.Mode.list, .bracket]) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder
    private var content: some View {
        if twoPanes {
            HStack(spacing: 0) {
                championsArea.frame(width: SideBySide.championsWidth(window: width))
                bracketModeContent.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            onePage
        }
    }

    private var onePage: some View {
        VStack(spacing: 0) {
            modePicker
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)

            switch vm.mode {
            case .bracket: bracketModeContent
            case .list:    championsArea
            }
        }
    }

    /// Single-year bracket (gated on the year list having loaded).
    @ViewBuilder
    private var bracketModeContent: some View {
        switch vm.availabilityState {
        case .loading:
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't load playoffs", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await vm.loadAvailable() } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded:
            bracketArea
        }
    }

    /// All-years World Series champions list. Tapping a row jumps to that
    /// year's bracket (sets the year + flips the toggle back to Bracket).
    @ViewBuilder
    private var championsArea: some View {
        switch vm.championsState {
        case .loading:
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't load champions", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await vm.loadChampions() } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded(let champions):
            if champions.isEmpty {
                ContentUnavailableView {
                    Label("No champions", systemImage: "trophy")
                } description: {
                    Text("No World Series results are available.")
                }
            } else {
                ChampionsListView(champions: champions, highlighted: twoPanes ? vm.selectedYear : nil) { year in
                    vm.showBracket(for: year)
                }
            }
        }
    }

    @ViewBuilder
    private var bracketArea: some View {
        switch vm.bracketState {
        case .loading:
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't load bracket", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await vm.loadBracket() } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded(.bracket(let bracket)):
            // Modern (DS→LCS→WS) and LCS-era (LCS→WS) both render here; the
            // layout omits the columns a year doesn't have.
            ModernBracketView(bracket: bracket, besideList: twoPanes)
        case .loaded(.classic(let year, let series)):
            ClassicWorldSeriesView(year: year, series: series)
        case .loaded(.list(let year, let series)):
            PostseasonListView(year: year, series: series)
        }
    }
}

// MARK: - Modern bracket

// MARK: Bracket view

/// Playoff History's bracket: Lahman's finished series placed on the shared
/// `BracketTreeLayout`, at the history metrics. Winners are followed forward
/// to connect the rounds (DS → LCS → WS is always provable); a Wild Card box
/// is drawn beside the Division Series its winner reached, and only when that
/// winner is found — never fabricated.
private struct ModernBracketView: View {
    let bracket: ModernBracket
    /// Beside the champions: shrunk a little where that fits it all on, and where it
    /// doesn't, opened on the World Series with the first round off to the left.
    var besideList = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            largeText
        } else {
            BracketTreeCanvas(layout: Self.layout(bracket), fitsWidth: besideList, opensAtEnd: besideList) { item in
                SeriesBox(series: item.cell, isFinal: item.isFinal)
            }
        }
    }

    /// The boxes can't hold the accessibility sizes, so the rounds are listed
    /// down the page, the World Series first.
    private var largeText: some View {
        let b = bracket
        let rounds: [(name: String, series: [PostseasonSeries])] = [
            ("World Series", [b.worldSeries]), ("Championship Series", [b.alChampionship, b.nlChampionship]),
            ("Division Series", b.alDivision + b.nlDivision), ("Wild Card", b.alWildCard + b.nlWildCard),
        ].filter { !$0.1.isEmpty }
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(rounds, id: \.name) { round in
                    Text(round.name).font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(round.series) { SeriesBox(series: $0, isFinal: round.name == "World Series") }
                }
            }
            .padding(16)
        }
    }

    static func layout(_ b: ModernBracket) -> BracketTreeLayout<PostseasonSeries> {
        let hasWC = !(b.alWildCard.isEmpty && b.nlWildCard.isEmpty)
        let hasDS = !(b.alDivision.isEmpty && b.nlDivision.isEmpty)
        func half(_ division: [PostseasonSeries], _ wildCard: [PostseasonSeries],
                  _ championship: PostseasonSeries) -> BracketHalf<PostseasonSeries> {
            BracketHalf(
                division: division.map { ds in
                    (ds, wildCard.first { PostseasonAdvancement.connects($0, to: ds) })
                },
                championship: championship)
        }
        return .make(al: half(b.alDivision, b.alWildCard, b.alChampionship),
                     nl: half(b.nlDivision, b.nlWildCard, b.nlChampionship),
                     worldSeries: b.worldSeries, hasWC: hasWC, hasDS: hasDS,
                     metrics: .history, id: { $0.id })
    }
}

/// One series box: winner row (emphasized) over loser row (muted), each with a
/// team-color chip + conventional abbreviation + game count. The World Series
/// box gets a trophy badge and an accent border/tint as the bracket's climax.
private struct SeriesBox: View {
    let series: PostseasonSeries
    var isFinal: Bool = false
    @Environment(\.dynamicTypeSize) private var typeSize

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 5) {
            teamRow(code: series.winner, games: series.winnerGames, isWinner: true)
            Divider().opacity(0.4)
            teamRow(code: series.loser, games: series.loserGames, isWinner: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: typeSize.isAccessibilitySize ? nil : BracketMetrics.history.boxW)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(isFinal
                      ? AnyShapeStyle(Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10))
                      : AnyShapeStyle(Color(.secondarySystemGroupedBackground)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isFinal ? Color.accentColor.opacity(0.85) : Color(.separator).opacity(0.6),
                    lineWidth: isFinal ? 2 : 1
                )
        )
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }

    private func teamRow(code: String, games: Int, isWinner: Bool) -> some View {
        HStack(spacing: 6) {
            TeamColorSwatch(code: code, height: 18)
            Text(teamAbbreviation(for: code))
                .font(.subheadline.weight(isWinner ? .bold : .regular))
                .foregroundStyle(isWinner ? .primary : .secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text("\(games)")
                .font(.subheadline.weight(isWinner ? .bold : .regular))
                .monospacedDigit()
                .foregroundStyle(isWinner ? .primary : .secondary)
        }
    }

}

// MARK: - Classic (pre-1969) single World Series

/// Pre-1969: only a World Series existed, so there's no tree — just one
/// prominent WS box (same emphasized styling as the bracket final), centered,
/// under a "{year} World Series" header.
private struct ClassicWorldSeriesView: View {
    let year: Int
    let series: PostseasonSeries

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                Image(systemName: "trophy.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text("\(String(year)) World Series")
                    .font(.headline)
            }
            SeriesBox(series: series, isFinal: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

// MARK: - List fallback (legacy / odd structures)

/// Years whose structure doesn't fit a bracket tree (1981 split season, pre-1900
/// formats, unmapped round codes): a clean round-by-round vertical list, earliest
/// round first and the World Series last.
private struct PostseasonListView: View {
    let year: Int
    let series: [PostseasonSeries]

    var body: some View {
        if series.isEmpty {
            ContentUnavailableView {
                Label("No postseason", systemImage: "calendar.badge.exclamationmark")
            } description: {
                Text("No postseason series recorded for \(String(year)).")
            }
        } else {
            List {
                Section("\(String(year)) Postseason") {
                    ForEach(series) { PostseasonListRow(series: $0) }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
    }
}

/// One list row: round label, then the matchup (winner emphasized, loser muted)
/// with team-color chips, conventional abbreviations, and the series score.
private struct PostseasonListRow: View {
    let series: PostseasonSeries
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(series.round)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            // Side by side where they fit, else one over the other.
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                teamLabel(code: series.winner, games: series.winnerGames, isWinner: true)
                Text("def.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                teamLabel(code: series.loser, games: series.loserGames, isWinner: false)
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 4)
    }

    private func teamLabel(code: String, games: Int, isWinner: Bool) -> some View {
        HStack(spacing: 5) {
            TeamColorSwatch(code: code, height: 16)
            Text(teamAbbreviation(for: code))
                .font(.subheadline.weight(isWinner ? .bold : .regular))
                .foregroundStyle(isWinner ? .primary : .secondary)
            Text("\(games)")
                .font(.subheadline.weight(isWinner ? .bold : .regular))
                .monospacedDigit()
                .foregroundStyle(isWinner ? .primary : .secondary)
        }
    }

}

// MARK: - Champions list (List mode)

/// All-years World Series champions, newest first. Each row taps through to
/// that year's bracket via `onSelect`.
private struct ChampionsListView: View {
    let champions: [WorldSeriesChampion]
    /// The year whose bracket is beside the list, or nil on one page.
    let highlighted: Int?
    let onSelect: (Int) -> Void

    var body: some View {
        List(champions) { champ in
            Button { onSelect(champ.year) } label: {
                ChampionRow(champion: champ, showsChevron: highlighted == nil)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(champ.year == highlighted ? .isSelected : [])
            .listRowBackground(highlighted == nil ? nil : SideBySideRowBackground(highlighted: champ.year == highlighted))
            .listRowSeparatorTint(Color(.systemGray4))
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, highlighted == nil ? nil : 4, for: .scrollContent)
        .readableListWidth(narrowMargin: highlighted == nil ? nil : 16)
    }
}

/// "2024 · [chip] LAD def. [chip] NYY · 4–1" — champion bold, runner-up muted.
private struct ChampionRow: View {
    let champion: WorldSeriesChampion
    var showsChevron = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(champion.year)).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Text("\(teamAbbreviation(for: champion.winner))").font(.subheadline.weight(.bold))
                    + Text(" def. \(teamAbbreviation(for: champion.loser))").font(.subheadline).foregroundStyle(.secondary)
                Text("\(champion.winnerGames)–\(champion.loserGames)").font(.subheadline.weight(.semibold))
            }
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        } else {
            oneLine
        }
    }

    private var oneLine: some View {
        HStack(spacing: 10) {
            Text(String(champion.year))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)

            teamLabel(code: champion.winner, isWinner: true)
            Text("def.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            teamLabel(code: champion.loser, isWinner: false)

            Spacer(minLength: 4)

            Text("\(champion.winnerGames)–\(champion.loserGames)")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func teamLabel(code: String, isWinner: Bool) -> some View {
        HStack(spacing: 5) {
            TeamColorSwatch(code: code, height: 16)
            Text(teamAbbreviation(for: code))
                .font(.subheadline.weight(isWinner ? .bold : .regular))
                .foregroundStyle(isWinner ? .primary : .secondary)
                .lineLimit(1)
        }
    }

}

#Preview {
    NavigationStack {
        PostseasonBracketView()
    }
}
