//
//  RosterSheet.swift
//  BaseballStats
//
//  See-All sheet for the Home tab's Roster section. Hitters /
//  Pitchers segmented picker at the top; below it a table with
//  team-color-accented section headers (CATCHER / INFIELD / OUTFIELD
//  / DH on the Hitters side; STARTERS / RELIEVERS on the Pitchers
//  side) and one row per player. Tapping a row dismisses the sheet
//  and pushes the player's profile onto the parent's nav stack via
//  `onTapPlayer`.
//

import SwiftUI

struct RosterSheet: View {
    let entry: MLBTeamCatalog.Entry
    let roster: [RosterPlayer]
    let isLoading: Bool
    let failed: Bool
    let retry: () async -> Void
    /// Over the whole screen, where glass showed the page behind as smudges.
    var fillsScreen = false

    /// Passed explicitly (not `@EnvironmentObject`) because environment objects
    /// don't reliably cross the `.sheet` boundary — the same reason
    /// `ScheduleSheet` takes them.
    @ObservedObject var navigation: AppNavigation
    @ObservedObject var liveStore: LiveGameStore
    /// This stack's own path. Value-based `NavigationLink`s append to it
    /// whether or not a binding was supplied, so supplying one changes nothing
    /// about them — it only makes a programmatic push possible, which is what
    /// a box score needs.
    @State private var path = NavigationPath()
    /// The sheet's measured width: one page or two (`SideBySide`).
    @State private var width: CGFloat = 0
    /// The player opened from the table, whose row is highlighted beside him.
    @State private var chosen: Int?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Brightened team color for team-tinted text/accents in dark mode.
    private var headerTint: Color {
        colorScheme == .dark ? tint.brightenedForDarkText() : tint
    }

    enum RosterMode: String, Hashable { case hitters, pitchers }
    @State private var mode: RosterMode = .hitters

    /// Leading position-column width — shared by the data rows and the
    /// column-header spacer so the identity block + stat columns line up
    /// across both. Sized for 2–3 char positions ("SS" / "RHP" / "DH").
    private static let positionWidth: CGFloat = 40

    /// Per-stat fixed widths shared by the per-section column header
    /// and every data row so values stack into clean columns. Name +
    /// position is flex (`maxWidth: .infinity`); stat cells right-
    /// align to the same width on both rows.
    private func statColumnWidth(_ stat: String) -> CGFloat {
        switch stat {
        case "WAR":  return 38
        case "AVG":  return 44
        case "HR":   return 32
        case "RBI":  return 36
        case "OPS":  return 44
        case "ERA":  return 44
        case "W":    return 28
        case "SO":   return 36
        case "WHIP": return 48
        default:     return 44
        }
    }

    private var tint: Color {
        TeamColors.color(for: entry.lahmanCode) ?? .accentColor
    }

    private var seasonLabel: String {
        "\(CurrentSeason.year) Roster"
    }

    /// Position-bucket order per mode. Hitters skip SP/RP; Pitchers
    /// skip the position-player buckets. `.dh` lives at the end of
    /// the hitters list because a designated hitter is the rarest
    /// dedicated entry on a modern roster.
    private var sections: [RosterPositionGroup] {
        let known: [RosterPositionGroup]
        switch mode {
        case .hitters:  known = [.c, .infield, .outfield, .dh]
        case .pitchers: known = [.sp, .rp]
        }
        // ⚠️ ONLY WHEN IT HAS SOMEONE IN IT, and in BOTH modes when it does.
        // A position string we can't read might belong to either side, so
        // guessing a side is what put a reliever among the hitters in the
        // first place. Showing him under both, plainly labelled, says what is
        // actually true: he is on the roster and we don't know where he goes.
        return playersIn(.other).isEmpty ? known : known + [.other]
    }

    private var statColumns: [String] {
        switch mode {
        // Three beside a player, whose own page has the rest: five leave no room for names.
        case .hitters:  return twoPanes ? ["WAR", "AVG", "OPS"] : ["WAR", "AVG", "HR",  "RBI", "OPS"]
        case .pitchers: return twoPanes ? ["WAR", "ERA", "WHIP"] : ["WAR", "ERA", "W",   "SO",  "WHIP"]
        }
    }

    var body: some View {
        ZStack {
            // Nothing until measured, so a wide sheet never flashes the one page.
            if width == 0 { Color.clear } else { panes }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onChange(of: path.isEmpty) { _, empty in
            if empty { chosen = nil }
        }
        .presentationSizing(SideBySideSheetSizing(wide: !typeSize.isAccessibilitySize))
        // Glass sheet — matches InjuryReportSheet and the app-wide
        // sheet treatment.
        .presentationBackground(fillsScreen ? AnyShapeStyle(Color(.systemGroupedBackground)) : AnyShapeStyle(.ultraThinMaterial))
    }

    // MARK: - One page or two

    private var twoPanes: Bool {
        SideBySide.twoPanes(width: width, regular: horizontalSizeClass == .regular && verticalSizeClass == .regular,
                            accessibilityText: typeSize.isAccessibilitySize)
    }

    /// One stack for both layouts, as on Leaders, with the table added beside it.
    private var panes: some View {
        HStack(spacing: 0) {
            if twoPanes {
                VStack(spacing: 0) {
                    title
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .overlay(alignment: .leading) { Button("Done") { dismiss() } }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    table
                }
                .frame(width: width >= 1000 ? 400 : 360)
                Divider().ignoresSafeArea()
            }
            NavigationStack(path: $path) {
                Group {
                    if !twoPanes {
                        table
                            .toolbar {
                                ToolbarItem(placement: .principal) { title }
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button("Done") { dismiss() }
                                }
                            }
                    } else if let first = firstPlayer {
                        // Nobody chosen yet: whoever is at the top of the table.
                        PlayerProfileView(player: first, boxScoreContext: stackContext)
                            .id(first.player_id)
                    } else {
                        Color.clear
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                // Profiles push onto the sheet's own nav stack — back
                // returns to the table instead of dismissing the sheet.
                .stackDestinations(stackContext)
            }
            .environment(\.listIsBeside, twoPanes)
        }
    }

    private var stackContext: BoxScoreContext {
        BoxScoreContext(
            path: $path,
            owningTab: .home,
            navigation: navigation,
            liveStore: liveStore,
            depthFromList: twoPanes && chosen != nil ? 1 : nil,
            pageShown: { page, depth in
                if depth == 1, case .player(let id) = page { chosen = id }
            }
        )
    }

    private var title: some View {
        HStack(spacing: 6) {
            TeamLogoView(team: entry.teamInfo, size: 22)
            Text(seasonLabel)
                .font(.headline.weight(.semibold))
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            Picker("Mode", selection: $mode) {
                Text("Hitters").tag(RosterMode.hitters)
                Text("Pitchers").tag(RosterMode.pitchers)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)

            Divider().padding(.top, 4)

            tableContent
        }
    }

    /// The first player in the table who has a page.
    private var firstPlayer: PlayerSearchResult? {
        sections.lazy.flatMap { sortPlayers(playersIn($0), in: $0) }.compactMap(\.resolved).first
    }

    /// Two pages: shows a player beside the table, in place of whoever was there.
    private func show(_ player: PlayerSearchResult) {
        var next = NavigationPath()
        next.append(player)
        var swap = Transaction()
        swap.disablesAnimations = true
        withTransaction(swap) {
            path = next
            chosen = player.player_id
        }
    }

    @ViewBuilder
    private var tableContent: some View {
        if isLoading && roster.isEmpty {
            VStack {
                Spacer()
                ProgressView()
                Spacer()
            }
        } else if failed && roster.isEmpty {
            LoadFailedView(title: "Couldn't load the roster", retry: retry)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(sections, id: \.self) { section in
                        let players = sortPlayers(playersIn(section), in: section)
                        if !players.isEmpty {
                            sectionHeader(section)
                            if typeSize.isAccessibilitySize {
                                largeTable(players)
                            } else {
                                columnHeaderRow.accessibilityHidden(true)
                                ForEach(Array(players.enumerated()), id: \.element.bdl_id) { idx, player in
                                    rowButton(player: player)
                                    if idx < players.count - 1 {
                                        Divider()
                                            .overlay(Color(.systemGray4))
                                            .padding(.horizontal, 16)
                                    }
                                }
                            }
                        }
                    }
                    if !roster.isEmpty {
                        Text(Self.footnote(teamName: entry.fullName))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.top, 16)
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }

    /// The accessibility text sizes: each name on its own line, its numbers under it.
    private func largeTable(_ players: [RosterPlayer]) -> some View {
        LargeTextStatTable(rows: players.map { p in
            .init(id: p.bdl_id, name: p.name,
                  detail: [PositionAbbreviation.canonical(p.position).uppercased(), Self.secondaryLine(p) ?? ""]
                      .filter { !$0.isEmpty }.joined(separator: " · "),
                  cells: zip(statColumns, statValues(for: p)).map { ($0.0, $0.1) },
                  onTap: p.resolved.map { r in { path.append(r) } })
        })
        .padding(.horizontal, 16)
    }

    /// What the numbers are, since a traded player's line is now his line for
    /// this team rather than his season's.
    static func footnote(teamName: String) -> String {
        "Stats are for the \(teamName) only. \"All teams\" marks a player whose "
            + "line couldn't be split by team; his whole season is shown. WAR isn't "
            + "kept by team, so it shows \u{2014} for a player who also played elsewhere."
    }

    /// Per-section column legend — repeats under every position
    /// header so the user always sees what `3.2 .285 8 31 .881`
    /// means without scrolling back to the top of the sheet. Widths
    /// mirror `row`'s stat cells via `statColumnWidth(_:)` so the
    /// labels line up over their values.
    private var columnHeaderRow: some View {
        HStack(spacing: 0) {
            // Position-column spacer + identity-block flex, so the stat
            // labels land over their values exactly like the rows below.
            Color.clear.frame(width: Self.positionWidth)
            Text("")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8)
            ForEach(statColumns, id: \.self) { col in
                Text(col)
                    .frame(width: statColumnWidth(col), alignment: .trailing)
            }
        }
        .font(.caption2.weight(.bold))
        .tracking(0.5)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    /// Position-bucket subheader — plain bold uppercase label with a
    /// thin divider underneath, matching the `InjuryReportSheet` /
    /// `TeamLeadersSheet` aesthetic. The capsule-accent variant
    /// (carried over from `HomeSectionHeader`) is gone in favor of
    /// the sheet-internal pattern.
    private func sectionHeader(_ group: RosterPositionGroup) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                // Small team-color accent bar — brands the section
                // without sacrificing label legibility. Brightened in dark
                // mode so dark team colors stay readable.
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(headerTint)
                    .frame(width: 3, height: 13)
                Text(sectionTitle(group))
                    .font(.caption.weight(.bold))
                    .tracking(0.8)
                    .accessibilityAddTraits(.isHeader)
                    .foregroundStyle(headerTint)
            }
            Divider().overlay(Color(.systemGray4))
        }
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func rowButton(player: RosterPlayer) -> some View {
        if let resolved = player.resolved {
            if twoPanes {
                let highlighted = resolved.player_id == SideBySide.highlighted(
                    chosen: chosen, pathIsEmpty: path.isEmpty, first: firstPlayer?.player_id)
                Button { show(resolved) } label: {
                    row(player)
                        .background(highlighted ? Color.accentColor.opacity(0.16) : .clear)
                }
                .buttonStyle(.plain)
                .spokenLabel(spokenName(player), spokenStats(player))
                .accessibilityAddTraits(highlighted ? .isSelected : [])
            } else {
                NavigationLink(value: resolved) {
                    row(player)
                }
                .buttonStyle(.plain)
                .spokenLabel(spokenName(player), spokenStats(player))
            }
        } else {
            row(player).spokenRow(spokenName(player), spokenStats(player))
        }
    }

    private func spokenName(_ p: RosterPlayer) -> String {
        [p.name, PositionAbbreviation.canonical(p.position).uppercased(), Self.secondaryLine(p)?.replacingOccurrences(of: " · ", with: ", ")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func spokenStats(_ p: RosterPlayer) -> String {
        SpokenStats.line(zip(statColumns, statValues(for: p)).map { (stat: $0, value: $1) })
    }

    /// Table row: name + position chip on the left, five fixed-width
    /// stat cells right-aligned to match the per-section column-
    /// header row. No navigation chevron — rows are still tappable
    /// (the `NavigationLink` wrapper supplies the hit target).
    private func row(_ player: RosterPlayer) -> some View {
        HStack(spacing: 0) {
            // Leading position anchor — team-tinted, fixed width so the
            // identity block + stat columns line up down the table.
            // Position is the primary organizing info on a roster.
            positionLabel(player)
                .frame(width: Self.positionWidth, alignment: .center)

            // Identity block: name with the jersey number as a muted
            // secondary line (Apple list primary/secondary pattern). No
            // secondary line when BDL carries no number.
            VStack(alignment: .leading, spacing: 1) {
                Text(player.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                // One Text, " · "-joined: an HStack of Texts breaks apart at
                // the accessibility sizes.
                if let secondary = Self.secondaryLine(player) {
                    Text(secondary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)

            ForEach(Array(statValues(for: player).enumerated()), id: \.offset) { idx, value in
                Text(value)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .frame(width: statColumnWidth(statColumns[idx]), alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
    }

    /// "#7", "#7 · All teams", "All teams", or nil. "All teams" marks a line
    /// that is the player's whole season rather than this team's: the server
    /// couldn't trust a split (see `RosterPlayer.scope`).
    static func secondaryLine(_ player: RosterPlayer) -> String? {
        var parts: [String] = []
        if let jersey = player.jersey, !jersey.isEmpty { parts.append("#\(jersey)") }
        if player.isAllTeams { parts.append("All teams") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Position cell: team-tinted bold abbreviation, or a muted em-dash
    /// when BDL doesn't carry a position for the player.
    @ViewBuilder
    private func positionLabel(_ player: RosterPlayer) -> some View {
        if !player.position.isEmpty {
            // Through the shared table: BDL spells the same position two ways
            // and this column read the raw string, so one Dodgers reliever
            // rendered "RELIEF PITCHER" in a column of RP and SP.
            Text(PositionAbbreviation.canonical(player.position).uppercased())
                .font(.subheadline.weight(.bold))
                .foregroundStyle(tint)
        } else {
            Text("—")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.tertiary)
        }
    }

    /// Per-section sort. Position-player buckets sort by conventional
    /// batting-order position (1B → 2B → SS → 3B for IF; LF → CF →
    /// RF for OF). Pitcher buckets sort by usage signal: SP by ERA
    /// ascending (best ERA on top); RP by games-pitched descending
    /// (highest workload on top). nil keys fall to the end.
    private func sortPlayers(
        _ players: [RosterPlayer], in group: RosterPositionGroup,
    ) -> [RosterPlayer] {
        switch group {
        case .infield:
            return players.sorted {
                infieldRank($0.position) < infieldRank($1.position)
            }
        case .outfield:
            return players.sorted {
                outfieldRank($0.position) < outfieldRank($1.position)
            }
        case .sp:
            return players.sorted {
                let a = $0.currentStats?.era ?? .greatestFiniteMagnitude
                let b = $1.currentStats?.era ?? .greatestFiniteMagnitude
                return a < b
            }
        case .rp:
            return players.sorted {
                let a = $0.currentStats?.g ?? Int.min
                let b = $1.currentStats?.g ?? Int.min
                return a > b
            }
        case .c, .dh:
            return players
        case .other:
            // No position to sort on — that is the whole reason they are
            // here. Alphabetical so the section is at least readable.
            return players.sorted { $0.name < $1.name }
        }
    }

    /// Conventional infield order: C lands first if a catcher slips
    /// into the IF bucket (rare — `RosterPositionGroup.from` puts C
    /// in its own bucket), then 1B → 2B → SS → 3B. Generic "IF" /
    /// unknown sort to the end.
    private func infieldRank(_ pos: String) -> Int {
        switch pos.uppercased() {
        case "C":  return 0
        case "1B": return 1
        case "2B": return 2
        case "SS": return 3
        case "3B": return 4
        case "IF": return 5
        default:   return 6
        }
    }

    /// Conventional outfield order: LF → CF → RF; generic "OF" /
    /// unknown sort to the end.
    private func outfieldRank(_ pos: String) -> Int {
        switch pos.uppercased() {
        case "LF": return 0
        case "CF": return 1
        case "RF": return 2
        case "OF": return 3
        default:   return 4
        }
    }

    /// Long-form label for a position section. SP/RP get "STARTERS"/
    /// "RELIEVERS" to match the user's mental model in the pitcher
    /// table; the position-player buckets get the position name.
    private func sectionTitle(_ group: RosterPositionGroup) -> String {
        switch group {
        case .sp:       return "STARTERS"
        case .rp:       return "RELIEVERS"
        case .c:        return "CATCHER"
        case .infield:  return "INFIELD"
        case .outfield: return "OUTFIELD"
        case .dh:       return "DH"
        case .other:    return "UNRECOGNISED POSITION"
        }
    }

    /// Players from `roster` that belong to the given position
    /// bucket — uses `RosterPositionGroup.from` so the same mapping
    /// powers the segmented strip and the table.
    private func playersIn(_ group: RosterPositionGroup) -> [RosterPlayer] {
        // `.other` is the nil case: everyone whose position string the
        // bucketer doesn't recognise. It is deliberately NOT a `default` in
        // `from(_:)` — that is what hid a reliever among the infielders.
        if group == .other {
            return roster.filter { RosterPositionGroup.from($0.position) == nil }
        }
        return roster.filter { RosterPositionGroup.from($0.position) == group }
    }

    /// Per-row stat strings in the same order as `statColumns`.
    /// Returns "—" placeholders for stats absent from the player's
    /// current line (early-season, unresolved MLBAM, etc.). WAR
    /// formats via the default `%.1f` branch of `formatLeaderValue`
    /// — "3.2", "0.4", "-0.1".
    private func statValues(for player: RosterPlayer) -> [String] {
        let s = player.currentStats
        return statColumns.map { stat in
            switch stat {
            case "WAR":  formatLeaderValue(s?.war, stat: stat)
            case "AVG":  formatLeaderValue(s?.avg, stat: stat)
            case "HR":   formatStatInt(s?.hr)
            case "RBI":  formatStatInt(s?.rbi)
            case "OPS":  formatLeaderValue(s?.ops, stat: stat)
            case "ERA":  formatLeaderValue(s?.era, stat: stat)
            case "W":    formatStatInt(s?.w)
            case "SO":   formatStatInt(s?.so)
            case "WHIP": formatLeaderValue(s?.whip, stat: stat)
            default:     "—"
            }
        }
    }

    /// "—" for nil, the integer (comma from 1,000) otherwise. Used for counting stats
    /// where `formatLeaderValue` would need a Double conversion that
    /// muddies the nil case.
    private func formatStatInt(_ v: Int?) -> String {
        guard let v else { return "—" }
        return StatNumber.grouped(v)
    }
}
