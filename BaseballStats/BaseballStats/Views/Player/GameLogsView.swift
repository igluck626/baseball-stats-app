//
//  GameLogsView.swift
//  BaseballStats
//
//  Game-by-game log for a player, with a vertical splits table and a
//  monthly-grouped game list. Lives inside PlayerProfileView's Game
//  Logs tab.
//
//  Owns its own GameLogsViewModel — the parent profile VM stays focused
//  on bio + season totals. The parent passes `isPitcher` (derived from
//  the role toggle) and applies `.id(isPitcher)` so flipping roles
//  recreates this view and its VM with fresh data.
//

import Combine
import SwiftUI

// MARK: - ViewModel

@MainActor
final class GameLogsViewModel: ObservableObject {
    let playerId: Int
    let isPitcher: Bool
    /// The whole player, not two year fields unpacked into loose `Int?`s.
    /// That shape is why a stale value had to be chased through a view into
    /// a view model one parameter at a time.
    let player: PlayerSearchResult

    @Published var gameLogResponse: GameLogResponse?
    @Published var isLoading = false
    @Published var error: String?
    @Published var selectedSeason: Int

    private let api: APIClient

    /// Year to default to on first appearance. Matches the season picker's
    /// upper bound so a fresh load lands on "this year."
    static var currentYear: Int {
        CurrentSeason.year
    }

    /// Lowest selectable season — the player's debut, clamped to 1898 (the
    /// game-log data floor) so we don't offer known-empty pre-1898 years for
    /// a 19th-century debut (e.g. Cy Young debuted 1890).
    var seasonLowerBound: Int { Self.lowerBound(for: player) }

    private static func lowerBound(for p: PlayerSearchResult) -> Int {
        max(p.mlb_debut ?? 1898, 1898)
    }

    /// Highest selectable season. A retired player stops at their real last
    /// season; an active player extends to the current year.
    var seasonUpperBound: Int { Self.upperBound(for: player) }

    /// ⚠️ `latest_season` FIRST — the year of a season row the backend
    /// actually holds. `mlb_last_season` is only cleared when a man turns up
    /// on BDL's ACTIVE roster, and BDL drops players from that list after an
    /// injury or a demotion: Emmet Sheehan had twenty-one appearances in 2026
    /// and it still read 2025, so this bound stopped at 2025 and the season
    /// picker never offered the year he was playing. The logs were there the
    /// whole time; the year was not on the menu.
    ///
    /// `mlb_last_season` stays the fallback for a payload without
    /// `latest_season`, and for a player with no season rows at all, where it
    /// is the only signal there is.
    ///
    /// ⚠️ THE RANGE STAYS CONTIGUOUS ON PURPOSE. It is computed from bio
    /// alone so the picker renders before the career response lands, and an
    /// empty year reads as "he didn't play" where a missing one reads as a
    /// fault in the app.
    private static func upperBound(for p: PlayerSearchResult) -> Int {
        if let latest = p.latest_season { return min(latest, currentYear) }
        if let last = p.mlb_last_season, last < currentYear { return last }
        return currentYear
    }

    /// He retired before the first game log. He used to be offered every year from
    /// his last season to 1898, each an empty table.
    var playedBeforeGameLogs: Bool { seasonUpperBound < seasonLowerBound }

    /// The season on screen has games, or is still being fetched. Without any, a
    /// splits table is a table of dashes.
    var showsSplits: Bool {
        if let games = gameLogResponse?.games { return !games.isEmpty }
        // No answer yet. A season the server has nothing for is a 404: no answer, no error, done loading.
        return gameLogResponse == nil && error == nil && (isLoading || loadGeneration == 0)
    }

    init(player: PlayerSearchResult, isPitcher: Bool,
         initialSeason: Int? = nil, api: APIClient = .shared) {
        self.playerId = player.player_id
        self.isPitcher = isPitcher
        self.player = player
        self.api = api
        // Bound the initial season to the player's real span. An explicit
        // initialSeason (career-table tap) is honored but clamped; otherwise
        // default to the upper bound (most recent season with data) — so a
        // retired player opens on their last season, not an empty current year.
        let lo = Self.lowerBound(for: player)
        let hi = Self.upperBound(for: player)
        self.selectedSeason = min(max(initialSeason ?? hi, lo), hi)
    }

    /// Bumped by every load; only the newest one may publish.
    private var loadGeneration = 0

    func load() async {
        guard !playedBeforeGameLogs else { return }
        // ⚠️ ONLY THE NEWEST LOAD LANDS. Each season change starts its own load, uncancelled; a slow
        // 2019 answering after a quick switch to 2015 used to put 2019's games under a "2015" picker
        // (pre-release audit, 2026-12-01). An older answer — or its error — is dropped.
        loadGeneration += 1
        let generation = loadGeneration
        let season = selectedSeason
        isLoading = true
        error = nil
        do {
            let response = isPitcher
                ? try await api.getPitchingGameLogs(playerId: playerId, season: season)
                : try await api.getBattingGameLogs(playerId: playerId, season: season)
            guard generation == loadGeneration else { return }
            gameLogResponse = response
        } catch {
            guard generation == loadGeneration else { return }
            self.error = error.localizedDescription
            gameLogResponse = nil
        }
        isLoading = false
    }
}

// MARK: - Split row identifier

/// Rows in the splits table. Maps directly to a games-table filter.
private enum SplitRow: Hashable {
    case last(Int)   // 5, 10, 15, 30
    case season
    case custom

    var label: String {
        switch self {
        case .last(let n): return "Last \(n)"
        case .season:      return "Season"
        case .custom:      return "Custom"
        }
    }

    /// `label` for VoiceOver.
    func spoken(custom: Int?) -> String {
        switch self {
        case .last(let n): return "Last \(n) games"
        case .season:      return "Season"
        case .custom:      return custom.map { "Custom, last \($0) games" } ?? "Custom number of games"
        }
    }
}

// MARK: - View

struct GameLogsView: View {
    let playerId: Int
    let isPitcher: Bool
    let player: PlayerSearchResult
    /// A pitcher's season rows — the official totals the career table prints.
    var officialPitching: [PitcherCareerSeason] = []
    /// Non-nil when the host stack can open a box score — threaded to the
    /// frozen rows, which become tappable only then.
    var onTapGame: ((GameLog) -> Void)? = nil
    /// The `game_id` currently being resolved, for the row spinner.
    var pendingGameId: String? = nil

    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var vm: GameLogsViewModel
    @State private var selectedRow: SplitRow = .season
    @State private var customInput: String = ""
    /// Two-way binding to the parent's view of the active season. The
    /// VM still owns the canonical year (the Picker binds to it and
    /// the load fires when it changes); this binding just keeps the
    /// parent in lockstep so a career-table tap can push a specific
    /// year in, and a Picker change in here propagates back out.
    @Binding private var year: Int
    /// Regular Season | Postseason — offered only when `postseasonSeasons` is
    /// non-empty. Bound to the parent so the Overview's postseason card can
    /// open this tab on the postseason.
    @Binding private var scope: GameLogScope
    /// The seasons this side has postseason games in, newest first.
    private let postseasonSeasons: [Int]
    /// His postseason record — each series' state for the group labels.
    private let postseasonRecord: PlayerPostseason?
    @Binding private var postseasonYear: Int

    /// Convenience overload for the existing search → profile flow,
    /// which doesn't need to push a year in from outside. Synthesizes
    /// a binding to a discarded local so the public API of GameLogsView
    /// stays a single source of truth (Binding<Int>).
    init(player: PlayerSearchResult, isPitcher: Bool) {
        self.init(player: player, isPitcher: isPitcher,
                  year: .constant(GameLogsViewModel.currentYear))
    }

    init(player: PlayerSearchResult, isPitcher: Bool,
         officialPitching: [PitcherCareerSeason] = [],
         onTapGame: ((GameLog) -> Void)? = nil,
         pendingGameId: String? = nil,
         year: Binding<Int>,
         scope: Binding<GameLogScope> = .constant(.regular),
         postseasonSeasons: [Int] = [],
         postseasonRecord: PlayerPostseason? = nil,
         postseasonYear: Binding<Int> = .constant(CurrentSeason.year)) {
        self.playerId = player.player_id
        self.isPitcher = isPitcher
        self.player = player
        self.officialPitching = officialPitching
        self.onTapGame = onTapGame
        self.pendingGameId = pendingGameId
        self._year = year
        self._scope = scope
        self.postseasonSeasons = postseasonSeasons
        self.postseasonRecord = postseasonRecord
        self._postseasonYear = postseasonYear
        _vm = StateObject(wrappedValue: GameLogsViewModel(
            player: player, isPitcher: isPitcher,
            initialSeason: year.wrappedValue
        ))
    }

    var body: some View {
        VStack(spacing: 16) {
            if !postseasonSeasons.isEmpty {
                Picker("Games", selection: $scope) {
                    ForEach(GameLogScope.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            if scope == .postseason && !postseasonSeasons.isEmpty {
                PostseasonGameLogsSection(playerId: playerId, isPitcher: isPitcher,
                                          seasons: postseasonSeasons, record: postseasonRecord,
                                          year: $postseasonYear)
                if GameLogResolver.source(season: postseasonYear) == .retrosheet {
                    RetrosheetCredit()
                }
            } else if vm.playedBeforeGameLogs {
                tableMessage(systemImage: "list.bullet.rectangle.portrait", text: "Game logs start in 1898.")
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            } else {
                if vm.showsSplits {
                    if typeSize.isAccessibilitySize { largeSplits } else { splitsTable }
                }
                if seasonEarnedRuns != nil {
                    Text("Season ER and ERA are the official totals. Game records from this era can differ.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                seasonPicker
                gamesTable
                // Retrosheet's notice under a season built from its data.
                if GameLogResolver.source(season: vm.selectedSeason) == .retrosheet,
                   vm.gameLogResponse?.games?.isEmpty == false {
                    RetrosheetCredit()
                }
            }
        }
        .task { await vm.load() }
        // Pull external year changes (career-table row tap) into the VM,
        // clamped to the player's game-log span — a career/season-stats row can
        // predate our game-log floor (season data goes back further), so an
        // out-of-range tap lands on the nearest in-range season instead of a
        // blank picker. != guard prevents the bidirectional onChange pair below
        // from bouncing the same value back and forth.
        .onChange(of: year) { _, newYear in
            let clamped = min(max(newYear, vm.seasonLowerBound), vm.seasonUpperBound)
            if vm.selectedSeason != clamped {
                vm.selectedSeason = clamped
            }
        }
        // Picker-driven year changes propagate back out to the parent
        // and trigger the reload. Same != guard.
        .onChange(of: vm.selectedSeason) { _, newSeason in
            if year != newSeason {
                year = newSeason
            }
            Task { await vm.load() }
        }
    }

    // MARK: - Splits table

    /// Five fixed splits (Last 5/10/15/30, Season) + a Custom row with a
    /// number field. Tapping a row filters the games table below; tapping
    /// the Custom row applies the typed N (live as you type).
    ///
    /// Layout mirrors the games table: the split label is frozen on the
    /// left while the stat columns scroll horizontally on the right. Rate
    /// stats (AVG/OBP/SLG/OPS, ERA) come from each window's own counting
    /// stats — never cumulative season figures.
    private var splitsTable: some View {
        let rows = splitRows
        return HStack(spacing: 0) {
            // Frozen pane — split label only. Pinned to the exact
            // intrinsic width of its content so it can't expand to grab
            // half the table from the flexible ScrollView next to it.
            VStack(spacing: 0) {
                splitsFrozenHeader.accessibilityHidden(true)
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                    splitsFrozenLabelRow(row)
                    if idx != rows.indices.last { Divider().opacity(0.5) }
                }
            }
            .frame(width: SplitsLayout.frozenPaneWidth)
            // Shadow from the pane's rectangle, not the pane: on the pane, SwiftUI shadows
            // every row's text (~380 offscreen passes a frame, measured 2026-11-10).
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            // Scrollable pane — counting + rate stats.
            FilledColumns(columns: SplitsLayout.columns(isPitcher: isPitcher), padding: SplitsLayout.padding(isPitcher: isPitcher) + 12) {
                VStack(spacing: 0) {
                    splitsScrollableHeader.accessibilityHidden(true)
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                        splitsScrollableStatRow(row)
                        if idx != rows.indices.last { Divider().opacity(0.5) }
                    }
                }
            }
        }
        // Stretch to parent width so the card aligns left/right with the
        // Overview cards (which also use .frame(maxWidth: .infinity)
        // before their material background).
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    /// The splits at the accessibility text sizes. Custom's number has its own
    /// line under the table, and its row appears once there is one.
    private var largeSplits: some View {
        VStack(alignment: .leading, spacing: 12) {
            LargeTextStatTable(rows: splitRows.filter { $0 != .custom || (Int(customInput) ?? 0) > 0 }.enumerated().map { i, row in
                .init(id: i, name: row == .custom ? "Last \(customInput)" : row.label, detail: nil, cells: snapshot(for: row).splitCells(isPitcher: isPitcher),
                      highlight: selectedRow == row ? .accentColor : nil,
                      onTap: { handleSplitTap(row) }, numbersAction: ("Show these games", { handleSplitTap(row) }))
            })
            Divider()
            HStack(spacing: 8) {
                Text("Custom").fontWeight(.semibold).fixedSize()
                TextField("Games", text: $customInput)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(.systemGray6)))
                    .accessibilityLabel("Custom number of games")
            }
            .font(.caption)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        // Typing a number picks its row, as submitting it does in the regular table.
        .onChange(of: customInput) { _, new in selectedRow = (Int(new) ?? 0) > 0 ? .custom : .season }
    }

    /// Order in which split rows are rendered.
    private var splitRows: [SplitRow] {
        [.last(5), .last(10), .last(15), .last(30), .season, .custom]
    }

    private var splitsFrozenHeader: some View {
        HStack(spacing: 0) {
            Text("Splits")
                .frame(width: SplitsLayout.label, alignment: .leading)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 12)
        .frame(height: SplitsLayout.rowHeight)
    }

    @ViewBuilder
    private var splitsScrollableHeader: some View {
        HStack(spacing: 0) {
            if isPitcher {
                splitsHeaderCell("G",   width: SplitsLayout.g)
                splitsHeaderCell("IP",  width: SplitsLayout.ip)
                splitsHeaderCell("H",   width: SplitsLayout.h)
                splitsHeaderCell("R",   width: SplitsLayout.r)
                splitsHeaderCell("ER",  width: SplitsLayout.er)
                splitsHeaderCell("BB",  width: SplitsLayout.bb)
                splitsHeaderCell("SO",  width: SplitsLayout.so)
                splitsHeaderCell("HR",  width: SplitsLayout.hr)
                splitsHeaderCell("ERA", width: SplitsLayout.era)
            } else {
                splitsHeaderCell("G",   width: SplitsLayout.g)
                splitsHeaderCell("AB",  width: SplitsLayout.ab)
                splitsHeaderCell("H",   width: SplitsLayout.h)
                splitsHeaderCell("HR",  width: SplitsLayout.hr)
                splitsHeaderCell("RBI", width: SplitsLayout.rbi)
                splitsHeaderCell("BB",  width: SplitsLayout.bb)
                splitsHeaderCell("SO",  width: SplitsLayout.so)
                splitsHeaderCell("SB",  width: SplitsLayout.sb)
                splitsHeaderCell("AVG", width: SplitsLayout.rate)
                splitsHeaderCell("OBP", width: SplitsLayout.rate)
                splitsHeaderCell("SLG", width: SplitsLayout.rate)
                splitsHeaderCell("OPS", width: SplitsLayout.rate)
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.trailing, 12)
        .frame(height: SplitsLayout.rowHeight)
    }

    private func splitsHeaderCell(_ label: String, width: CGFloat) -> some View {
        Text(label)
            .columnWidth(width, alignment: .trailing)
            .padding(.horizontal, 2)
    }

    /// Frozen-side label cell for one split row. Selectable; the matching
    /// scrollable side picks up the same selection background so the row
    /// reads as one continuous tap target across both panes.
    private func splitsFrozenLabelRow(_ row: SplitRow) -> some View {
        let isSelected = selectedRow == row
        return HStack(spacing: 0) {
            Text(row.label)
                .fontWeight(isSelected ? .semibold : .regular)
                .lineLimit(1)
                .fixedSize()
                .frame(width: SplitsLayout.label, alignment: .leading)
        }
        .font(.caption)
        .padding(.leading, 12)
        .frame(height: SplitsLayout.rowHeight)
        .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { handleSplitTap(row) }
        .accessibilityElement(children: .ignore)
        .spokenLabel(row.spoken(custom: Int(customInput)), SpokenStats.line(snapshot(for: row).splitCells(isPitcher: isPitcher)))
        .accessibilityHint("Shows these games")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { handleSplitTap(row) }
    }

    /// Scrollable-side stat cells for one split row.
    @ViewBuilder
    private func splitsScrollableStatRow(_ row: SplitRow) -> some View {
        let snapshot = snapshot(for: row)
        let isSelected = selectedRow == row
        HStack(spacing: 0) {
            // For Custom, the G slot is a TextField the user types into.
            if row == .custom {
                customGCell()
            } else {
                statCell(formatInt(snapshot.g), width: SplitsLayout.g).accessibilityHidden(true)
            }
            scrollableStatCellsAfterG(snapshot).accessibilityHidden(true)      // read with the row's name
        }
        .font(.caption)
        .padding(.trailing, 12)
        .frame(height: SplitsLayout.rowHeight)
        .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { handleSplitTap(row) }
    }

    @ViewBuilder
    private func scrollableStatCellsAfterG(_ s: WindowSnapshot) -> some View {
        if isPitcher {
            statCell(formatIP(s.ip),    width: SplitsLayout.ip)
            statCell(formatInt(s.h),    width: SplitsLayout.h)
            statCell(formatInt(s.r),    width: SplitsLayout.r)
            statCell(formatInt(s.er),   width: SplitsLayout.er)
            statCell(formatInt(s.bb),   width: SplitsLayout.bb)
            statCell(formatInt(s.so),   width: SplitsLayout.so)
            statCell(formatInt(s.hr),   width: SplitsLayout.hr)
            statCell(format2(s.era),    width: SplitsLayout.era)
        } else {
            statCell(formatInt(s.ab),   width: SplitsLayout.ab)
            statCell(formatInt(s.h),    width: SplitsLayout.h)
            statCell(formatInt(s.hr),   width: SplitsLayout.hr)
            statCell(formatInt(s.rbi),  width: SplitsLayout.rbi)
            statCell(formatInt(s.bb),   width: SplitsLayout.bb)
            statCell(formatInt(s.so),   width: SplitsLayout.so)
            statCell(formatInt(s.sb),   width: SplitsLayout.sb)
            statCell(format3(s.avg),    width: SplitsLayout.rate)
            statCell(format3(s.obp),    width: SplitsLayout.rate)
            statCell(format3(s.slg),    width: SplitsLayout.rate)
            statCell(format3(s.ops),    width: SplitsLayout.rate)
        }
    }

    private func statCell(_ text: String, width: CGFloat) -> some View {
        Text(text)
            .columnWidth(width, alignment: .trailing)
            .monospacedDigit()
            .padding(.horizontal, 2)
    }

    /// TextField rendered to look like a tappable cell — borderless,
    /// soft systemGray6 background, right-aligned monospaced digits so
    /// it lines up visually with the integer G values in the rows above.
    private func customGCell() -> some View {
        TextField("#", text: $customInput)
            .keyboardType(.numberPad)
            .multilineTextAlignment(.trailing)
            .textFieldStyle(.plain)
            .font(.subheadline)
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .columnWidth(SplitsLayout.g, alignment: .trailing)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(.systemGray6))
            )
            .padding(.horizontal, 2)        // as every other cell, or the row's numbers sit off their columns
            .accessibilityLabel("Custom number of games")
            .onSubmit { selectedRow = .custom }
    }

    /// Tap behaviour: tapping an already-active Last-N row clears back
    /// to Season; tapping any other row selects it.
    private func handleSplitTap(_ row: SplitRow) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if case .last = row, selectedRow == row {
                selectedRow = .season
            } else {
                selectedRow = row
            }
        }
    }

    /// Pulls the right `GameLogWindow` off the API response for fixed
    /// rows, then funnels into a uniform `WindowSnapshot` for display.
    private func snapshot(for row: SplitRow) -> WindowSnapshot {
        switch row {
        case .last(let n): return .from(apiWindow(forLastN: n))
        case .season:
            var s = WindowSnapshot.from(vm.gameLogResponse?.splits?.season)
            if let official = seasonEarnedRuns { s.er = official.er; s.era = official.era }
            return s
        case .custom:      return customSnapshot(n: Int(customInput) ?? 0)
        }
    }

    /// The official earned runs and ERA for the season on screen, when the
    /// games don't add up to them (nil when they do).
    private var seasonEarnedRuns: OfficialEarnedRuns? {
        guard isPitcher, let season = vm.gameLogResponse?.splits?.season, (season.G ?? 0) > 0 else { return nil }
        return .differing(from: season.ER, year: vm.selectedSeason, in: officialPitching)
    }

    /// API ships exactly four rolling windows; map N → which one. Anything
    /// outside the four canonical sizes returns nil (the splits table only
    /// asks for 5/10/15/30, so this is defensive).
    private func apiWindow(forLastN n: Int) -> GameLogWindow? {
        switch n {
        case 5:  return vm.gameLogResponse?.splits?.last_5
        case 10: return vm.gameLogResponse?.splits?.last_10
        case 15: return vm.gameLogResponse?.splits?.last_15
        case 30: return vm.gameLogResponse?.splits?.last_30
        default: return nil
        }
    }

    /// Compute on-device for the custom window — backend only ships
    /// 5/10/15/30 + season.
    private func customSnapshot(n: Int) -> WindowSnapshot {
        guard n > 0,
              let games = vm.gameLogResponse?.games,
              !games.isEmpty else { return .empty }
        let prefix = Array(games.prefix(n))
        return isPitcher
            ? .computePitching(games: prefix)
            : .computeBatting(games: prefix)
    }

    // MARK: - Season picker

    private var seasonPicker: some View {
        // Per-player span: debut (clamped to 1898) → last season (retired) or
        // current year (active). `playedBeforeGameLogs` keeps lo > hi off this screen.
        let lo = vm.seasonLowerBound
        let hi = vm.seasonUpperBound
        let years = Array((min(lo, hi)...hi).reversed())
        return HStack {
            Text("Season")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize()
            Spacer(minLength: 0)
            Picker("Season", selection: $vm.selectedSeason) {
                ForEach(years, id: \.self) { year in
                    Text(String(year)).tag(year)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()        // or "2026" takes two lines at the largest text sizes
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Games table

    private var gamesTable: some View {
        VStack(spacing: 0) {
            if vm.isLoading && vm.gameLogResponse == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 140)
            } else if let response = vm.gameLogResponse,
                      let games = response.games, !games.isEmpty {
                gamesContent(allGames: games)
            } else if let error = vm.error {
                tableMessage(systemImage: "exclamationmark.triangle", text: error)
            } else {
                tableMessage(
                    systemImage: "list.bullet.rectangle.portrait",
                    text: "No game logs for \(String(vm.selectedSeason))"
                )
            }
        }
        // Stretch to parent width — same reasoning as splitsTable.
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private func gamesContent(allGames: [GameLog]) -> some View {
        // Season → grouped by month (with month totals).
        // Anything else → flat list of the filtered prefix.
        if selectedRow == .season {
            monthGroupedTable(allGames: allGames)
        } else {
            flatGameTable(games: filteredGames(allGames))
        }
    }

    /// Apply the active row filter. Always operates on the reverse-chrono
    /// games array, taking the prefix.
    private func filteredGames(_ games: [GameLog]) -> [GameLog] {
        switch selectedRow {
        case .last(let n): return Array(games.prefix(n))
        case .season:      return games
        case .custom:
            guard let n = Int(customInput), n > 0 else { return games }
            return Array(games.prefix(n))
        }
    }

    @ViewBuilder
    private func flatGameTable(games: [GameLog]) -> some View {
        if typeSize.isAccessibilitySize {
            LargeTextGameLog(isPitcher: isPitcher,
                             rows: games.map { GameWithCumulative(game: $0, battingRates: .empty, cumulativeERA: nil) },
                             groups: nil, onTapGame: onTapGame, pendingGameId: pendingGameId)
        } else {
            flatGameColumns(games: games)
        }
    }

    @ViewBuilder
    private func flatGameColumns(games: [GameLog]) -> some View {
        // Filtered windows (Last N / Custom) are a subset, not a
        // chronological prefix of the season — a cumulative rate through
        // that game would be misleading. Pass `.empty` / nil so the rate
        // columns render "—".
        if isPitcher {
            PitchingGameLogTable(
                rows: games.enumerated().map { index, game in
                    GameWithCumulative(game: game, battingRates: .empty, cumulativeERA: nil)
                },
                groups: nil,
                onTapGame: onTapGame,
                pendingGameId: pendingGameId
            )
        } else {
            BattingGameLogTable(
                rows: games.enumerated().map { index, game in
                    GameWithCumulative(game: game, battingRates: .empty, cumulativeERA: nil)
                },
                groups: nil,
                onTapGame: onTapGame,
                pendingGameId: pendingGameId
            )
        }
    }

    @ViewBuilder
    private func monthGroupedTable(allGames: [GameLog]) -> some View {
        let groups = monthGroups(allGames: allGames)
        if typeSize.isAccessibilitySize {
            LargeTextGameLog(isPitcher: isPitcher, rows: nil, groups: groups,
                             onTapGame: onTapGame, pendingGameId: pendingGameId)
        } else if isPitcher {
            PitchingGameLogTable(rows: nil, groups: groups,
                                 onTapGame: onTapGame, pendingGameId: pendingGameId)
        } else {
            BattingGameLogTable(rows: nil, groups: groups,
                                 onTapGame: onTapGame, pendingGameId: pendingGameId)
        }
    }

    private func tableMessage(systemImage: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Monthly grouping

    /// Walk `allGames` (reverse-chrono) in chronological order, pair each
    /// game with the running cumulative AVG (batters) or ERA (pitchers)
    /// through that game, group by (year, month), and compute the
    /// season-to-date totals snapshot through the end of each month for
    /// the totals row. Returns the groups in display order (most recent
    /// month first), with games inside each group in reverse-chrono order.
    private func monthGroups(allGames: [GameLog]) -> [MonthGroup] {
        let chrono = Array(allGames.reversed())

        // Walk chronologically once, accumulating the rate-stat
        // numerator/denominator components and emitting each game's
        // cumulative rate(s). Baseball Reference's game logs show the
        // rate stats (AVG/OBP/SLG/OPS, ERA) as "season-to-date through
        // this game", which is what this loop computes — not the
        // per-game H/AB or ER*9/IP.
        //
        // For batters we track the four standard slash-line components
        // and derive AVG/OBP/SLG/OPS from running totals. For pitchers
        // we just need cumulative ERA (ER × 9 / IP).
        var sumAB  = 0
        var sumH   = 0
        var sumDbl = 0
        var sumTrp = 0
        var sumHR  = 0
        var sumBB  = 0
        var sumHBP = 0
        var sumSF  = 0
        var sumIP  = 0.0
        var sumER: Int? = 0     // nil from the first game whose earned runs weren't recorded
        // Once a game leaves HBP / SF (or a double / triple) unknown, the
        // season-to-date OBP (SLG) through it and every later game is
        // unknown too — "—", never a rate on a short count (UnknownRule).
        var obpKnown = true
        var slgKnown = true
        var chronoWithCumulative: [GameWithCumulative] = []
        for g in chrono {
            if isPitcher {
                sumIP += g.IP ?? 0
                sumER = UnknownRule.plus(sumER, g.ER)
                let era: Double? = sumIP > 0 ? sumER.map { Double($0) * 9.0 / sumIP } : nil
                chronoWithCumulative.append(GameWithCumulative(
                    game: g, battingRates: .empty, cumulativeERA: era
                ))
            } else {
                sumAB  += g.AB ?? 0
                sumH   += g.H  ?? 0
                sumDbl += g.doubles ?? 0
                sumTrp += g.triples ?? 0
                sumHR  += g.HR ?? 0
                sumBB  += g.BB ?? 0
                sumHBP += g.HBP ?? 0
                sumSF  += g.SF ?? 0
                if UnknownRule.battingSum([g], "HBP", { $0.HBP }) == nil
                    || UnknownRule.battingSum([g], "SF", { $0.SF }) == nil { obpKnown = false }
                if UnknownRule.battingSum([g], "doubles", { $0.doubles }) == nil
                    || UnknownRule.battingSum([g], "triples", { $0.triples }) == nil { slgKnown = false }

                let singles = sumH - sumDbl - sumTrp - sumHR
                let avg: Double? = sumAB > 0 ? Double(sumH) / Double(sumAB) : nil
                let obpDen = sumAB + sumBB + sumHBP + sumSF
                let obp: Double? = obpKnown && obpDen > 0
                    ? Double(sumH + sumBB + sumHBP) / Double(obpDen) : nil
                let slg: Double? = slgKnown && sumAB > 0
                    ? Double(singles + 2 * sumDbl + 3 * sumTrp + 4 * sumHR) / Double(sumAB)
                    : nil
                let ops: Double? = (obp != nil && slg != nil) ? (obp! + slg!) : nil
                chronoWithCumulative.append(GameWithCumulative(
                    game: g,
                    battingRates: CumulativeBattingRates(avg: avg, obp: obp, slg: slg, ops: ops),
                    cumulativeERA: nil
                ))
            }
        }

        var buckets: [(year: Int, month: Int, games: [GameWithCumulative])] = []
        for gc in chronoWithCumulative {
            guard let ym = parseYM(gc.game.game_date) else { continue }
            if let last = buckets.last, last.year == ym.0, last.month == ym.1 {
                buckets[buckets.count - 1].games.append(gc)
            } else {
                buckets.append((ym.0, ym.1, [gc]))
            }
        }

        var out: [MonthGroup] = []
        for bucket in buckets {
            let bucketGames = bucket.games.map { $0.game }
            let monthly: WindowSnapshot = isPitcher
                ? .computePitching(games: bucketGames)
                : .computeBatting(games: bucketGames)
            out.append(MonthGroup(
                year: bucket.year,
                month: bucket.month,
                games: bucket.games.reversed(),  // reverse-chrono within month
                monthlyTotals: monthly
            ))
        }
        return out.reversed()
    }
}

// MARK: - Month section label

/// Lightweight per-month section divider — plain muted text, no capsule
/// or background. The section label only renders in the frozen pane;
/// the scrollable pane uses an equally-tall spacer (`MonthSectionSpacer`)
/// so rows below stay aligned across the two sides.
private struct MonthSectionLabel: View {
    let label: String
    var body: some View {
        Text(label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            // "September 2026" is wider than the frozen column. The other side of
            // this row is an empty spacer, so the label runs on over it.
            .fixedSize()
            .padding(.leading, 12)
            .frame(width: gameLogFrozenPaneWidth, height: monthSectionLabelHeight, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Empty spacer that occupies the same row height as `MonthSectionLabel`
/// so the scrollable pane's per-month sections start at the same Y as
/// the frozen pane's.
private struct MonthSectionSpacer: View {
    var body: some View {
        Color.clear.frame(height: monthSectionLabelHeight)
    }
}

private let monthSectionLabelHeight: CGFloat = 26

// MARK: - Month group model

private struct MonthGroup: Identifiable {
    let year: Int
    let month: Int
    /// Games in reverse-chrono order within this month, each paired with
    /// the season-to-date AVG (batters) or ERA (pitchers) through that
    /// individual game.
    let games: [GameWithCumulative]
    /// Stats summed over just this month's games — including AVG/OBP/SLG/
    /// OPS (batters) or ERA (pitchers) computed from this month's
    /// counting stats. Drives the monthly totals row.
    let monthlyTotals: WindowSnapshot

    var id: String { "\(year)-\(month)" }
}

/// Cumulative batting rate stats through a single game. Each value is
/// the full season-to-date rate up to and including that game — what
/// Baseball Reference and MLB.com show in their game-log rate columns.
private struct CumulativeBattingRates {
    let avg: Double?
    let obp: Double?
    let slg: Double?
    let ops: Double?
    static let empty = CumulativeBattingRates(avg: nil, obp: nil, slg: nil, ops: nil)
}

/// One row of the games table — the raw game paired with the cumulative
/// rate stats through that game. Filtered subset views (Last N / Custom)
/// pass the `.empty` rates / `nil` ERA so the rate columns render "—".
private struct GameWithCumulative {
    let game: GameLog
    let battingRates: CumulativeBattingRates
    let cumulativeERA: Double?
}

// MARK: - Splits column widths

// Frozen pane = label only; everything else scrolls horizontally to the
// right. Same header/cell pattern as the games table (career-table
// style frozen + scrollable split).
//
// Batting scrollable intrinsic (with 4pt h-padding per cell):
//   G 36 + AB 30 + H 26 + HR 26 + RBI 32 + BB 26 + SO 26 + SB 26 +
//   AVG 44 + OBP 44 + SLG 44 + OPS 44 = 404 → wider than screen, scrolls.
// Pitching scrollable intrinsic:
//   G 36 + IP 38 + H 26 + R 26 + ER 28 + BB 26 + SO 26 + HR 26 + ERA 44
//   = 276 → fits without scrolling on iPhone.
// Visibility note: `internal` (the default) so the Overview tab's
// Recent Games mini-table can share the same column widths — keeps
// the two surfaces visually identical without copying constants.
enum SplitsLayout {
    static let rowHeight: CGFloat = 36
    // Sized for the longest split label ("Last 30") at .caption — ~40pt
    // measured + a small slack for Dynamic Type. "Custom", "Season",
    // and the "Splits" header are all shorter and fit easily.
    static let label:     CGFloat = 48
    // Frozen-pane total width = leadingPad + label = 12 + 48 = 60pt.
    // Pinned on the VStack so a maxWidth-infinity child can't make the
    // pane claim more space inside the outer HStack.
    static let frozenPaneWidth: CGFloat = 60

    // Counting (shared)
    static let g:   CGFloat = 36
    static let ab:  CGFloat = 30
    static let h:   CGFloat = 26
    static let hr:  CGFloat = 26
    static let rbi: CGFloat = 32
    static let bb:  CGFloat = 26
    static let so:  CGFloat = 26
    static let sb:  CGFloat = 26
    // Pitching extras
    static let ip:  CGFloat = 38
    static let r:   CGFloat = 26
    static let er:  CGFloat = 28
    // Rate stats
    static let rate: CGFloat = 44
    static let era:  CGFloat = 44

    /// The scrolling columns added up, and the 4pt around each.
    static func columns(isPitcher: Bool) -> CGFloat {
        isPitcher ? g + ip + h + r + er + bb + so + hr + era
                  : g + ab + h + hr + rbi + bb + so + sb + 4 * rate
    }
    static func padding(isPitcher: Bool) -> CGFloat { 4 * (isPitcher ? 9 : 12) }
}

// MARK: - Window snapshot

/// Uniform shape consumed by both the splits table and the monthly
/// totals row. Either source (API window or local games-array agg)
/// produces one of these so the renderer doesn't branch on origin.
///
/// Visibility note: `internal` (the default) so the Overview tab's
/// Recent Games mini-table can render the same windows without
/// re-implementing the adapter or the local aggregation helpers.
struct WindowSnapshot {
    var g: Int?
    // Batting
    var ab: Int?
    var r: Int?
    var h: Int?
    var doubles: Int?
    var triples: Int?
    var tb: Int?
    var hr: Int?
    var rbi: Int?
    var bb: Int?
    var ibb: Int?
    var so: Int?
    var sb: Int?
    var cs: Int?
    var avg: Double?
    var obp: Double?
    var slg: Double?
    var ops: Double?
    // Pitching
    var ip: Double?
    var er: Int?
    var hbp: Int?
    var era: Double?
    var whip: Double?
    var kPer9: Double?

    static let empty = WindowSnapshot()

    /// Adapter from the API's GameLogWindow. The backend currently
    /// surfaces a subset of batting fields per window; the rest stay nil.
    static func from(_ window: GameLogWindow?) -> WindowSnapshot {
        WindowSnapshot(
            g: window?.G,
            ab: window?.AB,
            r: window?.R,
            h: window?.H,
            hr: window?.HR,
            rbi: window?.RBI,
            bb: window?.BB,
            so: window?.SO,
            sb: window?.SB,
            avg: window?.BA,
            obp: window?.OBP,
            slg: window?.SLG,
            ops: window?.OPS,
            ip: window?.IP,
            er: window?.ER,
            era: window?.ERA,
            whip: window?.WHIP,
            kPer9: window?.K_per9
        )
    }

    /// Aggregate batting stats over a games slice. Mirrors the backend's
    /// `_aggregate_batting_window` formula so our local custom-window
    /// numbers match what the server would have returned — its ACTIVITY
    /// RULE included (UnknownRule): a total an unknown game could change is
    /// nil ("—"), and so is every rate built on it. RBI and SO are NULL where
    /// they weren't recorded (many 1898-1915 games). AB, R, H, HR and BB are
    /// never NULL in a game log, so they sum plainly.
    static func computeBatting(games: [GameLog]) -> WindowSnapshot {
        guard !games.isEmpty else { return .empty }
        let g = games.count
        let ab  = games.reduce(0) { $0 + ($1.AB ?? 0) }
        let r   = games.reduce(0) { $0 + ($1.R ?? 0) }
        let h   = games.reduce(0) { $0 + ($1.H ?? 0) }
        let hr  = games.reduce(0) { $0 + ($1.HR ?? 0) }
        let rbi = UnknownRule.recordedSum(games, { $0.RBI })
        let bb  = games.reduce(0) { $0 + ($1.BB ?? 0) }
        let so  = UnknownRule.recordedSum(games, { $0.SO })
        let dbl = UnknownRule.battingSum(games, "doubles", { $0.doubles })
        let trp = UnknownRule.battingSum(games, "triples", { $0.triples })
        let ibb = UnknownRule.battingSum(games, "IBB", { $0.IBB })
        let sb  = UnknownRule.battingSum(games, "SB", { $0.SB })
        let cs  = UnknownRule.battingSum(games, "CS", { $0.CS })
        let hbp = UnknownRule.battingSum(games, "HBP", { $0.HBP })
        let sf  = UnknownRule.battingSum(games, "SF", { $0.SF })

        let tb: Int? = {
            guard let dbl, let trp else { return nil }
            return (h - dbl - trp - hr) + 2 * dbl + 3 * trp + 4 * hr
        }()
        let avg: Double? = ab > 0 ? Double(h) / Double(ab) : nil
        let obp: Double? = {
            guard let hbp, let sf else { return nil }
            let den = ab + bb + hbp + sf
            return den > 0 ? Double(h + bb + hbp) / Double(den) : nil
        }()
        let slg: Double? = (ab > 0 && tb != nil) ? Double(tb!) / Double(ab) : nil
        let ops: Double? = (obp != nil && slg != nil) ? (obp! + slg!) : nil

        return WindowSnapshot(
            g: g,
            ab: ab, r: r, h: h, doubles: dbl, triples: trp, tb: tb,
            hr: hr, rbi: rbi, bb: bb, ibb: ibb, so: so, sb: sb, cs: cs,
            avg: avg, obp: obp, slg: slg, ops: ops
        )
    }

    /// Aggregate pitching stats over a games slice.
    static func computePitching(games: [GameLog]) -> WindowSnapshot {
        guard !games.isEmpty else { return .empty }
        let g  = games.count
        let ip = games.reduce(0.0) { $0 + ($1.IP ?? 0) }
        let h  = games.reduce(0)   { $0 + ($1.H  ?? 0) }
        let r  = games.reduce(0)   { $0 + ($1.R  ?? 0) }
        let er = UnknownRule.recordedSum(games, { $0.ER })
        let bb = games.reduce(0)   { $0 + ($1.BB ?? 0) }
        let so = games.reduce(0)   { $0 + ($1.SO ?? 0) }
        let hr = games.reduce(0)   { $0 + ($1.HR ?? 0) }
        // Every pitching game is activity: one NULL HBP makes the total
        // unknown, and so does one NULL ER (not recorded in most 1903-1909 games).
        // IP, H, R, BB, SO and HR are never NULL in a game log.
        let hbp = UnknownRule.recordedSum(games, { $0.HBP })

        let era:    Double? = ip > 0 ? er.map { Double($0) * 9 / ip } : nil
        let whip:   Double? = ip > 0 ? Double(bb + h) / ip : nil
        let kPer9:  Double? = ip > 0 ? Double(so) * 9 / ip : nil

        return WindowSnapshot(
            g: g,
            r: r, h: h, hr: hr, bb: bb, so: so,
            ip: ip, er: er, hbp: hbp,
            era: era, whip: whip, kPer9: kPer9
        )
    }
}

/// A finished season's official earned runs, where his games add up to another
/// number or don't record one. Scorers' box scores and the league's totals often
/// disagree before 1950 (Cy Young's 1911: 3.78 official, 4.37 from the games),
/// and most 1903-1909 games have no earned runs at all. The career table prints
/// the official figure, so the Season line does too. The current season is left
/// alone: its row is a night behind the games.
struct OfficialEarnedRuns: Equatable {
    let er: Int
    let era: Double

    static func differing(from gamesER: Int?, year: Int, currentYear: Int = CurrentSeason.year,
                          in seasons: [PitcherCareerSeason]) -> OfficialEarnedRuns? {
        guard year < currentYear, let row = seasons.first(where: { $0.year == year }),
              let er = row.ER, let era = row.ERA, er != gamesER else { return nil }
        return OfficialEarnedRuns(er: er, era: era)
    }
}

// MARK: - Game table layout

// Frozen-pane layout: Date / Opp on the left stay put; the remaining
// counting + rate columns scroll horizontally. Mirrors the career
// table's split-pane structure in PlayerProfileView.
//
// Frozen-pane total width — pinned on the VStack so a child with
// .frame(maxWidth: .infinity) (e.g. MonthSectionLabel) can't make the
// pane claim half the table width inside the outer HStack.
//
//   leadingPad 12 + date 38 + opp 50 = 100pt
//
private let gameLogFrozenPaneWidth: CGFloat = 100

// Column widths for the batting game table. Result/IBB/CS are
// intentionally absent for now: Result isn't reliably populated,
// IBB/CS are still backfilling after their column was added to
// batting_gamelogs.
private enum BattingGameColumn {
    // Frozen pane: leadingPad + date + opp = 12 + 38 + 50 = 100pt.
    // Date "10/30" at .caption monospacedDigit measures ~33pt; opp
    // "vs CWS" (caption2 prefix + caption code with 4pt spacer)
    // measures ~40pt — bumped from 44→50 to keep the 3-letter team
    // code from truncating to "vs C…".
    static let date: CGFloat = 38
    static let opp:  CGFloat = 50
    static let ab:   CGFloat = 26
    static let r:    CGFloat = 24
    static let h:    CGFloat = 24
    static let tb:   CGFloat = 28
    static let dbl:  CGFloat = 26
    static let trp:  CGFloat = 26
    static let hr:   CGFloat = 26
    static let rbi:  CGFloat = 30
    static let bb:   CGFloat = 26
    static let so:   CGFloat = 26
    static let sb:   CGFloat = 26
    static let avg:  CGFloat = 44
    static let obp:  CGFloat = 44
    static let slg:  CGFloat = 44
    static let ops:  CGFloat = 44

    /// The scrolling columns added up; the padding around and after them.
    static let columns = ab + r + h + tb + dbl + trp + hr + rbi + bb + so + sb + avg + obp + slg + ops
    static let padding: CGFloat = 15 * 4 + 12
}

// Same shape for pitching. Result column is intentionally absent (not
// reliably populated yet).
private enum PitchingGameColumn {
    // Frozen pane (Date + Opp) matches the batting table's widths. DEC
    // (decision) is the first scrollable column, unique to pitching.
    static let date: CGFloat = 38
    static let opp:  CGFloat = 50
    static let dec:  CGFloat = 36
    static let ip:   CGFloat = 36
    static let h:    CGFloat = 24
    static let r:    CGFloat = 24
    static let er:   CGFloat = 26
    static let bb:   CGFloat = 26
    static let so:   CGFloat = 26
    static let hr:   CGFloat = 26
    static let hbp:  CGFloat = 30
    static let era:  CGFloat = 44

    /// The scrolling columns added up; the padding around and after them.
    static let columns = dec + ip + h + r + er + bb + so + hr + hbp + era
    static let padding: CGFloat = 10 * 4 + 12
}

/// Pitching frozen pane is wider than the shared batting width because
/// it carries the extra DEC column (the batting table has no decision,
/// so it keeps the narrower `gameLogFrozenPaneWidth`).
/// Tint for a pitcher's per-game decision in the DEC column:
/// W green, L red, S(ave) orange, H(old) blue, ND/everything else
/// secondary.
private func decisionColor(_ result: String?) -> Color {
    switch result {
    case "W": return .green
    case "L": return .red
    case "S": return Color.orange
    case "H": return Color.blue
    default:  return .secondary
    }
}

// MARK: - Batting game-log table

/// Batting game-log table — frozen Date/Opp on the left, the counting
/// and rate columns scrolling horizontally on the right. Drives either
/// a flat list (when `rows` is set, used for Last N / Custom) or the
/// season-grouped layout (when `groups` is set). Exactly one input is
/// non-nil — the caller picks based on the active filter row.
///
/// Section layout (groups mode): every month gets its own column-header
/// row above its games so the user always sees what column they're
/// looking at without scrolling back to the top.
private struct BattingGameLogTable: View {
    let rows: [GameWithCumulative]?
    let groups: [MonthGroup]?
    var onTapGame: ((GameLog) -> Void)? = nil
    var pendingGameId: String? = nil

    var body: some View {
        HStack(spacing: 0) {
            // Frozen pane.
            VStack(spacing: 0) {
                if let groups {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { gIdx, group in
                        if gIdx > 0 { Divider() }
                        MonthSectionLabel(label: monthFullName(group.month, year: group.year))
                        BattingFrozenHeader().accessibilityHidden(true)
                        Divider()
                        ForEach(Array(group.games.enumerated()), id: \.offset) { idx, gc in
                            BattingFrozenGameRow(game: gc.game, rates: gc.battingRates, alternate: !idx.isMultiple(of: 2),
                                      onTap: onTapGame,
                                      isPending: pendingGameId == gc.game.game_id)
                            if idx != group.games.indices.last { Divider().opacity(0.25) }
                        }
                        BattingFrozenMonthTotalsRow(group: group)
                    }
                }
                if let rows {
                    BattingFrozenHeader().accessibilityHidden(true)
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { idx, gc in
                        BattingFrozenGameRow(game: gc.game, rates: gc.battingRates, alternate: !idx.isMultiple(of: 2),
                                      onTap: onTapGame,
                                      isPending: pendingGameId == gc.game.game_id)
                        if idx != rows.indices.last { Divider().opacity(0.25) }
                    }
                }
            }
            .frame(width: gameLogFrozenPaneWidth)
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            // Scrollable pane — must mirror the frozen pane row-for-row
            // so heights line up across both sides.
            FilledColumns(columns: BattingGameColumn.columns,
                          padding: BattingGameColumn.padding) {
                VStack(spacing: 0) {
                    if let groups {
                        ForEach(Array(groups.enumerated()), id: \.element.id) { gIdx, group in
                            if gIdx > 0 { Divider() }
                            MonthSectionSpacer()
                            BattingScrollableHeader()
                            Divider()
                            ForEach(Array(group.games.enumerated()), id: \.offset) { idx, gc in
                                BattingScrollableGameRow(
                                    game: gc.game,
                                    rates: gc.battingRates,
                                    alternate: !idx.isMultiple(of: 2)
                                )
                                if idx != group.games.indices.last { Divider().opacity(0.25) }
                            }
                            BattingScrollableMonthTotalsRow(group: group)
                        }
                    }
                    if let rows {
                        BattingScrollableHeader()
                        Divider()
                        ForEach(Array(rows.enumerated()), id: \.offset) { idx, gc in
                            BattingScrollableGameRow(
                                game: gc.game,
                                rates: gc.battingRates,
                                alternate: !idx.isMultiple(of: 2)
                            )
                            if idx != rows.indices.last { Divider().opacity(0.25) }
                        }
                    }
                }
            }
            .accessibilityHidden(true)      // read with each game
        }
    }
}

// MARK: - The accessibility text sizes

extension WindowSnapshot {
    /// The splits table's columns, in its order.
    func splitCells(isPitcher: Bool) -> [(stat: String, value: String)] {
        isPitcher
            ? [("G", formatInt(g)), ("IP", formatIP(ip)), ("H", formatInt(h)), ("R", formatInt(r)), ("ER", formatInt(er)),
               ("BB", formatInt(bb)), ("SO", formatInt(so)), ("HR", formatInt(hr)), ("ERA", format2(era))]
            : [("G", formatInt(g)), ("AB", formatInt(ab)), ("H", formatInt(h)), ("HR", formatInt(hr)), ("RBI", formatInt(rbi)),
               ("BB", formatInt(bb)), ("SO", formatInt(so)), ("SB", formatInt(sb)), ("AVG", format3(avg)),
               ("OBP", format3(obp)), ("SLG", format3(slg)), ("OPS", format3(ops))]
    }
}

private func battingGameCells(_ g: GameLog, _ r: CumulativeBattingRates) -> [(stat: String, value: String)] {
    [("AB", formatInt(g.AB)), ("R", formatInt(g.R)), ("H", formatInt(g.H)), ("TB", formatInt(perGameTB(g))),
     ("2B", formatInt(g.doubles)), ("3B", formatInt(g.triples)), ("HR", formatInt(g.HR)), ("RBI", formatInt(g.RBI)),
     ("BB", formatInt(g.BB)), ("SO", formatInt(g.SO)), ("SB", formatInt(g.SB)), ("AVG", format3(r.avg)),
     ("OBP", format3(r.obp)), ("SLG", format3(r.slg)), ("OPS", format3(r.ops))]
}

private func pitchingGameCells(_ g: GameLog, era: Double?) -> [(stat: String, value: String)] {
    [("DEC", g.result == "ND" ? "—" : g.result ?? "—"), ("IP", formatIP(g.IP)), ("H", formatInt(g.H)), ("R", formatInt(g.R)),
     ("ER", formatInt(g.ER)), ("BB", formatInt(g.BB)), ("SO", formatInt(g.SO)), ("HR", formatInt(g.HR)),
     ("HBP", formatInt(g.HBP)), ("ERA", format2(era))]
}

/// A month's or a series' totals, over its own games only.
private func totalsCells(_ m: WindowSnapshot, games: [GameLog], isPitcher: Bool) -> [(stat: String, value: String)] {
    guard isPitcher else {
        return [("AB", formatInt(m.ab)), ("R", formatInt(m.r)), ("H", formatInt(m.h)), ("TB", formatInt(m.tb)),
                ("2B", formatInt(m.doubles)), ("3B", formatInt(m.triples)), ("HR", formatInt(m.hr)), ("RBI", formatInt(m.rbi)),
                ("BB", formatInt(m.bb)), ("SO", formatInt(m.so)), ("SB", formatInt(m.sb)), ("AVG", format3(m.avg)),
                ("OBP", format3(m.obp)), ("SLG", format3(m.slg)), ("OPS", format3(m.ops))]
    }
    let wl = UnknownRule.winLoss(games).map { "\($0.w)-\($0.l)" } ?? "—"
    return [("DEC", wl), ("IP", formatIP(m.ip)), ("H", formatInt(m.h)), ("R", formatInt(m.r)), ("ER", formatInt(m.er)),
            ("BB", formatInt(m.bb)), ("SO", formatInt(m.so)), ("HR", formatInt(m.hr)), ("HBP", formatInt(m.hbp)),
            ("ERA", format2(m.era))]
}

/// "10/2 vs NYY".
private func gameName(date: String?, homeAway: String?, opponent: String) -> String {
    let side = homeAway == "H" ? "vs " : homeAway == "A" ? "@ " : ""
    return "\(formatGameDate(date)) \(side)\(opponent)"
}

/// The regular-season log: a titled table a month, built as each is reached.
private struct LargeTextGameLog: View {
    let isPitcher: Bool
    let rows: [GameWithCumulative]?
    let groups: [MonthGroup]?
    let onTapGame: ((GameLog) -> Void)?
    let pendingGameId: String?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            if let rows { LargeTextStatTable(rows: rows.enumerated().map { tableRow($0, $1) }) }
            ForEach(groups ?? []) { group in
                Text(monthFullName(group.month, year: group.year))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                LargeTextStatTable(rows: group.games.enumerated().map { tableRow($0, $1) }
                    + [.init(id: -1, name: "\(monthShortName(group.month)) totals", detail: nil,
                             cells: totalsCells(group.monthlyTotals, games: group.games.map(\.game), isPitcher: isPitcher))])
            }
        }
        .padding(14)
    }

    private func tableRow(_ i: Int, _ gc: GameWithCumulative) -> LargeTextStatTable.Row {
        let g = gc.game
        return .init(id: i, name: gameName(date: g.game_date, homeAway: g.home_away,
                                           opponent: opponentShortCode(g.opponent, season: g.game_date.flatMap { Int($0.prefix(4)) })),
                     detail: pendingGameId != nil && pendingGameId == g.game_id ? "Opening…" : nil,
                     cells: isPitcher ? pitchingGameCells(g, era: gc.cumulativeERA) : battingGameCells(g, gc.battingRates),
                     onTap: onTapGame.map { open in { open(g) } },
                     tints: isPitcher && ["W", "L", "S", "H"].contains(g.result ?? "") ? [0: decisionColor(g.result)] : [:],
                     bold: false)
    }
}

/// The postseason log: a titled table a series.
private struct LargeTextPostseasonLog<Row>: View {
    let isPitcher: Bool
    let series: [PostseasonGameRows.Series<Row>]
    let line: (Row) -> PostseasonGameLine & HasGameLog
    let cells: (Row) -> [(stat: String, value: String)]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(Array(series.enumerated()), id: \.offset) { _, s in
                Text(s.label).font(.headline).accessibilityAddTraits(.isHeader)
                LargeTextStatTable(rows: s.rows.enumerated().map { i, row in
                    let l = line(row)
                    return .init(id: i, name: gameName(date: l.date, homeAway: l.homeAway, opponent: s.opponentCode),
                                 detail: "\(l.seriesGameLabel) · \(l.resultLabel)", cells: cells(row), bold: false)
                } + [.init(id: -1, name: "\(s.shortName) totals", detail: "\(s.rows.count) G",
                           cells: totalsCells(s.totals, games: s.rows.map { line($0).asGameLog }, isPitcher: isPitcher))])
            }
        }
        .padding(14)
    }
}

private struct BattingFrozenHeader: View {
    var body: some View {
        HStack(spacing: 0) {
            Text("Date").columnWidth(BattingGameColumn.date, alignment: .leading)
            Text("Opp") .columnWidth(BattingGameColumn.opp, alignment: .leading)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
    }
}

private struct BattingScrollableHeader: View {
    var body: some View {
        HStack(spacing: 0) {
            Text("AB") .columnWidth(BattingGameColumn.ab, alignment: .trailing).padding(.horizontal, 2)
            Text("R")  .columnWidth(BattingGameColumn.r, alignment: .trailing).padding(.horizontal, 2)
            Text("H")  .columnWidth(BattingGameColumn.h, alignment: .trailing).padding(.horizontal, 2)
            Text("TB") .columnWidth(BattingGameColumn.tb, alignment: .trailing).padding(.horizontal, 2)
            Text("2B") .columnWidth(BattingGameColumn.dbl, alignment: .trailing).padding(.horizontal, 2)
            Text("3B") .columnWidth(BattingGameColumn.trp, alignment: .trailing).padding(.horizontal, 2)
            Text("HR") .columnWidth(BattingGameColumn.hr, alignment: .trailing).padding(.horizontal, 2)
            Text("RBI").columnWidth(BattingGameColumn.rbi, alignment: .trailing).padding(.horizontal, 2)
            Text("BB") .columnWidth(BattingGameColumn.bb, alignment: .trailing).padding(.horizontal, 2)
            Text("SO") .columnWidth(BattingGameColumn.so, alignment: .trailing).padding(.horizontal, 2)
            Text("SB") .columnWidth(BattingGameColumn.sb, alignment: .trailing).padding(.horizontal, 2)
            Text("AVG").columnWidth(BattingGameColumn.avg, alignment: .trailing).padding(.horizontal, 2)
            Text("OBP").columnWidth(BattingGameColumn.obp, alignment: .trailing).padding(.horizontal, 2)
            Text("SLG").columnWidth(BattingGameColumn.slg, alignment: .trailing).padding(.horizontal, 2)
            Text("OPS").columnWidth(BattingGameColumn.ops, alignment: .trailing).padding(.horizontal, 2)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
    }
}

private struct BattingFrozenGameRow: View {
    let game: GameLog
    let rates: CumulativeBattingRates
    let alternate: Bool
    /// Non-nil when this stack can open a box score.
    var onTap: ((GameLog) -> Void)? = nil
    /// True while this row's game is being resolved.
    var isPending: Bool = false

    private var spoken: String { SpokenStats.game(date: game.game_date, homeAway: game.home_away, opponent: SpokenStats.club(game.opponent)) }
    private var line: String { SpokenStats.line(battingGameCells(game, rates)) }

    var body: some View {
        // NO VISUAL AFFORDANCE, AND THAT IS THE HOUSE PATTERN RATHER THAN AN
        // OVERSIGHT. Box-score player names are a Button with
        // `.buttonStyle(.plain)` and no tint or underline; RosterSheet wraps a
        // row in `NavigationLink` and renders the NON-tappable branch
        // identically. Nothing in this app signals tappability, so a game-log
        // row that underlined itself would read as a different kind of thing.
        //
        // AND THERE IS NO ROOM FOR A CHEVRON ANYWAY. The frozen pane is exactly
        // 100pt - 12 lead + 38 date + 50 opp - and `opp` was already widened
        // 44 to 50 to stop "vs CWS" truncating. An affordance here costs either
        // that fix or 12pt of the scrollable side, on both tables.
        Group {
            if let onTap {
                Button { onTap(game) } label: { content }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("gameLogs.row")
                    .spokenLabel(isPending ? "Opening" : spoken, line)
                    .accessibilityHint("Opens the box score")
            } else {
                content.spokenRow(spoken, line)
            }
        }
    }

    /// The date, or a spinner while this row's game is being resolved.
    ///
    /// The spinner is NOT an affordance — it is feedback that a tap landed,
    /// which no existing pattern in the app covers because every other
    /// tappable row pushes instantly and this one fetches first. It sits
    /// INSIDE the date's existing frame, so the pane width and the row height
    /// are untouched and the frozen and scrollable panes stay aligned.
    @ViewBuilder
    private var dateCell: some View {
        if isPending {
            ProgressView().controlSize(.mini)
        } else {
            Text(formatGameDate(game.game_date))
        }
    }

    private var content: some View {
        HStack(spacing: 0) {
            dateCell
                .columnWidth(BattingGameColumn.date, alignment: .leading)
                .monospacedDigit()
            opponentLabel(game)
                .columnWidth(BattingGameColumn.opp, alignment: .leading)
        }
        .font(.caption)
        .padding(.leading, 12)
        .padding(.vertical, 7)
        .frame(height: 30)
        .contentShape(Rectangle())
        // No zebra striping — the hairline dividers between rows carry
        // the separation, matching the career tables. `alternate` is
        // kept in the row signature so call sites stay stable.
        .background(Color.clear)
    }
}

private struct BattingScrollableGameRow: View {
    let game: GameLog
    let rates: CumulativeBattingRates
    let alternate: Bool
    var body: some View {
        HStack(spacing: 0) {
            Text(formatInt(game.AB))        .columnWidth(BattingGameColumn.ab, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.R))         .columnWidth(BattingGameColumn.r, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.H))         .columnWidth(BattingGameColumn.h, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(perGameTB(game))).columnWidth(BattingGameColumn.tb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.doubles))   .columnWidth(BattingGameColumn.dbl, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.triples))   .columnWidth(BattingGameColumn.trp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.HR))        .columnWidth(BattingGameColumn.hr, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.RBI))       .columnWidth(BattingGameColumn.rbi, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.BB))        .columnWidth(BattingGameColumn.bb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.SO))        .columnWidth(BattingGameColumn.so, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.SB))        .columnWidth(BattingGameColumn.sb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format3(rates.avg))        .columnWidth(BattingGameColumn.avg, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format3(rates.obp))        .columnWidth(BattingGameColumn.obp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format3(rates.slg))        .columnWidth(BattingGameColumn.slg, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format3(rates.ops))        .columnWidth(BattingGameColumn.ops, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
        }
        .font(.caption)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .frame(height: 30)
        // No zebra striping — the hairline dividers between rows carry
        // the separation, matching the career tables. `alternate` is
        // kept in the row signature so call sites stay stable.
        .background(Color.clear)
    }
}

private struct BattingFrozenMonthTotalsRow: View {
    let group: MonthGroup
    var body: some View {
        HStack(spacing: 0) {
            Text(monthShortName(group.month))
                .columnWidth(BattingGameColumn.date, alignment: .leading)
            Text("")
                .columnWidth(BattingGameColumn.opp, alignment: .leading)
        }
        .font(.caption.weight(.semibold))
        .padding(.leading, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
        .spokenRow("\(monthFullName(group.month, year: group.year)) totals",
                   SpokenStats.line(totalsCells(group.monthlyTotals, games: group.games.map(\.game), isPitcher: false)))
    }
}

private struct BattingScrollableMonthTotalsRow: View {
    let group: MonthGroup
    var body: some View {
        let m = group.monthlyTotals
        HStack(spacing: 0) {
            Text(formatInt(m.ab))     .columnWidth(BattingGameColumn.ab, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.r))      .columnWidth(BattingGameColumn.r, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.h))      .columnWidth(BattingGameColumn.h, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.tb))     .columnWidth(BattingGameColumn.tb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.doubles)).columnWidth(BattingGameColumn.dbl, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.triples)).columnWidth(BattingGameColumn.trp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.hr))     .columnWidth(BattingGameColumn.hr, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.rbi))    .columnWidth(BattingGameColumn.rbi, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.bb))     .columnWidth(BattingGameColumn.bb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.so))     .columnWidth(BattingGameColumn.so, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.sb))     .columnWidth(BattingGameColumn.sb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            // Rates computed from this month's counting stats only — not
            // season-to-date through the month.
            Text(format3(m.avg)).columnWidth(BattingGameColumn.avg, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format3(m.obp)).columnWidth(BattingGameColumn.obp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format3(m.slg)).columnWidth(BattingGameColumn.slg, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format3(m.ops)).columnWidth(BattingGameColumn.ops, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
        }
        .font(.caption.weight(.semibold))
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Pitching game-log table

/// Pitching equivalent of `BattingGameLogTable`. Same per-month
/// section-label + repeated-column-header pattern as batting.
private struct PitchingGameLogTable: View {
    let rows: [GameWithCumulative]?
    let groups: [MonthGroup]?
    var onTapGame: ((GameLog) -> Void)? = nil
    var pendingGameId: String? = nil

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let groups {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { gIdx, group in
                        if gIdx > 0 { Divider() }
                        MonthSectionLabel(label: monthFullName(group.month, year: group.year))
                        PitchingFrozenHeader().accessibilityHidden(true)
                        Divider()
                        ForEach(Array(group.games.enumerated()), id: \.offset) { idx, gc in
                            PitchingFrozenGameRow(game: gc.game, cumulativeERA: gc.cumulativeERA, alternate: !idx.isMultiple(of: 2),
                                      onTap: onTapGame,
                                      isPending: pendingGameId == gc.game.game_id)
                            if idx != group.games.indices.last { Divider().opacity(0.25) }
                        }
                        PitchingFrozenMonthTotalsRow(group: group)
                    }
                }
                if let rows {
                    PitchingFrozenHeader().accessibilityHidden(true)
                    Divider()
                    ForEach(Array(rows.enumerated()), id: \.offset) { idx, gc in
                        PitchingFrozenGameRow(game: gc.game, cumulativeERA: gc.cumulativeERA, alternate: !idx.isMultiple(of: 2),
                                      onTap: onTapGame,
                                      isPending: pendingGameId == gc.game.game_id)
                        if idx != rows.indices.last { Divider().opacity(0.25) }
                    }
                }
            }
            .frame(width: gameLogFrozenPaneWidth)
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            FilledColumns(columns: PitchingGameColumn.columns,
                          padding: PitchingGameColumn.padding) {
                VStack(spacing: 0) {
                    if let groups {
                        ForEach(Array(groups.enumerated()), id: \.element.id) { gIdx, group in
                            if gIdx > 0 { Divider() }
                            MonthSectionSpacer()
                            PitchingScrollableHeader()
                            Divider()
                            ForEach(Array(group.games.enumerated()), id: \.offset) { idx, gc in
                                PitchingScrollableGameRow(
                                    game: gc.game,
                                    cumulativeERA: gc.cumulativeERA,
                                    alternate: !idx.isMultiple(of: 2)
                                )
                                if idx != group.games.indices.last { Divider().opacity(0.25) }
                            }
                            PitchingScrollableMonthTotalsRow(group: group)
                        }
                    }
                    if let rows {
                        PitchingScrollableHeader()
                        Divider()
                        ForEach(Array(rows.enumerated()), id: \.offset) { idx, gc in
                            PitchingScrollableGameRow(
                                game: gc.game,
                                cumulativeERA: gc.cumulativeERA,
                                alternate: !idx.isMultiple(of: 2)
                            )
                            if idx != rows.indices.last { Divider().opacity(0.25) }
                        }
                    }
                }
            }
            .accessibilityHidden(true)      // read with each game
        }
    }
}

private struct PitchingFrozenHeader: View {
    var body: some View {
        HStack(spacing: 0) {
            Text("Date").columnWidth(PitchingGameColumn.date, alignment: .leading)
            Text("Opp") .columnWidth(PitchingGameColumn.opp, alignment: .leading)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.leading, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
    }
}

private struct PitchingScrollableHeader: View {
    var body: some View {
        HStack(spacing: 0) {
            Text("DEC").columnWidth(PitchingGameColumn.dec, alignment: .center).padding(.horizontal, 2)
            Text("IP") .columnWidth(PitchingGameColumn.ip, alignment: .trailing).padding(.horizontal, 2)
            Text("H")  .columnWidth(PitchingGameColumn.h, alignment: .trailing).padding(.horizontal, 2)
            Text("R")  .columnWidth(PitchingGameColumn.r, alignment: .trailing).padding(.horizontal, 2)
            Text("ER") .columnWidth(PitchingGameColumn.er, alignment: .trailing).padding(.horizontal, 2)
            Text("BB") .columnWidth(PitchingGameColumn.bb, alignment: .trailing).padding(.horizontal, 2)
            Text("SO") .columnWidth(PitchingGameColumn.so, alignment: .trailing).padding(.horizontal, 2)
            Text("HR") .columnWidth(PitchingGameColumn.hr, alignment: .trailing).padding(.horizontal, 2)
            Text("HBP").columnWidth(PitchingGameColumn.hbp, alignment: .trailing).padding(.horizontal, 2)
            Text("ERA").columnWidth(PitchingGameColumn.era, alignment: .trailing).padding(.horizontal, 2)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
    }
}

private struct PitchingFrozenGameRow: View {
    let game: GameLog
    let cumulativeERA: Double?
    let alternate: Bool
    /// Non-nil when this stack can open a box score.
    var onTap: ((GameLog) -> Void)? = nil
    /// True while this row's game is being resolved.
    var isPending: Bool = false

    private var spoken: String { SpokenStats.game(date: game.game_date, homeAway: game.home_away, opponent: SpokenStats.club(game.opponent)) }
    private var line: String { SpokenStats.line(pitchingGameCells(game, era: cumulativeERA)) }

    var body: some View {
        // NO VISUAL AFFORDANCE, AND THAT IS THE HOUSE PATTERN RATHER THAN AN
        // OVERSIGHT. Box-score player names are a Button with
        // `.buttonStyle(.plain)` and no tint or underline; RosterSheet wraps a
        // row in `NavigationLink` and renders the NON-tappable branch
        // identically. Nothing in this app signals tappability, so a game-log
        // row that underlined itself would read as a different kind of thing.
        //
        // AND THERE IS NO ROOM FOR A CHEVRON ANYWAY. The frozen pane is exactly
        // 100pt - 12 lead + 38 date + 50 opp - and `opp` was already widened
        // 44 to 50 to stop "vs CWS" truncating. An affordance here costs either
        // that fix or 12pt of the scrollable side, on both tables.
        Group {
            if let onTap {
                Button { onTap(game) } label: { content }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("gameLogs.row")
                    .spokenLabel(isPending ? "Opening" : spoken, line)
                    .accessibilityHint("Opens the box score")
            } else {
                content.spokenRow(spoken, line)
            }
        }
    }

    /// The date, or a spinner while this row's game is being resolved.
    ///
    /// The spinner is NOT an affordance — it is feedback that a tap landed,
    /// which no existing pattern in the app covers because every other
    /// tappable row pushes instantly and this one fetches first. It sits
    /// INSIDE the date's existing frame, so the pane width and the row height
    /// are untouched and the frozen and scrollable panes stay aligned.
    @ViewBuilder
    private var dateCell: some View {
        if isPending {
            ProgressView().controlSize(.mini)
        } else {
            Text(formatGameDate(game.game_date))
        }
    }

    private var content: some View {
        HStack(spacing: 0) {
            dateCell
                .columnWidth(PitchingGameColumn.date, alignment: .leading)
                .monospacedDigit()
            opponentLabel(game)
                .columnWidth(PitchingGameColumn.opp, alignment: .leading)
        }
        .font(.caption)
        .padding(.leading, 12)
        .padding(.vertical, 7)
        .frame(height: 30)
        .contentShape(Rectangle())
        // No zebra striping — the hairline dividers between rows carry
        // the separation, matching the career tables. `alternate` is
        // kept in the row signature so call sites stay stable.
        .background(Color.clear)
    }
}

private struct PitchingScrollableGameRow: View {
    let game: GameLog
    let cumulativeERA: Double?
    let alternate: Bool
    var body: some View {
        HStack(spacing: 0) {
            Text(game.result == "ND" || game.result == nil ? "—" : game.result!)
                .columnWidth(PitchingGameColumn.dec, alignment: .center)
                .foregroundStyle(decisionColor(game.result))
                .padding(.horizontal, 2)
            Text(formatIP(game.IP)) .columnWidth(PitchingGameColumn.ip, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.H)) .columnWidth(PitchingGameColumn.h, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.R)) .columnWidth(PitchingGameColumn.r, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.ER)).columnWidth(PitchingGameColumn.er, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.BB)).columnWidth(PitchingGameColumn.bb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.SO)).columnWidth(PitchingGameColumn.so, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.HR)).columnWidth(PitchingGameColumn.hr, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(game.HBP)).columnWidth(PitchingGameColumn.hbp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(format2(cumulativeERA)).columnWidth(PitchingGameColumn.era, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
        }
        .font(.caption)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .frame(height: 30)
        // No zebra striping — the hairline dividers between rows carry
        // the separation, matching the career tables. `alternate` is
        // kept in the row signature so call sites stay stable.
        .background(Color.clear)
    }
}

private struct PitchingFrozenMonthTotalsRow: View {
    let group: MonthGroup
    var body: some View {
        HStack(spacing: 0) {
            Text(monthShortName(group.month))
                .columnWidth(PitchingGameColumn.date, alignment: .leading)
            Text("")
                .columnWidth(PitchingGameColumn.opp, alignment: .leading)
        }
        .font(.caption.weight(.semibold))
        .padding(.leading, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
        .spokenRow("\(monthFullName(group.month, year: group.year)) totals",
                   SpokenStats.line(totalsCells(group.monthlyTotals, games: group.games.map(\.game), isPitcher: true)))
    }
}

private struct PitchingScrollableMonthTotalsRow: View {
    let group: MonthGroup
    var body: some View {
        let m = group.monthlyTotals
        let games = group.games.map(\.game)
        // "—" when a game's decision is unknown (balldontlie didn't ship it).
        let wl = UnknownRule.winLoss(games).map { "\($0.w)-\($0.l)" } ?? "—"
        HStack(spacing: 0) {
            Text(wl)  .columnWidth(PitchingGameColumn.dec, alignment: .center).monospacedDigit().padding(.horizontal, 2)
            Text(formatIP(m.ip))     .columnWidth(PitchingGameColumn.ip, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.h))     .columnWidth(PitchingGameColumn.h, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.r))     .columnWidth(PitchingGameColumn.r, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.er))    .columnWidth(PitchingGameColumn.er, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.bb))    .columnWidth(PitchingGameColumn.bb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.so))    .columnWidth(PitchingGameColumn.so, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.hr))    .columnWidth(PitchingGameColumn.hr, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatInt(m.hbp))   .columnWidth(PitchingGameColumn.hbp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            // ERA from this month's ER × 9 / IP only — not cumulative.
            Text(format2(m.era))
                .columnWidth(PitchingGameColumn.era, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
        }
        .font(.caption.weight(.semibold))
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .frame(height: 32)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Postseason game logs

/// Game Logs' two scopes. The switch shows only for a side with a postseason.
enum GameLogScope: String, CaseIterable, Identifiable {
    case regular, postseason
    var id: String { rawValue }
    var label: String { self == .regular ? "Regular Season" : "Postseason" }
}

@MainActor
final class PostseasonGameLogsViewModel: ObservableObject {
    @Published var logs: PostseasonGameLogs?
    @Published var isLoading = false
    @Published var error: String?
    private let playerId: Int
    private let api: APIClient

    init(playerId: Int, api: APIClient = .shared) {
        self.playerId = playerId
        self.api = api
    }

    func load(season: Int) async {
        isLoading = true
        error = nil
        do {
            logs = try await api.getPlayerPostseasonGameLogs(playerId: playerId, season: season)
        } catch {
            self.error = error.localizedDescription
            logs = nil
        }
        isLoading = false
    }
}

/// One postseason's games: a season picker over the postseasons he played,
/// then the table — newest game first like the regular log, rates to date
/// through each game.
private struct PostseasonGameLogsSection: View {
    let playerId: Int
    let isPitcher: Bool
    /// Newest first.
    let seasons: [Int]
    /// His postseason record, for each series' state in the group labels.
    let record: PlayerPostseason?
    @Binding var year: Int
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var vm: PostseasonGameLogsViewModel

    init(playerId: Int, isPitcher: Bool, seasons: [Int], record: PlayerPostseason?, year: Binding<Int>) {
        self.playerId = playerId
        self.isPitcher = isPitcher
        self.seasons = seasons
        self.record = record
        self._year = year
        _vm = StateObject(wrappedValue: PostseasonGameLogsViewModel(playerId: playerId))
    }

    /// `year` when he played that postseason, else his latest.
    private var season: Int { seasons.contains(year) ? year : (seasons.first ?? year) }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("Postseason")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Spacer(minLength: 0)
                Picker("Postseason", selection: Binding(get: { season }, set: { year = $0 })) {
                    ForEach(seasons, id: \.self) { Text(String($0)).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 4)
            table
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        }
        .task(id: season) { await vm.load(season: season) }
    }

    @ViewBuilder
    private var table: some View {
        let current = vm.logs?.season == season ? vm.logs : nil
        if let current, isPitcher, let lines = current.pitching, !lines.isEmpty {
            let series = PostseasonGameRows.pitchingSeries(
                lines, records: PostseasonGameRows.records(record?.pitching?.seasons.first { $0.season == season }))
            if typeSize.isAccessibilitySize {
                LargeTextPostseasonLog(isPitcher: true, series: series, line: { $0.line },
                                       cells: { pitchingGameCells($0.line.asGameLog, era: $0.era) })
            } else {
                PostseasonPitchingGameTable(series: series)
            }
        } else if let current, !isPitcher, let lines = current.batting, !lines.isEmpty {
            let series = PostseasonGameRows.battingSeries(
                lines, records: PostseasonGameRows.records(record?.batting?.seasons.first { $0.season == season }))
            if typeSize.isAccessibilitySize {
                LargeTextPostseasonLog(isPitcher: false, series: series, line: { $0.line },
                                       cells: { battingGameCells($0.line.asGameLog, .init(avg: $0.avg, obp: $0.obp, slg: $0.slg, ops: $0.ops)) })
            } else {
                PostseasonBattingGameTable(series: series)
            }
        } else if current == nil && vm.error == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 140)
        } else {
            VStack(spacing: 8) {
                Image(systemName: vm.error == nil ? "list.bullet.rectangle.portrait" : "exclamationmark.triangle")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text(vm.error ?? "No postseason games in \(String(season))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }
}

/// Postseason lines paired with rates to date through each game, newest first.
enum PostseasonGameRows {
    struct Batting: Identifiable {
        let line: PostseasonBattingGameLine
        let avg, obp, slg, ops: Double?
        var id: String { line.gameId }
    }

    struct Pitching: Identifiable {
        let line: PostseasonPitchingGameLine
        let era: Double?
        var id: String { line.gameId }
    }

    /// `lines` arrive oldest first (the endpoint's order).
    static func batting(_ lines: [PostseasonBattingGameLine]) -> [Batting] {
        var ab = 0, h = 0, tb = 0, bb = 0, hbp = 0, sf = 0
        var out: [Batting] = []
        for l in lines {
            ab += l.AB; h += l.H; bb += l.BB; hbp += l.HBP; sf += l.SF
            tb += l.H + l.doubles + 2 * l.triples + 3 * l.HR
            let avg: Double? = ab > 0 ? Double(h) / Double(ab) : nil
            let obpDen = ab + bb + hbp + sf
            let obp: Double? = obpDen > 0 ? Double(h + bb + hbp) / Double(obpDen) : nil
            let slg: Double? = ab > 0 ? Double(tb) / Double(ab) : nil
            let ops: Double? = (obp != nil && slg != nil) ? obp! + slg! : nil
            out.append(Batting(line: l, avg: avg, obp: obp, slg: slg, ops: ops))
        }
        return out.reversed()
    }

    static func pitching(_ lines: [PostseasonPitchingGameLine]) -> [Pitching] {
        var outs = 0, er = 0
        var out: [Pitching] = []
        for l in lines {
            outs += l.outs; er += l.ER
            out.append(Pitching(line: l, era: outs > 0 ? Double(er) * 27 / Double(outs) : nil))
        }
        return out.reversed()
    }
}

// MARK: - Postseason series (the log's groups)

extension PostseasonGameRows {
    /// One series of his: the games he played in it (newest first) and his
    /// totals over them — rates from the SUMMED counts (innings from outs),
    /// never averaged. `record` is the series' state from his postseason
    /// record (`/players/{id}/postseason`), nil when it isn't known.
    struct Series<Row> {
        let round: String
        let roundName: String
        let opponent: String?
        let opponentName: String?
        let record: PostseasonRoundSeries?
        let rows: [Row]
        let totals: WindowSnapshot
        let season: Int?

        var opponentCode: String { opponentShortCode(opponentName.flatMap { mlbTeamShortCode[$0] } ?? opponent, season: season) }
        /// "ALDS vs NYY", "WS vs BOS" — the short round name, so it fits the
        /// frozen pane ("World Series vs BOS" does not).
        var title: String { "\(shortName) vs \(opponentCode)" }
        /// "ALDS vs NYY · Won 3-2" (no state when unknown).
        var label: String { record.map { "\(title) · \($0.summary)" } ?? title }
        /// "ALDS", "WS" — the subtotal row's name.
        var shortName: String { postseasonSeriesGameLabel(round: round, roundName: roundName, gameNumber: nil) }
    }

    /// Series records keyed by round + opponent, from his postseason record's season line.
    static func records<T>(_ line: PostseasonSeasonLine<T>?) -> [String: PostseasonRoundSeries] {
        Dictionary((line?.rounds ?? []).map { ("\($0.round)|\($0.opponent)", $0.series) }, uniquingKeysWith: { a, _ in a })
    }

    static func battingSeries(_ lines: [PostseasonBattingGameLine],
                              records: [String: PostseasonRoundSeries]) -> [Series<Batting>] {
        group(batting(lines), line: \.line, records: records) { .computeBatting(games: $0) }
    }

    static func pitchingSeries(_ lines: [PostseasonPitchingGameLine],
                               records: [String: PostseasonRoundSeries]) -> [Series<Pitching>] {
        group(pitching(lines), line: \.line, records: records) { .computePitching(games: $0) }
    }

    /// `rows` newest first -> series newest first, rows within newest first.
    private static func group<Row, L: PostseasonGameLine & HasGameLog>(
        _ rows: [Row], line: KeyPath<Row, L>, records: [String: PostseasonRoundSeries],
        totals: ([GameLog]) -> WindowSnapshot) -> [Series<Row>] {
        var order: [String] = []
        var byKey: [String: [Row]] = [:]
        for r in rows {
            let l = r[keyPath: line]
            let key = "\(l.round)|\(l.opponent ?? "")"
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(r)
        }
        return order.map { key in
            let rs = byKey[key]!
            let first = rs[0][keyPath: line]
            return Series(round: first.round, roundName: first.roundName, opponent: first.opponent,
                          opponentName: first.opponentName, record: records[key], rows: rs,
                          totals: totals(rs.map { $0[keyPath: line].asGameLog }),
                          season: first.date.flatMap { Int($0.prefix(4)) })
        }
    }
}

/// A postseason line the regular log's cells can render.
protocol HasGameLog {
    var asGameLog: GameLog { get }
}
extension PostseasonBattingGameLine: HasGameLog {}
extension PostseasonPitchingGameLine: HasGameLog {}

/// A series' two-line label in the frozen pane ("ALDS vs NYY" / "Won 3-2"),
/// and the equal-height spacer on the scrolling side.
private let seriesLabelHeight: CGFloat = 40

private struct SeriesSectionLabel: View {
    let title: String
    let state: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).lineLimit(1).minimumScaleFactor(0.7)
            if let state { Text(state).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7) }
        }
        .font(.caption.weight(.semibold))
        .padding(.leading, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: seriesLabelHeight)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The two columns a postseason game adds, first on the scrolling side:
/// "ALDS G3" and "W 8-5".
private enum PostseasonGameColumn {
    static let game:   CGFloat = 58
    static let result: CGFloat = 50
    static let columns = game + result
    static let padding: CGFloat = 2 * 4 + 12
}

/// "vs NYY" / "@ PHI" from a postseason line: the opponent's full name
/// through the regular log's short codes, else the stored code.
private func postseasonOpponentLabel(_ line: PostseasonGameLine) -> some View {
    HStack(spacing: 4) {
        if line.homeAway == "H" {
            Text("vs").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        } else if line.homeAway == "A" {
            Text("@").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
        Text(opponentShortCode(line.opponentName.flatMap { mlbTeamShortCode[$0] } ?? line.opponent, season: line.date.flatMap { Int($0.prefix(4)) }))
            .lineLimit(1)
    }
}

/// "World Series Game 3, October 27, at Los Angeles Dodgers, won 6 and 5".
private func postseasonSpokenGame(_ line: PostseasonGameLine) -> String {
    let result = line.resultLabel.hasPrefix("W ") ? "won " + SpokenStats.record(String(line.resultLabel.dropFirst(2)))
        : line.resultLabel.hasPrefix("L ") ? "lost " + SpokenStats.record(String(line.resultLabel.dropFirst(2))) : line.resultLabel
    return [line.seriesGameLabel, SpokenStats.game(date: line.date, homeAway: line.homeAway,
                                                   opponent: line.opponentName ?? SpokenStats.club(line.opponent)), result]
        .filter { $0 != "—" }.joined(separator: ", ")
}

/// The frozen Date / Opp cells — the regular log's pane at its widths.
private func postseasonFrozenCells(_ line: PostseasonGameLine) -> some View {
    HStack(spacing: 0) {
        Text(formatGameDate(line.date))
            .columnWidth(BattingGameColumn.date, alignment: .leading)
            .monospacedDigit()
        postseasonOpponentLabel(line)
            .columnWidth(BattingGameColumn.opp, alignment: .leading)
    }
    .font(.caption)
    .padding(.leading, 12)
    .padding(.vertical, 7)
    .frame(height: 30)
}

/// Game + Result, the leading scrolling cells.
private func postseasonGameCells(_ line: PostseasonGameLine) -> some View {
    // One HStack, not a Group: a Group would pad and paint each cell separately.
    HStack(spacing: 0) {
        Text(line.seriesGameLabel)
            .columnWidth(PostseasonGameColumn.game, alignment: .leading)
            .padding(.horizontal, 2)
        Text(line.resultLabel)
            .columnWidth(PostseasonGameColumn.result, alignment: .leading)
            .foregroundStyle(line.result == "W" ? Color.green : line.result == "L" ? Color.red : .secondary)
            .monospacedDigit()
            .padding(.horizontal, 2)
    }
    .font(.caption)
    .lineLimit(1)
    .minimumScaleFactor(0.6)
    .padding(.leading, 12)
}

private struct PostseasonBattingGameTable: View {
    let series: [PostseasonGameRows.Series<PostseasonGameRows.Batting>]

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(series.enumerated()), id: \.offset) { sIdx, s in
                    if sIdx > 0 { Divider() }
                    SeriesSectionLabel(title: s.title, state: s.record?.summary)
                    BattingFrozenHeader().accessibilityHidden(true)
                    Divider()
                    ForEach(Array(s.rows.enumerated()), id: \.element.id) { idx, row in
                        postseasonFrozenCells(row.line)
                            .spokenRow(postseasonSpokenGame(row.line), SpokenStats.line(battingGameCells(row.line.asGameLog, .init(avg: row.avg, obp: row.obp, slg: row.slg, ops: row.ops))))
                        if idx != s.rows.indices.last { Divider().opacity(0.25) }
                    }
                    postseasonSubtotalFrozen(s.shortName)
                        .spokenRow("\(s.shortName) totals, \(SpokenStats.phrase("G", String(s.rows.count)) ?? "")",
                                   SpokenStats.line(totalsCells(s.totals, games: s.rows.map { $0.line.asGameLog }, isPitcher: false)))
                }
            }
            .frame(width: gameLogFrozenPaneWidth)
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            // The regular log's own header, row and monthly-totals row,
            // unchanged, with the two postseason cells in front.
            FilledColumns(columns: BattingGameColumn.columns + PostseasonGameColumn.columns,
                          padding: BattingGameColumn.padding + PostseasonGameColumn.padding) {
                VStack(spacing: 0) {
                    ForEach(Array(series.enumerated()), id: \.offset) { sIdx, s in
                        if sIdx > 0 { Divider() }
                        Color.clear.frame(height: seriesLabelHeight)
                        HStack(spacing: 0) {
                            postseasonGameHeaderCells
                            BattingScrollableHeader()
                        }
                        Divider()
                        ForEach(Array(s.rows.enumerated()), id: \.element.id) { idx, row in
                            HStack(spacing: 0) {
                                postseasonGameCells(row.line)
                                BattingScrollableGameRow(
                                    game: row.line.asGameLog,
                                    rates: CumulativeBattingRates(avg: row.avg, obp: row.obp, slg: row.slg, ops: row.ops),
                                    alternate: false)
                            }
                            if idx != s.rows.indices.last { Divider().opacity(0.25) }
                        }
                        HStack(spacing: 0) {
                            postseasonSubtotalCells(games: s.rows.count)
                            BattingScrollableMonthTotalsRow(group: s.asMonthGroup)
                        }
                    }
                }
            }
            .accessibilityHidden(true)      // read with each game
        }
    }
}

private struct PostseasonPitchingGameTable: View {
    let series: [PostseasonGameRows.Series<PostseasonGameRows.Pitching>]

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(series.enumerated()), id: \.offset) { sIdx, s in
                    if sIdx > 0 { Divider() }
                    SeriesSectionLabel(title: s.title, state: s.record?.summary)
                    PitchingFrozenHeader().accessibilityHidden(true)
                    Divider()
                    ForEach(Array(s.rows.enumerated()), id: \.element.id) { idx, row in
                        postseasonFrozenCells(row.line)
                            .spokenRow(postseasonSpokenGame(row.line), SpokenStats.line(pitchingGameCells(row.line.asGameLog, era: row.era)))
                        if idx != s.rows.indices.last { Divider().opacity(0.25) }
                    }
                    postseasonSubtotalFrozen(s.shortName)
                        .spokenRow("\(s.shortName) totals, \(SpokenStats.phrase("G", String(s.rows.count)) ?? "")",
                                   SpokenStats.line(totalsCells(s.totals, games: s.rows.map { $0.line.asGameLog }, isPitcher: true)))
                }
            }
            .frame(width: gameLogFrozenPaneWidth)
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            FilledColumns(columns: PitchingGameColumn.columns + PostseasonGameColumn.columns,
                          padding: PitchingGameColumn.padding + PostseasonGameColumn.padding) {
                VStack(spacing: 0) {
                    ForEach(Array(series.enumerated()), id: \.offset) { sIdx, s in
                        if sIdx > 0 { Divider() }
                        Color.clear.frame(height: seriesLabelHeight)
                        HStack(spacing: 0) {
                            postseasonGameHeaderCells
                            PitchingScrollableHeader()
                        }
                        Divider()
                        ForEach(Array(s.rows.enumerated()), id: \.element.id) { idx, row in
                            HStack(spacing: 0) {
                                postseasonGameCells(row.line)
                                PitchingScrollableGameRow(game: row.line.asGameLog, cumulativeERA: row.era, alternate: false)
                            }
                            if idx != s.rows.indices.last { Divider().opacity(0.25) }
                        }
                        HStack(spacing: 0) {
                            postseasonSubtotalCells(games: s.rows.count)
                            PitchingScrollableMonthTotalsRow(group: s.asMonthGroup)
                        }
                    }
                }
            }
            .accessibilityHidden(true)      // read with each game
        }
    }
}

extension PostseasonGameRows.Series where Row == PostseasonGameRows.Batting {
    /// The regular log's monthly-totals row reads a `MonthGroup`.
    fileprivate var asMonthGroup: MonthGroup {
        MonthGroup(year: 0, month: 0, games: rows.map {
            GameWithCumulative(game: $0.line.asGameLog, battingRates: .empty, cumulativeERA: nil)
        }, monthlyTotals: totals)
    }
}

extension PostseasonGameRows.Series where Row == PostseasonGameRows.Pitching {
    fileprivate var asMonthGroup: MonthGroup {
        MonthGroup(year: 0, month: 0, games: rows.map {
            GameWithCumulative(game: $0.line.asGameLog, battingRates: .empty, cumulativeERA: nil)
        }, monthlyTotals: totals)
    }
}

/// The subtotal row's frozen cells: the series' short name, like "Sep".
private func postseasonSubtotalFrozen(_ name: String) -> some View {
    HStack(spacing: 0) {
        Text(name).frame(width: BattingGameColumn.date + BattingGameColumn.opp, alignment: .leading)
    }
    .font(.caption.weight(.semibold))
    .padding(.leading, 12)
    .padding(.vertical, 8)
    .frame(height: 32)
    .background(Color(.systemGray5).opacity(0.7))
    .overlay(alignment: .top) { Divider() }
}

/// The subtotal row's Game + Result cells: his games in the series.
private func postseasonSubtotalCells(games: Int) -> some View {
    // One HStack, not a Group: a Group would pad and paint each cell separately.
    HStack(spacing: 0) {
        Text("\(games) G").columnWidth(PostseasonGameColumn.game, alignment: .leading).padding(.horizontal, 2)
        Text("").columnWidth(PostseasonGameColumn.result, alignment: .leading).padding(.horizontal, 2)
    }
    .font(.caption.weight(.semibold))
    .padding(.leading, 12)
    .frame(height: 32)
    .background(Color(.systemGray5).opacity(0.7))
    .overlay(alignment: .top) { Divider() }
}

private var postseasonGameHeaderCells: some View {
    // One HStack, not a Group: a Group would pad and paint each cell separately.
    HStack(spacing: 0) {
        Text("Game")  .columnWidth(PostseasonGameColumn.game, alignment: .leading).padding(.horizontal, 2)
        Text("Result").columnWidth(PostseasonGameColumn.result, alignment: .leading).padding(.horizontal, 2)
    }
    .font(.caption.weight(.semibold))
    .foregroundStyle(.secondary)
    .lineLimit(1)
    .minimumScaleFactor(0.6)
    .padding(.leading, 12)
}

// The regular row types render a postseason line through the regular log's
// own cells. A pitcher's DEC column reads `result`, so it carries HIS decision.
extension PostseasonBattingGameLine {
    var asGameLog: GameLog {
        GameLog(game_id: gameId, game_date: date, season: nil, opponent: opponent, home_away: homeAway,
                result: result, team_score: teamScore, opp_score: oppScore,
                AB: AB, R: R, H: H, doubles: doubles, triples: triples, HR: HR, RBI: RBI, BB: BB, IBB: IBB,
                SO: SO, SB: SB, CS: CS, HBP: HBP, SF: SF, LOB: nil,
                IP: nil, ER: nil, WP: nil, pitches: nil, strikes: nil)
    }
}

extension PostseasonPitchingGameLine {
    var asGameLog: GameLog {
        GameLog(game_id: gameId, game_date: date, season: nil, opponent: opponent, home_away: homeAway,
                result: decision, team_score: teamScore, opp_score: oppScore,
                AB: nil, R: R, H: H, doubles: nil, triples: nil, HR: HR, RBI: nil, BB: BB, IBB: nil,
                SO: SO, SB: nil, CS: nil, HBP: HBP, SF: nil, LOB: nil,
                IP: Double(outs) / 3, ER: ER, WP: nil, pitches: nil, strikes: nil)
    }
}

// MARK: - Shared helpers

/// "vs NYM" or "@ LAD" — short H/A prefix plus a 2–3 char team code.
/// We always render a code (never the full team name) so the column
/// fits cleanly without truncation.
private func opponentLabel(_ game: GameLog) -> some View {
    HStack(spacing: 4) {
        if game.home_away == "H" {
            Text("vs").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        } else if game.home_away == "A" {
            Text("@").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
        Text(opponentShortCode(game.opponent, season: game.game_date.flatMap { Int($0.prefix(4)) }))
            .lineLimit(1)
    }
}

/// Maps the opponent string the API returns (which may already be an
/// abbreviation, a short name, or a full team name) to a 2–3 char code.
/// The MLB Stats API picks `abbreviation` first when available, so most
/// games already arrive short — but some fall back to `name` ("New York
/// Mets") and would otherwise truncate. Three-step resolution:
///   1. A code (≤3 chars, uppercase) → the app's one code list. Every season
///      through 2025 is filed under database codes ("CHA", "SLN").
///   2. Full team name in `mlbTeamShortCode` → use mapped code.
///   3. Unknown → first 3 chars of the first word, uppercased.
private func opponentShortCode(_ opponent: String?, season: Int?) -> String {
    guard let raw = opponent, !raw.isEmpty else { return "—" }
    if raw.count <= 3 && raw.uppercased() == raw {
        return teamAbbreviation(for: raw, season: season)
    }
    if let mapped = mlbTeamShortCode[raw] {
        return mapped
    }
    let firstWord = raw.split(separator: " ").first.map(String.init) ?? raw
    return String(firstWord.prefix(3)).uppercased()
}

/// Full team name → 2–3 char short code. Covers all 30 active MLB teams
/// plus the "Athletics" rebrand. Stick to the most common short forms
/// (matches what ESPN / Baseball Reference use in tables).
private let mlbTeamShortCode: [String: String] = [
    "Arizona Diamondbacks":   "ARI",
    "Atlanta Braves":         "ATL",
    "Baltimore Orioles":      "BAL",
    "Boston Red Sox":         "BOS",
    "Chicago Cubs":           "CHC",
    "Chicago White Sox":      "CHW",
    "Cincinnati Reds":        "CIN",
    "Cleveland Guardians":    "CLE",
    "Colorado Rockies":       "COL",
    "Detroit Tigers":         "DET",
    "Houston Astros":         "HOU",
    "Kansas City Royals":     "KC",
    "Los Angeles Angels":     "LAA",
    "Los Angeles Dodgers":    "LAD",
    "Miami Marlins":          "MIA",
    "Milwaukee Brewers":      "MIL",
    "Minnesota Twins":        "MIN",
    "New York Mets":          "NYM",
    "New York Yankees":       "NYY",
    "Oakland Athletics":      "OAK",
    "Athletics":              "ATH",
    "Philadelphia Phillies":  "PHI",
    "Pittsburgh Pirates":     "PIT",
    "San Diego Padres":       "SD",
    "San Francisco Giants":   "SF",
    "Seattle Mariners":       "SEA",
    "St. Louis Cardinals":    "STL",
    "Tampa Bay Rays":         "TB",
    "Texas Rangers":          "TEX",
    "Toronto Blue Jays":      "TOR",
    "Washington Nationals":   "WSH",
]

// MARK: - Formatters

/// "9/14" — short month/day from the ISO date string.
private func formatGameDate(_ iso: String?) -> String {
    guard let iso else { return "—" }
    let parts = iso.split(separator: "-")
    guard parts.count == 3,
          let m = Int(parts[1]),
          let d = Int(parts[2]) else { return iso }
    return "\(m)/\(d)"
}

/// Parse "YYYY-MM-DD" → (year, month). Returns nil for malformed input.
private func parseYM(_ iso: String?) -> (Int, Int)? {
    guard let iso else { return nil }
    let parts = iso.split(separator: "-")
    guard parts.count == 3,
          let y = Int(parts[0]),
          let m = Int(parts[1]) else { return nil }
    return (y, m)
}

private func monthFullName(_ m: Int, year: Int) -> String {
    let names = ["", "January", "February", "March", "April", "May", "June",
                 "July", "August", "September", "October", "November", "December"]
    let name = (1...12).contains(m) ? names[m] : "?"
    return "\(name) \(String(year))"
}

private func monthShortName(_ m: Int) -> String {
    let names = ["", "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                 "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    return (1...12).contains(m) ? names[m] : "?"
}

private func formatInt(_ value: Int?) -> String {
    guard let value else { return "—" }
    return StatNumber.grouped(value)
}

/// Per-game total bases. TB = singles + 2·2B + 3·3B + 4·HR, expressed
/// in available stats as H + 2B + 2·3B + 3·HR. Returns nil when H is
/// missing, or when a double or triple is unknown on a game with AB or BB
/// (UnknownRule) — better to render "—" than a wrong zero.
private func perGameTB(_ g: GameLog) -> Int? {
    guard let h = g.H else { return nil }
    guard let dbl = UnknownRule.battingSum([g], "doubles", { $0.doubles }),
          let trp = UnknownRule.battingSum([g], "triples", { $0.triples }) else { return nil }
    let hr  = g.HR ?? 0
    return h + dbl + 2 * trp + 3 * hr
}


private func format2(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: "%.2f", value)
}

private func format3(_ value: Double?) -> String {
    guard let value else { return "—" }
    let s = String(format: "%.3f", value)
    if s.hasPrefix("0.")  { return String(s.dropFirst()) }
    if s.hasPrefix("-0.") { return "-" + String(s.dropFirst(2)) }
    return s
}

/// Innings in baseball notation, by the app's one rule.
private func formatIP(_ value: Double?) -> String { StatNumber.innings(value) }
