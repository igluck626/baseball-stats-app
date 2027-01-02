//
//  StandingsView.swift
//  BaseballStats
//
//  Standings tab — year picker + AL / NL / WC segmented control + the
//  division cards (E, C, W) for the league tabs or a single wildcard
//  card for WC. An iPad or an unfolded Duo shows the AL and the NL side by
//  side, so its control only picks divisions or wild card. Each team row carries the live MLB Stats API fields
//  (streak, L10, home/away, run differential, clinch indicators, magic
//  number) inside a horizontally scrolling tail beyond the fixed
//  Team / W / L columns.
//

import SwiftUI

/// Recomputed standings columns for a team when today's not-yet-
/// official results shift the table — GB / WCGB / PCT plus STRK,
/// home/away splits, and run totals. Matches
/// `TodayRecordAdjustments.recalculateGB`'s value shape (keyed by
/// Lahman team_id). A typealias keeps the 10-field tuple from being
/// re-spelled at every call site.
typealias AdjustedStandingColumns = (
    gb: String, wcgb: String, pct: Double?, strk: String?,
    homeW: Int?, homeL: Int?, awayW: Int?, awayL: Int?,
    runsScored: Int?, runsAllowed: Int?
)

struct StandingsView: View {
    /// This window's Standings stack (see `SceneState`). Nothing on this screen
    /// pushes onto it yet — the bracket's box scores open in the series sheet,
    /// on that sheet's own stack — but it registers the same destinations as
    /// every other tab, so a push from here works and is kept across a resize.
    /// The league and mode pickers live there too (in memory), so they survive a
    /// resize.
    @ObservedObject var stack: StandingsSceneState
    @StateObject private var viewModel = StandingsViewModel()
    /// Injected at the root (see `ContentView`). Needed only for the visibility
    /// gate on `periodicRefresh` — the same signal the live loops use, so
    /// refreshing and polling stop together when the app backgrounds.
    @EnvironmentObject private var navigation: AppNavigation
    /// Forwarded to the bracket's series sheet for its box scores.
    @EnvironmentObject private var liveStore: LiveGameStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The postseason bracket and when the tab opens on it (`standingsDefault`).
    @StateObject private var bracketVM = LiveBracketViewModel()
    /// This view's bracket view model has resolved its season (see
    /// `applyDefaultViewIfNeeded`).
    @State private var didResolveBracket = false
    /// Set while this window's first open decides between the bracket and the
    /// standings — see `awaitingDefault`.
    @State private var holdingForDefault = false
    /// The bracket slot whose games sheet is showing.
    @State private var selectedSlot: BracketSlot?

    /// Bracket or standings — offered only while `standingsDefault` says the
    /// bracket is the default, i.e. from the first pitch of a postseason
    /// until the next Opening Day.
    enum Mode: String, CaseIterable, Identifiable {
        case bracket, standings
        var id: String { rawValue }
        var label: String { self == .bracket ? "Bracket" : "Standings" }
    }

    /// Tab selection: AL division view, NL division view, or the
    /// Wildcard race across both leagues.
    enum TabSelection: String, CaseIterable, Identifiable {
        case al = "AL"
        case nl = "NL"
        case wc = "WC"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .al: return "AL"
            case .nl: return "NL"
            case .wc: return "Wild Card"
            }
        }
    }

    /// Display order for divisions. Lahman uses single-letter codes.
    private static let divisionOrder = ["E", "C", "W"]
    private static let divisionName: [String: String] = [
        "E": "East", "C": "Central", "W": "West",
    ]

    var body: some View {
        NavigationStack(path: $stack.path) {
            ZStack {
                backgroundGradient
                VStack(spacing: 0) {
                    if awaitingDefault {
                        ProgressView()
                            .controlSize(.large)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        if bracketVM.season != nil {
                            modePicker
                        }
                        if stack.mode == .bracket {
                            // An iPad's tabs take the title's place.
                            if SideBySide.tabsFloat, horizontalSizeClass == .regular, let season = bracketVM.season {
                                Text(Self.title(mode: .bracket, bracketSeason: season))
                                    .font(.headline)
                                    .accessibilityAddTraits(.isHeader)
                                    .padding(.top, 12)
                            }
                            bracketContent
                        } else {
                            content
                        }
                    }
                }
            }
            .navigationTitle(Self.title(mode: stack.mode, bracketSeason: awaitingDefault ? nil : bracketVM.season))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // The bracket is one season's; the year picker belongs to
                    // the standings.
                    // ...and nothing while the first open decides which shows.
                    if stack.mode == .standings && !awaitingDefault { yearMenu }
                }
            }
            .stackDestinations(BoxScoreContext(
                path: $stack.path,
                owningTab: .standings,
                navigation: navigation,
                liveStore: liveStore,
            ))
            .sheet(item: $selectedSlot) { slot in
                SeriesGamesSheet(slot: slot, navigation: navigation, liveStore: liveStore)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stack.width = $0 }
        // The window keeps this path across a resize or a fold (see SceneState).
        .scenePathPersistence(stack, key: "standings")
        .task {
            if !didResolveBracket {
                bracketVM.prefetchCurrent(currentYear: StandingsViewModel.currentYear)
            }
            await viewModel.loadStandings()
            applyFavoriteLeagueIfNeeded()
            await applyDefaultViewIfNeeded()
        }
        // Second adopter of the shared mechanism (after Scores and Home). This
        // screen had the same defect and no repair path at all: records change
        // with every game that ends, and a Standings tab left open showed the
        // table it fetched on appear until the app was relaunched.
        //
        // COST, before shortening this interval: every tick here is a REAL
        // request. The Scores tab shares the same cadence but is cushioned —
        // `BallDontLieClient.getGames` caches for 30s, so a fast switch away and
        // back costs nothing. Nothing cushions this one: `loadStandings` calls
        // `APIClient.getStandings`, and `APIClient` holds no cache of any kind,
        // so 90s means ~40 requests an hour to our own service for as long as
        // the tab is open. Cheap — it is our backend, not a metered third party
        // — but not free, and it scales linearly if this number comes down.
        // (`BallDontLieClient.getStandings` does cache, at ttl 300, but this
        // screen never calls it; do not read that TTL as protection here.)
        .periodicRefresh(
            every: RefreshCadence.slate,
            isActive: navigation.shouldPoll(on: .standings),
        ) {
            await viewModel.loadStandings(quiet: true)
            if stack.mode == .bracket { await bracketVM.load(quiet: true) }
        }
        .onChange(of: viewModel.selectedYear) { _, _ in
            Task { await viewModel.loadStandings() }
        }
        // The Scores tab posts this when a game it's watching
        // flips Live → Final; re-fetch the current-year slate so
        // W/L columns and division standings reflect the result
        // the moment the user switches over.
        .onReceive(NotificationCenter.default.publisher(for: .standingsShouldRefresh)) { _ in
            Task { await viewModel.loadStandings() }
        }
    }

    /// The bracket has no year menu, so its title says which postseason it is.
    static func title(mode: Mode, bracketSeason: Int?) -> String {
        guard mode == .bracket, let bracketSeason else { return "Standings" }
        return "\(String(bracketSeason)) Postseason"
    }

    // MARK: - Chrome

    private var backgroundGradient: some View {
        LinearGradient(
            colors: [Color(.systemGray6), Color(.systemBackground)],
            startPoint: .top, endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    private var yearMenu: some View {
        // Floor at 1871 — Lahman's first season (National Association,
        // 9 teams). Seasons before 1969 have no divisions and show one
        // table per league (`leagueTables`).
        let years = Array((1871...StandingsViewModel.currentYear).reversed())
        return Picker("Year", selection: $viewModel.selectedYear) {
            ForEach(years, id: \.self) { year in
                Text(String(year)).tag(year)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
    }

    // MARK: - Bracket

    /// One-time: open on the bracket when `standingsDefault` says so. Runs
    /// after the first standings load, whose current-year games-played signal
    /// is one of the rule's inputs; a later toggle by hand is never undone.
    ///
    /// Two guards, because the two halves live in different places. The bracket
    /// view model is this VIEW's, so a view rebuilt by a resize must resolve it
    /// again or the bracket comes back empty; the mode is the WINDOW's, so the
    /// default is applied once per window and never over the user's choice.
    /// Both flags are set before the await, so a re-run during it does nothing.
    private func applyDefaultViewIfNeeded() async {
        let applyMode = !stack.didApplyDefaultMode
        if applyMode { holdingForDefault = true }
        defer { holdingForDefault = false }
        stack.didApplyDefaultMode = true
        if !didResolveBracket {
            didResolveBracket = true
            await bracketVM.resolveDefault(currentYear: StandingsViewModel.currentYear,
                                           currentYearGamesPlayed: viewModel.currentYearGamesPlayed)
        }
        if applyMode, bracketVM.season != nil { stack.mode = .bracket }
    }

    /// The window's first open shows a spinner until the default is decided,
    /// rather than the standings for the moment before it switches to the
    /// bracket (seen on 1.1 (19), 2026-10-27). Only the first: once applied,
    /// the mode is the user's, and a rebuilt view shows it straight away.
    private var awaitingDefault: Bool {
        !stack.didApplyDefaultMode || holdingForDefault
    }

    private var modePicker: some View {
        Picker("View", selection: $stack.mode) {
            ForEach(Mode.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var bracketContent: some View {
        switch bracketVM.state {
        case .idle, .loading:
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn't load the bracket", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { Task { await bracketVM.load(quiet: false) } }
                    .buttonStyle(.borderedProminent)
            }
        case .loaded(let bracket):
            LiveBracketView(bracket: bracket) { selectedSlot = $0 }
                .refreshable { await Task { await bracketVM.load(quiet: true) }.value }
        }
    }

    // MARK: - Favorite team

    /// One-time jump to the favorite team's league on first appearance.
    /// Runs after the initial standings load (league is read off the
    /// loaded rows). Guarded by `didApplyFavoriteLeague` so a later
    /// re-load never clobbers a tab the user has since chosen by hand.
    private func applyFavoriteLeagueIfNeeded() {
        guard !stack.didApplyFavoriteLeague else { return }
        stack.didApplyFavoriteLeague = true
        guard viewModel.favoriteLeagueDivision != nil else { return }
        stack.league = favoriteLeague
    }

    private var favoriteLeague: TabSelection { viewModel.favoriteLeagueDivision?.league == "NL" ? .nl : .al }

    /// The division to float to the top of a league's table: the favorite team's,
    /// or nil when the favorite isn't in that league. Side by side it floats in
    /// both, so East still sits beside East.
    private func favoriteDivision(inLeague league: String) -> String? {
        guard let fav = viewModel.favoriteLeagueDivision, twoLeagues || fav.league == league else { return nil }
        return fav.division
    }

    /// The AL beside the NL (see `SideBySide`).
    private var twoLeagues: Bool {
        SideBySide.twoPanes(width: stack.width,
                            regular: horizontalSizeClass == .regular && verticalSizeClass == .regular,
                            accessibilityText: typeSize.isAccessibilitySize)
    }

    /// Two tables in one row, or one above the other.
    private func pair<Content: View>(@ViewBuilder _ tables: () -> Content) -> some View {
        let layout = twoLeagues ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) : AnyLayout(VStackLayout(spacing: 16))
        return layout { tables() }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoading && viewModel.isEmpty {
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = viewModel.error, viewModel.isEmpty {
            errorState(error)
        } else if viewModel.isEmpty {
            emptyState
        } else {
            standingsScroll
        }
    }

    private var standingsScroll: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Two short tables need no picker, and some years had three leagues.
                if viewModel.leagueTables.isEmpty { tabPicker.frame(maxWidth: twoLeagues ? 400 : nil) }
                if viewModel.showsBracketLink { bracketLink }
                Group {
                    if !viewModel.leagueTables.isEmpty {
                        let tables = viewModel.leagueTables
                        ForEach(Array(stride(from: 0, to: tables.count, by: 2)), id: \.self) { i in
                            pair {
                                ForEach(tables[i..<min(i + 2, tables.count)]) { seasonTable($0, paired: twoLeagues && tables.count > 1) }
                                // A third league keeps its half rather than the whole width.
                                if twoLeagues, tables.count > 1, i + 1 == tables.count {
                                    Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                                }
                            }
                        }
                    } else if stack.league == .wc {
                        wildcardContent
                    } else if twoLeagues {
                        pair {
                            leagueTable("AL")
                            leagueTable("NL")
                        }
                    } else {
                        leagueTable(stack.league.rawValue)
                    }
                }
                if let legend = standingsLegendText(shownTeams, divisionTables: stack.league != .wc) {
                    legend
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("standings.legend")
                }
                if let footer = updatedFooter {
                    Text(footer)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                if !viewModel.todayAdjustments.isEmpty {
                    Text("† Includes results not yet reflected in official standings")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 8)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .refreshable { await viewModel.refresh() }
    }

    private func leagueTable(_ league: String) -> some View {
        let isAL = league == "AL"
        return LeagueTable(
            buckets: isAL ? viewModel.alStandings : viewModel.nlStandings,
            leagueLabel: league,
            isHistorical: isHistoricalView,
            adjustments: viewModel.todayAdjustments,
            adjustedGB: viewModel.adjustedGB,
            recentForm: viewModel.recentForm,
            wildcardContenders: isAL ? viewModel.alWildcard : viewModel.nlWildcard,
            playoffTeams: StandingsViewModel.playoffTeams(
                isAL ? viewModel.alStandings : viewModel.nlStandings,
                contenders: isAL ? viewModel.alWildcard : viewModel.nlWildcard,
                year: viewModel.selectedYear, postseasonTeams: viewModel.postseasonTeams),
            favoriteCode: viewModel.favoriteLahmanCode,
            favoriteDivision: favoriteDivision(inLeague: league),
            paired: twoLeagues
        )
    }

    /// A season before divisions: a league's teams in one table.
    private func seasonTable(_ table: StandingsViewModel.LeagueStandings, paired: Bool) -> some View {
        LeagueTable(
            buckets: [LeagueTable.wholeLeague: table.teams],
            leagueLabel: table.name,
            isHistorical: true,
            adjustments: [:],
            adjustedGB: [:],
            wildcardContenders: [],
            favoriteCode: viewModel.favoriteLahmanCode,
            paired: paired
        )
    }

    /// True when the loaded standings carry none of the live-only
    /// fields (L10 / STRK / Home / Away). Historical seasons come
    /// from Lahman, which doesn't ship those columns — only the
    /// nightly MLB Stats API pull populates them, and only for the
    /// current season. When historical, the four columns collapse
    /// out of the table entirely rather than rendering a row of
    /// em-dashes.
    ///
    /// Probe any team — current-season responses populate the four
    /// fields on every team uniformly, and historical responses
    /// leave them null on every team. The first team we can grab
    /// across the league buckets answers the question for the
    /// whole view.
    private var isHistoricalView: Bool {
        let probe = viewModel.leagueTables.first?.teams.first
                 ?? viewModel.alStandings.values.first?.first
                 ?? viewModel.nlStandings.values.first?.first
                 ?? viewModel.alWildcard.first
                 ?? viewModel.nlWildcard.first
        guard let team = probe else { return false }
        return team.last_ten_w == nil
            && team.home_w == nil
            && team.away_w == nil
    }

    /// A past year's bracket, which Playoff History (under Search) also shows.
    private var bracketLink: some View {
        Button {
            stack.path.append(PostseasonBracketDestination(year: viewModel.selectedYear))
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "trophy.fill")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("\(String(viewModel.selectedYear)) Postseason")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
                .shadow(color: .black.opacity(0.08), radius: 8, y: 3))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("standings.bracketLink")
    }

    private var tabPicker: some View {
        // Wild-card tab hidden in two cases:
        //   • Pre-1994 — the wild-card era hadn't started.
        //   • Modern years where neither league has any WC data
        //     (e.g. early-season cold-start before standings load).
        let hasWildcardData = !viewModel.alWildcard.isEmpty || !viewModel.nlWildcard.isEmpty
        let showWildcard = viewModel.selectedYear >= StandingsViewModel.firstWildcardYear
            && hasWildcardData
        return Group {
            if !twoLeagues {
                Picker("Tab", selection: $stack.league) {
                    ForEach(showWildcard ? TabSelection.allCases : [.al, .nl]) { Text($0.label).tag($0) }
                }
            } else if showWildcard {
                // Both leagues are on screen; "Divisions" comes back to the league
                // one page would show.
                Picker("Tab", selection: Binding(get: { stack.league == .wc },
                                                 set: { stack.league = $0 ? .wc : favoriteLeague })) {
                    Text("Divisions").tag(false)
                    Text(TabSelection.wc.label).tag(true)
                }
            }
        }
        .pickerStyle(.segmented)
        .onChange(of: showWildcard) { _, show in
            // If the user was on the WC tab and we just dropped it
            // (e.g. they swiped the year picker into the 1980s),
            // bounce back to AL so the picker selection stays valid.
            if !show && stack.league == .wc { stack.league = .al }
        }
    }

    private func holders(_ contenders: [TeamStanding]) -> Set<String> {
        StandingsViewModel.wildcardHolders(contenders, year: viewModel.selectedYear,
                                           postseasonTeams: viewModel.postseasonTeams)
    }

    @ViewBuilder
    private var wildcardContent: some View {
        pair {
            if !viewModel.alWildcard.isEmpty {
                DivisionCard(
                    title: "AL Wild Card",
                    teams: viewModel.alWildcard,
                    holders: holders(viewModel.alWildcard),
                    divisionLeaders: isHistoricalView ? viewModel.alStandings.compactMapValues(\.first) : [:],
                    isHistorical: isHistoricalView,
                    adjustments: viewModel.todayAdjustments,
                    adjustedGB: viewModel.adjustedGB,
                    recentForm: viewModel.recentForm,
                    wildcardContenders: viewModel.alWildcard,
                    favoriteCode: viewModel.favoriteLahmanCode,
                    paired: twoLeagues
                )
            }
            if !viewModel.nlWildcard.isEmpty {
                DivisionCard(
                    title: "NL Wild Card",
                    teams: viewModel.nlWildcard,
                    holders: holders(viewModel.nlWildcard),
                    divisionLeaders: isHistoricalView ? viewModel.nlStandings.compactMapValues(\.first) : [:],
                    isHistorical: isHistoricalView,
                    adjustments: viewModel.todayAdjustments,
                    adjustedGB: viewModel.adjustedGB,
                    recentForm: viewModel.recentForm,
                    wildcardContenders: viewModel.nlWildcard,
                    favoriteCode: viewModel.favoriteLahmanCode,
                    paired: twoLeagues
                )
            }
        }
    }

    /// The teams the picked table shows (AL / NL divisions, or both wild-card
    /// races) — what the legend under it explains.
    private var shownTeams: [TeamStanding] {
        if !viewModel.leagueTables.isEmpty { return viewModel.leagueTables.flatMap(\.teams) }
        if twoLeagues, stack.league != .wc {
            return (Array(viewModel.alStandings.values) + Array(viewModel.nlStandings.values)).flatMap { $0 }
        }
        switch stack.league {
        case .al: return viewModel.alStandings.values.flatMap { $0 }
        case .nl: return viewModel.nlStandings.values.flatMap { $0 }
        case .wc: return viewModel.alWildcard + viewModel.nlWildcard
        }
    }

    /// "Updated May 4, 2026" derived from the response's last_updated.
    /// Falls back to nil for older years where the backend doesn't have
    /// a timestamp (Lahman-only data).
    private var updatedFooter: String? {
        guard let iso = viewModel.lastUpdated,
              let date = Self.parseISO(iso) else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMMM d, yyyy"
        return "Updated " + formatter.string(from: date)
    }

    private static func parseISO(_ iso: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: iso) { return date }
        return ISO8601DateFormatter().date(from: iso)
    }

    // MARK: - Error / empty

    private func errorState(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't load standings", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await viewModel.loadStandings() } }
                .buttonStyle(.borderedProminent)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No standings", systemImage: "list.bullet.rectangle")
        } description: {
            Text("No team data found for \(String(viewModel.selectedYear)).")
        }
    }
}

// MARK: - Division card

/// One DivisionCard renders one card's worth of standings as a frozen
/// team-identity column on the left plus a horizontally scrolling stat
/// pane on the right. Used by the Wild Card tab, which renders one card
/// per league (AL Wild Card / NL Wild Card) without the AL/NL three-
/// division grouping. Mirrors `LeagueTable`'s frozen-pane pattern so
/// both tabs read consistently — the team name stays put while the
/// stat columns can be swiped to reveal WCGB / L10 / STRK / HOME /
/// AWAY / RDIFF on narrower screens.
private struct DivisionCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0
    /// Fills a wide window (`StandingsStretch`); 1 on a phone.
    private var stretch: CGFloat {
        StandingsStretch.factor(available: width, natural: StandingsLayout.natural(isHistorical: isHistorical), paired: paired)
    }
    private var columns: StandingsColumns { StandingsColumns(stretch: stretch, paired: paired) }

    let title: String
    let teams: [TeamStanding]
    /// The clubs that hold (or held) a wild card; their rows are tinted.
    let holders: Set<String>
    /// A past season's division leaders by division code, to work out GB from;
    /// empty for the current season, whose rows carry GB already.
    let divisionLeaders: [String: TeamStanding]
    /// When true, drop the WCGB / L10 / STRK / HOME / AWAY columns —
    /// they're always null for pre-current-season rows (Lahman-
    /// loaded), so rendering em-dashes adds visual noise without
    /// information.
    let isHistorical: Bool
    /// Today's not-yet-official W/L bumps keyed by BDL team id.
    let adjustments: [Int: (wDelta: Int, lDelta: Int)]
    /// Recomputed columns keyed by Lahman team_id (empty → use base).
    let adjustedGB: [String: AdjustedStandingColumns]
    /// Live game-feed form, for the L10 column. Read at the cell rather than
    /// threaded through `recalculateGB` — see `lastTen(for:)`.
    var recentForm: RecentForm? = nil
    /// This league's non-division-leaders sorted best→worst — the
    /// ranking the WCGB reformatter anchors on.
    let wildcardContenders: [TeamStanding]
    /// Lahman code of the user's favorite team — flags its row with a
    /// star. nil when no favorite is set.
    var favoriteCode: String? = nil
    /// The other league's card is beside this one.
    var paired = false

    /// Resolve a row's adjustment by bridging its Lahman team code to a
    /// BDL id (TeamStanding carries no BDL id directly).
    private func adjustment(for team: TeamStanding) -> (wDelta: Int, lDelta: Int)? {
        guard let code = team.team_id, let bdlId = lahmanToBDLTeamId[code] else { return nil }
        return adjustments[bdlId]
    }

    private func gbOverride(for team: TeamStanding) -> AdjustedStandingColumns? {
        team.team_id.flatMap { adjustedGB[$0] }
    }

    /// L10 counted from the live game feed, when it is available.
    ///
    /// ⚠️ READ HERE RATHER THAN THREADED THROUGH `recalculateGB`. That
    /// function's return tuple is already ten fields wide and every addition
    /// has to be carried by both call sites and destructured at the cell;
    /// rank avoided it by being restamped from position, and L10 avoids it by
    /// being a straight lookup that needs no adjusted record to compute. The
    /// feed already counted it — this is wiring, not derivation.
    private func lastTen(for team: TeamStanding) -> RecentForm.Team? {
        guard let code = team.team_id,
              let bdlId = lahmanToBDLTeamId[code] else { return nil }
        return recentForm?.teams[String(bdlId)]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if typeSize.isAccessibilitySize {
                LargeTextStatTable(rows: teams.enumerated().map { i, team in
                    largeStandingsRow(i, statsRow(team), isFavorite: team.team_id != nil && team.team_id == favoriteCode,
                                      highlight: team.team_id.map(holders.contains) == true ? .green : nil)
                })
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            } else {
            HStack(spacing: 0) {
                frozenPane
                    .frame(width: StandingsLayout.identityWidth * stretch)
                    .background(.ultraThinMaterial)
                    .shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0)
                    .zIndex(1)

                ScrollView(.horizontal, showsIndicators: false) {
                    scrollablePane
                }
                .accessibilityHidden(true)      // read with each club
            }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// Green for a club in the playoffs through the wild card.
    private func rowBackground(_ team: TeamStanding) -> Color {
        team.team_id.map(holders.contains) == true ? Color.green.opacity(0.12) : .clear
    }

    private func statsRow(_ team: TeamStanding) -> ScrollableStatsRow {
        // GB here is games back from the team's DIVISION leader
        // (the raw backend `games_back`), not from the top of
        // this wildcard list — so leadership is the backend's
        // rank (1 = division leader), never list position, and
        // there is no first-row "—". Rank-1 teams don't appear
        // in wildcard lists, so the check is effectively always
        // false. `leader` is that division's leader in a past season,
        // whose rows don't carry GB, and nil in the current one.
        ScrollableStatsRow(
            columns: columns,
            team: team,
            leader: team.division.flatMap { divisionLeaders[$0] },
            isLeader: team.rank == 1,
            isHistorical: isHistorical,
            adjustment: adjustment(for: team),
            gbOverride: gbOverride(for: team),
            lastTenOverride: lastTen(for: team),
            wildcardContenders: wildcardContenders
        )
    }

    private var frozenPane: some View {
        VStack(spacing: 0) {
            FrozenIdentityHeader().accessibilityHidden(true)
            Divider().opacity(0.4)
            ForEach(Array(teams.enumerated()), id: \.offset) { index, team in
                FrozenIdentityCell(
                    team: team,
                    isLeader: team.rank == 1,
                    isFavorite: team.team_id != nil && team.team_id == favoriteCode,
                    spokenStats: statsRow(team).spoken,
                    holdsWildCard: team.team_id.map(holders.contains) == true
                )
                    .background(rowBackground(team))
                if index != teams.indices.last {
                    Divider().opacity(0.4)
                }
            }
        }
    }

    private var scrollablePane: some View {
        VStack(spacing: 0) {
            ScrollableStatsHeader(columns: columns, isHistorical: isHistorical)
            Divider().opacity(0.4)
            ForEach(Array(teams.enumerated()), id: \.offset) { index, team in
                statsRow(team)
                .background(rowBackground(team))
                if index != teams.indices.last {
                    Divider().opacity(0.4)
                }
            }
        }
    }
}

/// Column widths + row heights for the unified standings table.
/// Identity column holds logo + 3-letter abbreviation + optional
/// clinch badge + optional magic-number pill. Stat columns stay
/// tight so the historical 5-column layout fits a single screen
/// without scrolling; the modern 10-column layout overflows and
/// pulls in via horizontal swipe.
private enum StandingsLayout {
    static let identityWidth:     CGFloat = 130
    // `logoSize` (22) lived here for the club logo, then its replacement
    // badge. The swatch is a bar, not a disc, and takes its height from the
    // line it leads, so there is nothing left for the constant to set.
    static let cell:              CGFloat = 38   // W, L
    static let pct:               CGFloat = 46   // ".571"
    static let gb:                CGFloat = 46   // "12.5"
    static let record:            CGFloat = 50   // "54-27"
    static let streak:            CGFloat = 40   // "W4"
    static let diff:              CGFloat = 48   // "+125"
    static let rowHeight:         CGFloat = 40
    static let headerHeight:      CGFloat = 28
    /// Height of the "AL East" / "AL Central" / "AL West" section
    /// label between groups of teams. The frozen pane renders the
    /// label and the scrollable pane renders a same-height empty
    /// spacer so the row alignment stays intact across the
    /// frozen/scrolling boundary.
    static let sectionLabelHeight: CGFloat = 26
    /// Vertical breathing room above each subsequent division
    /// header — clear space, then the 2pt separator line, then the
    /// label. Both panes render the same break sequence so the
    /// separator stretches as one continuous line across the
    /// column boundary.
    static let divisionGapHeight: CGFloat = 14
    static let divisionRuleHeight: CGFloat = 2
    static let trailing: CGFloat = StandingsStretch.trailing

    /// The whole table at its own widths: the team column and every stat column.
    static func natural(isHistorical: Bool) -> CGFloat {
        let live = isHistorical ? 0 : gb + 3 * record + streak
        return identityWidth + 2 * cell + pct + gb + live + diff + trailing
    }
}

/// A table's stat-column widths: `StandingsLayout`'s, times `stretch`.
private struct StandingsColumns {
    let stretch: CGFloat
    /// Side by side the last columns sit close, so the home and away records take
    /// a little from the numbers that have room. The total stays within a point.
    let paired: Bool

    func width(_ stat: String) -> CGFloat { natural(stat) * stretch }

    private func natural(_ stat: String) -> CGFloat {
        switch stat {
        case "W", "L":  return StandingsLayout.cell - (paired ? 2 : 0)
        case "PCT":     return StandingsLayout.pct - (paired ? 3 : 0)
        case "GB":      return StandingsLayout.gb - (paired ? 5 : 0)
        case "WCGB":    return StandingsLayout.gb - (paired ? 1 : 0)
        case "STRK":    return StandingsLayout.streak
        case "RDIFF":   return StandingsLayout.diff
        case "L10":     return StandingsLayout.record - (paired ? 1 : 0)
        default:        return StandingsLayout.record + (paired ? 7 : 0)     // HOME, AWAY
        }
    }
}

/// How much a standings table widens to fill its card. By the card's measured
/// width only: a phone held upright keeps the widths above and scrolls.
enum StandingsStretch {
    static let from: CGFloat = 600

    /// One of two tables side by side fills its half from any width, and gives up
    /// to 8%: all ten columns then fit an iPad 11 on its side (581pt a table, 596
    /// wanted), and the team through STRK an upright one (393pt) or a Duo.
    static let tightest: CGFloat = 0.92

    static func factor(available: CGFloat, natural: CGFloat, paired: Bool = false) -> CGFloat {
        if paired, available > 0, natural > trailing {
            return max(tightest, (available - trailing) / (natural - trailing))
        }
        guard available >= from, natural > StandingsStretch.trailing else { return 1 }
        return max(1, (available - trailing) / (natural - trailing))
    }

    /// The padding after the last column, which doesn't widen.
    static let trailing: CGFloat = 14
}

// MARK: - Row helpers

/// A row's clinch badge: the letter in its mark's colour (`ClinchMark` holds
/// what the letters mean). A letter balldontlie hasn't sent before shows as
/// itself, in gray.
private func clinchBadgeFor(_ raw: String?) -> (letter: String, color: Color)? {
    guard let raw = raw?.lowercased(), !raw.isEmpty else { return nil }
    guard let mark = ClinchMark(raw) else { return (raw, .secondary) }
    return (mark.rawValue, clinchColor(mark))
}

/// Yellow on the dark table; it all but vanished on the light one, which takes a
/// deep gold instead.
private let bestRecordGold = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark ? .systemYellow : UIColor(red: 0.53, green: 0.38, blue: 0, alpha: 1)
})

private func clinchColor(_ mark: ClinchMark) -> Color {
    switch mark {
    case .bestRecord: return bestRecordGold
    case .division:   return .blue
    case .wildCard:   return .green
    case .eliminated: return .red
    }
}

/// "* best record · x division · y wild card · e eliminated · M magic number",
/// each symbol in its badge's colour — only the ones `teams` show. One Text with
/// " · " separators, so it wraps as words at the largest text sizes.
private func standingsLegendText(_ teams: [TeamStanding], divisionTables: Bool) -> Text? {
    var parts: [Text] = StandingsLegend.marks(teams).map { mark in
        Text(mark.rawValue).bold().foregroundStyle(clinchColor(mark)) + Text(" \(mark.meaning)")
    }
    if StandingsLegend.showsMagicNumber(teams, divisionTables: divisionTables) {
        parts.append(Text("M").bold().foregroundStyle(Color.accentColor) + Text(" magic number"))
    }
    guard let first = parts.first else { return nil }
    return parts.dropFirst().reduce(first) { $0 + Text(" · ") + $1 }
}

// MARK: - Formatters

private func formatInt(_ value: Int?) -> String {
    guard let value else { return "—" }
    return String(value)
}

/// ".571" — three-decimal win percentage with the leading "0" stripped.
private func formatPct(_ value: Double?) -> String {
    guard let value else { return "—" }
    let s = String(format: "%.3f", value)
    if s.hasPrefix("0.")  { return String(s.dropFirst()) }
    if s.hasPrefix("-0.") { return "-" + String(s.dropFirst(2)) }
    return s
}

/// Games-back from the division leader: derived on-device for
/// historical years (where the backend doesn't ship `games_back`),
/// otherwise echoes the MLB Stats API's pre-computed string verbatim.
private func formatGB(team: TeamStanding, leader: TeamStanding?, isLeader: Bool) -> String {
    if isLeader { return "—" }
    if let gb = team.games_back, !gb.isEmpty, gb != "-" { return gb }
    guard let lw = leader?.W, let ll = leader?.L,
          let tw = team.W, let tl = team.L else { return "—" }
    let gb = (Double(lw - tw) + Double(tl - ll)) / 2.0
    if gb == 0 { return "—" }
    return String(format: "%.1f", gb)
}

/// Normalize a games-back string for display: absent / "-" → em-dash,
/// and any (possibly signed) numeric value is reformatted to one
/// decimal place so the backend's "2" reads as "2.0" — matching the
/// overlay's formatting. Non-numeric values (already an em-dash, etc.)
/// pass through unchanged.
private func formatGBString(_ value: String?) -> String {
    guard let v = value, !v.isEmpty, v != "-" else { return "—" }
    let hasPlus = v.hasPrefix("+")
    let numeric = hasPlus ? String(v.dropFirst()) : v
    guard let num = Double(numeric) else { return v }
    if num == 0 { return "—" }
    let formatted = String(format: "%.1f", (num * 2).rounded() / 2)
    return hasPlus ? "+\(formatted)" : formatted
}

/// Reformat the backend's MLB-convention WCGB — every team measured
/// from the FIRST wild card ("-" for that leader, "2.5" behind it) —
/// into the display convention the overlay path
/// (`TodayRecordAdjustments.recalculateGB`) uses: anchored on the LAST
/// in-spot (3rd) wild card. Spot-holders above the anchor show their
/// lead over it ("+1.5"), the anchor itself shows "-", and teams below
/// show games back from it. Division leaders (in via their division,
/// absent from `contenders`) show "-", matching the overlay.
///
/// `contenders` is the league's non-division-leaders sorted best→worst
/// — position in that list decides which of the three cases applies.
/// Returns a raw string for `formatGBString` to normalize; falls back
/// to the backend value when the list or its WCGB values can't be
/// resolved.
private func reformatWCGB(team: TeamStanding, contenders: [TeamStanding]) -> String? {
    // Modern wild-card spots. Current season only — the WCGB column is
    // hidden for historical years. Matches the overlay's constant.
    let spots = 3

    // Backend WCGB → games back from the 1st wild card. "-" is the 1st
    // itself (0 back); a "+" prefix (ahead of the 1st — shouldn't occur
    // for non-division-leaders, but tolerated) reads as negative back.
    func backFromFirst(_ s: TeamStanding) -> Double? {
        guard let v = s.wild_card_games_back, !v.isEmpty else { return nil }
        if v == "-" { return 0 }
        if v.hasPrefix("+") { return Double(v.dropFirst()).map { -$0 } }
        return Double(v)
    }

    guard let id = team.team_id,
          let index = contenders.firstIndex(where: { $0.team_id == id }) else {
        // Not in the contender list — a division leader (rank 1) when
        // the list is populated; otherwise (no contender data, e.g.
        // the backend hasn't ranked teams) pass the backend value
        // through untouched.
        return contenders.isEmpty ? team.wild_card_games_back : "-"
    }
    // Everyone holds a spot — no out-team to measure leads against.
    guard contenders.count > spots else { return "-" }
    guard let anchorBack = backFromFirst(contenders[spots - 1]),
          let teamBack = backFromFirst(team) else {
        return team.wild_card_games_back
    }
    if index < spots - 1 {
        let lead = anchorBack - teamBack
        return lead > 0 ? String(format: "+%.1f", lead) : "-"
    } else if index == spots - 1 {
        return "-"
    } else {
        return String(format: "%.1f", teamBack - anchorBack)
    }
}

/// "54-27" formatted record, "—" when either side is nil.
private func formatRecord(w: Int?, l: Int?) -> String {
    guard let w = w, let l = l else { return "—" }
    return "\(w)-\(l)"
}

/// Signed run differential — "+77" / "−12" / "0" / "—".
private func formatDiff(_ value: Int?) -> String {
    guard let value else { return "—" }
    if value == 0 { return "0" }
    return value > 0 ? "+\(value)" : "\(value)"
}

// MARK: - LeagueTable (AL / NL combined-divisions layout)

/// Combined three-division table for an AL or NL tab. Single glass
/// card wrapping a frozen team-identity column on the left and one
/// horizontally scrolling stat pane on the right that covers all
/// three divisions at once. Division section labels live on the
/// frozen side as lightweight separators between groups of teams;
/// the scrollable side renders an equal-height spacer at each
/// section boundary so rows stay aligned across the boundary.
///
/// Mirrors the frozen-pane pattern used by the Game Logs monthly
/// view — the row structures on the two sides must match index-
/// for-index so heights line up across the column gap.
private struct LeagueTable: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0
    /// Fills a wide window (`StandingsStretch`); 1 on a phone.
    private var stretch: CGFloat {
        StandingsStretch.factor(available: width, natural: StandingsLayout.natural(isHistorical: isHistorical), paired: paired)
    }
    private var columns: StandingsColumns { StandingsColumns(stretch: stretch, paired: paired) }

    let buckets: [String: [TeamStanding]]
    let leagueLabel: String
    let isHistorical: Bool
    /// Today's not-yet-official W/L bumps keyed by BDL team id.
    let adjustments: [Int: (wDelta: Int, lDelta: Int)]
    /// Recomputed columns keyed by Lahman team_id (empty → use base).
    let adjustedGB: [String: AdjustedStandingColumns]
    /// Live game-feed form, for the L10 column. Read at the cell rather than
    /// threaded through `recalculateGB` — see `lastTen(for:)`.
    var recentForm: RecentForm? = nil
    /// This league's non-division-leaders sorted best→worst — the
    /// ranking the WCGB reformatter anchors on.
    let wildcardContenders: [TeamStanding]
    /// The clubs that made, or are in line for, the postseason; their rows are tinted.
    var playoffTeams: Set<String> = []
    /// Lahman code of the user's favorite team — flags its row with a
    /// star. nil when no favorite is set.
    var favoriteCode: String? = nil
    /// Favorite team's division code ("E"/"C"/"W") when it lives in
    /// this league — floats that division to the top. nil otherwise,
    /// leaving the canonical E / C / W order.
    var favoriteDivision: String? = nil
    /// The other league's table is beside this one.
    var paired = false

    /// Resolve a row's adjustment by bridging its Lahman team code to a
    /// BDL id (TeamStanding carries no BDL id directly).
    private func adjustment(for team: TeamStanding) -> (wDelta: Int, lDelta: Int)? {
        guard let code = team.team_id, let bdlId = lahmanToBDLTeamId[code] else { return nil }
        return adjustments[bdlId]
    }

    private func gbOverride(for team: TeamStanding) -> AdjustedStandingColumns? {
        team.team_id.flatMap { adjustedGB[$0] }
    }

    /// L10 counted from the live game feed, when it is available.
    ///
    /// ⚠️ READ HERE RATHER THAN THREADED THROUGH `recalculateGB`. That
    /// function's return tuple is already ten fields wide and every addition
    /// has to be carried by both call sites and destructured at the cell;
    /// rank avoided it by being restamped from position, and L10 avoids it by
    /// being a straight lookup that needs no adjusted record to compute. The
    /// feed already counted it — this is wiring, not derivation.
    private func lastTen(for team: TeamStanding) -> RecentForm.Team? {
        guard let code = team.team_id,
              let bdlId = lahmanToBDLTeamId[code] else { return nil }
        return recentForm?.teams[String(bdlId)]
    }

    private func isFavorite(_ team: TeamStanding) -> Bool {
        team.team_id != nil && team.team_id == favoriteCode
    }

    private func inPlayoffs(_ team: TeamStanding) -> Bool { team.team_id.map(playoffTeams.contains) == true }
    private func rowBackground(_ team: TeamStanding) -> Color { inPlayoffs(team) ? .green.opacity(0.12) : .clear }

    /// The bucket of a season before divisions: every team in one table, titled
    /// with the league's name.
    static let wholeLeague = ""

    private static let divisionOrder = ["E", "C", "W", wholeLeague]
    private static let divisionName: [String: String] = [
        "E": "East", "C": "Central", "W": "West",
    ]

    private func title(_ code: String) -> String {
        code == Self.wholeLeague ? leagueLabel : "\(leagueLabel) \(Self.divisionName[code] ?? code)"
    }

    /// Only divisions that actually carry teams in the response. Order
    /// is canonical E / C / W, except the favorite team's division is
    /// floated to the front when it's in this league.
    private var divisions: [(code: String, teams: [TeamStanding])] {
        let order: [String]
        if let fav = favoriteDivision, Self.divisionOrder.contains(fav) {
            order = [fav] + Self.divisionOrder.filter { $0 != fav }
        } else {
            order = Self.divisionOrder
        }
        return order.compactMap { d in
            guard let teams = buckets[d], !teams.isEmpty else { return nil }
            return (d, teams)
        }
    }

    /// One division after another, each with its own title and numbers.
    private var largeText: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(divisions.enumerated()), id: \.element.code) { idx, group in
                if idx > 0 { Divider() }
                Text(title(group.code))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                LargeTextStatTable(rows: group.teams.enumerated().map { i, team in
                    largeStandingsRow(i, statsRow(team, leader: group.teams.first), isFavorite: isFavorite(team),
                                      highlight: inPlayoffs(team) ? .green : nil)
                })
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func statsRow(_ team: TeamStanding, leader: TeamStanding?) -> ScrollableStatsRow {
        ScrollableStatsRow(columns: columns, team: team, leader: leader, isLeader: team.rank == 1,
                           isHistorical: isHistorical, adjustment: adjustment(for: team),
                           gbOverride: gbOverride(for: team), lastTenOverride: lastTen(for: team),
                           wildcardContenders: wildcardContenders)
    }

    var body: some View {
        if typeSize.isAccessibilitySize { largeText } else { table }
    }

    private var table: some View {
        HStack(spacing: 0) {
            frozenPane
                .frame(width: StandingsLayout.identityWidth * stretch)
                .background(.ultraThinMaterial)
                .shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0)
                .zIndex(1)

            ScrollView(.horizontal, showsIndicators: false) {
                scrollablePane
            }
            .accessibilityHidden(true)      // read with each club
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    // MARK: Frozen + scrollable panes

    private var frozenPane: some View {
        VStack(spacing: 0) {
            ForEach(Array(divisions.enumerated()), id: \.element.code) { idx, group in
                if idx > 0 {
                    DivisionBreak()
                }
                DivisionSectionLabel(
                    text: title(group.code)
                )
                // Per-division header row. Repeated above every group
                // (rather than once at the top of the league) so the
                // column labels stay visible as the user scrolls
                // through NL East → NL Central → NL West.
                FrozenIdentityHeader().accessibilityHidden(true)
                Divider().opacity(0.4)
                ForEach(Array(group.teams.enumerated()), id: \.offset) { tIdx, team in
                    FrozenIdentityCell(
                        team: team,
                        isLeader: team.rank == 1,
                        isFavorite: isFavorite(team),
                        spokenStats: statsRow(team, leader: group.teams.first).spoken,
                        playoffNote: inPlayoffs(team) ? (isHistorical ? "made the playoffs" : "in a playoff spot") : nil
                    )
                    .background(rowBackground(team))
                    if tIdx != group.teams.indices.last {
                        Divider().opacity(0.25)
                    }
                }
            }
        }
    }

    private var scrollablePane: some View {
        VStack(spacing: 0) {
            ForEach(Array(divisions.enumerated()), id: \.element.code) { idx, group in
                if idx > 0 {
                    DivisionBreak()
                }
                DivisionSectionSpacer()
                // Mirror of `FrozenIdentityHeader` on the scrolling
                // side — must follow the spacer (which pairs with
                // the frozen pane's `DivisionSectionLabel`) so the
                // two panes' rows stay aligned at every Y position.
                ScrollableStatsHeader(columns: columns, isHistorical: isHistorical)
                Divider().opacity(0.4)
                ForEach(Array(group.teams.enumerated()), id: \.offset) { tIdx, team in
                    statsRow(team, leader: group.teams.first)
                        .background(rowBackground(team))
                    if tIdx != group.teams.indices.last {
                        Divider().opacity(0.25)
                    }
                }
            }
        }
    }
}

// MARK: - Frozen-pane chrome

/// Top-left "Team" cell that pairs with `ScrollableStatsHeader`. Same
/// height as the stat headers so the two panes' top rows line up.
private struct FrozenIdentityHeader: View {
    var body: some View {
        Text("Team")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: StandingsLayout.headerHeight)
    }
}

/// Section header above each division group. Footnote-weight,
/// secondary tone — reads as a clean section label, no filled
/// background. The separator line above (rendered by
/// `DivisionBreak` between groups) carries the visual division
/// rather than a colored box around the text.
private struct DivisionSectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            // "American Association" runs on over the numbers' side, blank at this height.
            .fixedSize()
            .padding(.leading, 14)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .frame(height: StandingsLayout.sectionLabelHeight)
    }
}

/// Right-side companion at the same height as the label so the team
/// rows below the break stay aligned across the frozen/scrolling
/// boundary. Transparent — the card glass background shows through.
private struct DivisionSectionSpacer: View {
    var body: some View {
        Color.clear
            .frame(height: StandingsLayout.sectionLabelHeight)
    }
}

/// Section break — vertical breathing room + a 2pt separator line.
/// Rendered on both panes between divisions so the rule stretches
/// as one continuous line across the column boundary. Replaces the
/// prior tinted-banner approach: a subtle rule + label reads as a
/// clean section divider rather than a colored box.
private struct DivisionBreak: View {
    var body: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(height: StandingsLayout.divisionGapHeight)
            Rectangle()
                .fill(Color(.separator))
                .frame(height: StandingsLayout.divisionRuleHeight)
        }
    }
}

/// Frozen-side row — team logo + 3-letter abbreviation + optional
/// clinch badge + optional magic-number pill. No stats, no leader
/// highlight (per the MLB-app convention the surrounding table
/// adopts). Magic only shown for the division leader at the top of
/// each group.
private struct FrozenIdentityCell: View {
    let team: TeamStanding
    let isLeader: Bool
    /// The user's favorite team — gets a small gold star after its
    /// abbreviation. Defaults false so non-favorite rows are unchanged.
    var isFavorite: Bool = false
    /// The row's numbers, for VoiceOver.
    let spokenStats: String
    var holdsWildCard: Bool = false
    /// What the row's tint says, in a division table: nil for a club it leaves plain.
    var playoffNote: String? = nil

    var body: some View {
        teamLink {
            identity
        }
    }

    /// "Los Angeles Dodgers, favorite team, division, magic number 4".
    private var spokenName: String {
        var parts = [SpokenStats.club(team.team_id)]
        if isFavorite { parts.append("favorite team") }
        if let mark = ClinchMark(team.clinch_indicator) {
            parts.append(mark == .eliminated || mark == .bestRecord ? mark.meaning : "clinched \(mark.meaning)")
        } else if holdsWildCard {
            parts.append("in a wild card spot")
        } else if let playoffNote {
            parts.append(playoffNote)
        }
        if isLeader, let magic = team.shownMagicNumber { parts.append("magic number \(magic)") }
        return parts.joined(separator: ", ")
    }

    /// The row's team opens its page — any season's row, since the page is the
    /// club's — when the code is one of today's 30 (`lahmanToBDLTeamId`); a
    /// departed club's row (MON, BRO) stays plain. A value link pushes onto the
    /// Standings stack's path, where `TeamDestination` is registered.
    @ViewBuilder
    private func teamLink<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        if let code = team.team_id, let id = lahmanToBDLTeamId[code] {
            NavigationLink(value: TeamDestination(bdlTeamId: id)) { label() }
                .buttonStyle(.plain)
                .spokenLabel(spokenName, spokenStats)
                .accessibilityHint("Opens the team page")
        } else {
            label().spokenRow(spokenName, spokenStats)
        }
    }

    private var identity: some View {
        HStack(spacing: 6) {
            teamLogo
            Text(abbreviation)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
            if isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Color(red: 0.85, green: 0.65, blue: 0.13))
                    .accessibilityLabel("Favorite team")
            }
            if let badge = clinchBadge {
                clinchBadgeView(badge)
            }
            if isLeader, let magic = team.shownMagicNumber {
                Text("M\(magic)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(height: StandingsLayout.rowHeight)
        // The whole cell is the tap target, its empty stretch included.
        .contentShape(Rectangle())
    }

    /// Team mark. The club's logo until 2026-08-15, then a circle of the
    /// club's letters — which sat directly beside the same letters in the very
    /// next column, so it said everything twice. Now the colour, leading them.
    ///
    /// `team.team_id` is already a Lahman code, which is what `TeamColors` is
    /// keyed on, so nothing needs resolving here. 18pt against the
    /// .subheadline abbreviation, inside a 40pt row.
    private var teamLogo: some View {
        TeamColorSwatch(code: team.team_id)
    }

    private var abbreviation: String {
        guard let code = team.team_id, !code.isEmpty else { return "—" }
        return teamAbbreviation(for: code)
    }

    private var clinchBadge: (letter: String, color: Color)? {
        clinchBadgeFor(team.clinch_indicator)
    }

    private func clinchBadgeView(_ badge: (letter: String, color: Color)) -> some View {
        Text(badge.letter)
            .font(.caption2.weight(.bold))
            .foregroundStyle(badge.color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(badge.color.opacity(0.6), lineWidth: 0.5)
            )
    }
}

// MARK: - Scrollable-pane chrome

/// Stat column headers — one row at the top of the scrollable pane,
/// shared across every division (not repeated per group). In
/// historical mode the five live-only columns (WCGB / L10 / STRK /
/// HOME / AWAY) collapse out, leaving W / L / PCT / GB / RDIFF.
private struct ScrollableStatsHeader: View {
    let columns: StandingsColumns
    let isHistorical: Bool

    var body: some View {
        HStack(spacing: 0) {
            ForEach(["W", "L", "PCT", "GB"] + (isHistorical ? [] : ["WCGB", "L10", "STRK", "HOME", "AWAY"]) + ["RDIFF"], id: \.self) {
                cell($0, width: columns.width($0))
            }
        }
        .padding(.trailing, StandingsLayout.trailing)
        .frame(height: StandingsLayout.headerHeight)
    }

    private func cell(_ text: String, width: CGFloat) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: width, alignment: .trailing)
    }
}

/// Scrollable-side row — pure stat columns, no team identity. Stays
/// in lockstep with `FrozenIdentityCell` on the frozen side via
/// matching `StandingsLayout.rowHeight`.
private struct ScrollableStatsRow: View {
    let columns: StandingsColumns
    let team: TeamStanding
    let leader: TeamStanding?
    let isLeader: Bool
    let isHistorical: Bool
    /// Today's not-yet-official bump for this team (nil when none).
    var adjustment: (wDelta: Int, lDelta: Int)? = nil
    /// Recomputed columns for this team when today's results shift the
    /// standings; nil → keep the backend / leader-derived values.
    var gbOverride: AdjustedStandingColumns? = nil
    /// L10 counted from the live game feed. nil → the daily table's value.
    var lastTenOverride: RecentForm.Team? = nil
    /// League's non-division-leaders sorted best→worst, for converting
    /// the backend's first-WC-anchored WCGB to the display convention.
    var wildcardContenders: [TeamStanding] = []

    /// Every column as shown, in order: stat and value. The large-text table
    /// prints the same list (`largeStandingsRow`).
    var cells: [(stat: String, value: String)] {
        let wDelta = adjustment?.wDelta ?? 0
        let lDelta = adjustment?.lDelta ?? 0
        let adjW = team.W.map { $0 + wDelta }
        let adjL = team.L.map { $0 + lDelta }
        // GB / WCGB: use the recomputed override when present (routed
        // through `formatGBString` so a "-" renders as the table's em-
        // dash), else the leader-derived / backend values — with the
        // backend's WCGB re-anchored from the 1st wild card to the 3rd
        // so both paths read the same way.
        let gbText = gbOverride.map { formatGBString($0.gb) }
            ?? formatGBString(formatGB(team: team, leader: leader, isLeader: isLeader))
        let wcgbText = gbOverride.map { formatGBString($0.wcgb) }
            ?? formatGBString(reformatWCGB(team: team, contenders: wildcardContenders))
        // PCT: adjusted win% when today's results shifted it, else base.
        let pctText = formatPct(gbOverride?.pct ?? team.win_pct)
        // STRK: rolled-forward streak when adjusted, else base. Blank /
        // "-" collapses to the em-dash like the base path.
        let strkValue = gbOverride?.strk ?? team.streak_code
        let strkText = (strkValue?.isEmpty == false && strkValue != "-") ? strkValue! : "—"
        // Home / Away splits + run diff: prefer the adjusted values.
        let homeText = formatRecord(w: gbOverride?.homeW ?? team.home_w,
                                    l: gbOverride?.homeL ?? team.home_l)
        let awayText = formatRecord(w: gbOverride?.awayW ?? team.away_w,
                                    l: gbOverride?.awayL ?? team.away_l)
        // L10: the feed's count when we have it, else the daily table's.
        //
        // ⚠️ THE DENOMINATOR IS NOT ALWAYS TEN, and padding it would invent
        // results. Early in a season a club has played fewer than ten games,
        // and the honest render is the partial record over the games actually
        // played — "6-3" across nine, never "6-4" to force a ten. The feed
        // reports `last_ten_games` for exactly this reason; when it is short
        // the column shows the real record and the count stays truthful.
        let lastTenText: String = {
            if let f = lastTenOverride, f.last_ten_games > 0 {
                return "\(f.last_ten_w)-\(f.last_ten_l)"
            }
            return formatRecord(w: team.last_ten_w, l: team.last_ten_l)
        }()
        let rs = gbOverride?.runsScored  ?? team.runs_scored
        let ra = gbOverride?.runsAllowed ?? team.runs_allowed
        let diff: Int? = (rs != nil || ra != nil) ? ((rs ?? 0) - (ra ?? 0)) : nil
        var out = [("W", formatInt(adjW)), ("L", formatInt(adjL)), ("PCT", pctText), ("GB", gbText)]
        if !isHistorical {
            out += [("WCGB", wcgbText), ("L10", lastTenText), ("STRK", strkText), ("HOME", homeText), ("AWAY", awayText)]
        }
        out.append(("RDIFF", formatDiff(diff)))
        return out.map { (stat: $0.0, value: $0.1) }
    }

    var spoken: String { SpokenStats.line(cells) }

    /// Today's results have moved this club's record off the official one.
    var isAdjusted: Bool { (adjustment?.wDelta ?? 0) > 0 || (adjustment?.lDelta ?? 0) > 0 }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(cells, id: \.stat) { c in
                let width = columns.width(c.stat)
                if c.stat == "L" {
                    wlLossCell(c.value, dagger: isAdjusted, width: width)
                } else {
                    statCell(c.value, width: width, dim: c.stat == "WCGB" || (c.stat == "GB" && c.value == "—"))
                }
            }
        }
        .font(.subheadline)
        .padding(.trailing, StandingsLayout.trailing)
        .frame(height: StandingsLayout.rowHeight)
    }

    private func statCell(_ text: String, width: CGFloat, dim: Bool = false) -> some View {
        Text(text)
            .frame(width: width, alignment: .trailing)
            .monospacedDigit()
            .foregroundStyle(dim ? Color.secondary : Color.primary)
    }

    /// Losses cell. When `dagger` is set (this team has a not-yet-
    /// official adjustment), a small secondary "†" floats as a
    /// superscript at the top-trailing corner — overlaid outside the
    /// fixed-width frame so it never shifts the L value off its
    /// right-aligned baseline. Explained by the legend at the bottom.
    private func wlLossCell(_ value: String, dagger: Bool, width: CGFloat) -> some View {
        Text(value)
            .monospacedDigit()
            .foregroundStyle(.primary)
            .frame(width: width, alignment: .trailing)
            .overlay(alignment: .topTrailing) {
                if dagger {
                    Text("†")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                        .offset(x: 6, y: -2)
                }
            }
    }
}

// MARK: - The accessibility text sizes

/// A club's row in `LargeTextStatTable`: its name and marks over the same
/// numbers the regular row shows.
private func largeStandingsRow(_ id: Int, _ row: ScrollableStatsRow, isFavorite: Bool, highlight: Color?) -> LargeTextStatTable.Row {
    let team = row.team
    var marks: [Text] = []
    if isFavorite {
        marks.append(Text(Image(systemName: "star.fill")).font(.caption2).foregroundStyle(Color(red: 0.85, green: 0.65, blue: 0.13))
            .accessibilityLabel("Favorite team"))
    }
    if let badge = clinchBadgeFor(team.clinch_indicator) {
        marks.append(Text(badge.letter).bold().foregroundStyle(badge.color))
    }
    if row.isLeader, let magic = team.shownMagicNumber {
        marks.append(Text("M\(magic)").bold().foregroundStyle(Color.accentColor))
    }
    let code = team.team_id.flatMap { $0.isEmpty ? nil : $0 }
    let cells = row.cells.map { ($0.stat, $0.stat == "L" && row.isAdjusted ? $0.value + "†" : $0.value) }
    return .init(id: id, name: code.map { teamAbbreviation(for: $0) } ?? "—", detail: nil, cells: cells,
                 highlight: highlight,
                 link: code.flatMap { lahmanToBDLTeamId[$0] }.map { TeamDestination(bdlTeamId: $0) },
                 swatch: code,
                 marks: marks.isEmpty ? nil : marks.dropFirst().reduce(marks[0]) { $0 + Text(" ") + $1 },
                 bold: false)
}

#Preview {
    StandingsView(stack: StandingsSceneState())
}
