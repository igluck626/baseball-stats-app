//
//  AwardVotingRow.swift
//  BaseballStats
//
//  Shared rendering for an award-voting leaderboard — the ranked row (with its
//  adaptive batting/pitching/two-way stat subtitle) and the list wrapper that
//  hosts the rows. Extracted so BOTH the fixed-combo sheet (`AwardVotingView`,
//  reached from the career Awards section and Team History) and the filtered
//  browser (`AwardVotingBrowserView` in Search) render identically without
//  duplicating the stat-formatting logic.
//
//  The list's per-row `NavigationLink(value: entry.player)` resolves against
//  whatever NavigationStack hosts it (the sheet's own stack, or Search's stack)
//  — both register the player destination, nowadays via the shared
//  `.stackDestinations(...)` modifier (see `Navigation/StackDestinations.swift`).
//
//  ⚠️ THIS ROW DELIBERATELY DECLARES NO DESTINATION OF ITS OWN, and that is
//  correct rather than an omission: a row is not a stack, and registering a
//  destination here would put it on whichever stack happened to host the row —
//  which is the host's business, not the row's. If a push from here ever does
//  nothing, the fix is that the HOST stack has not applied the modifier.
//

import SwiftUI

/// The ranked voting list: tappable rows that push to a player profile.
/// `.insetGrouped` over a hidden scroll background so a parent gradient shows
/// through — identical chrome to the original `AwardVotingView` list.
struct AwardVotingResultsList: View {
    let entries: [AwardVotingEntry]
    /// Set where a page sits beside the list: shows the tapped player there.
    var onPick: ((PlayerSearchResult) -> Void)? = nil
    /// The player on that page.
    var highlighted: Int? = nil

    var body: some View {
        List {
            ForEach(entries) { entry in
                Group {
                    if let onPick {
                        Button { onPick(entry.player) } label: {
                            AwardVotingRow(entry: entry, showsChevron: false).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isHighlighted(entry) ? .isSelected : [])
                    } else {
                        ZStack {
                            NavigationLink(value: entry.player) { EmptyView() }
                                .opacity(0)
                            AwardVotingRow(entry: entry)
                        }
                    }
                }
                .listRowBackground(onPick == nil ? nil : SideBySideRowBackground(highlighted: isHighlighted(entry)))
                .listRowSeparatorTint(Color(.systemGray4))
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, onPick == nil ? nil : 4, for: .scrollContent)
        .readableListWidth(narrowMargin: onPick == nil ? nil : 16)
    }

    private func isHighlighted(_ entry: AwardVotingEntry) -> Bool { entry.player.player_id == highlighted }
}

/// Single voting row — rank badge + player name (with adaptive stat-line
/// subtitle) + points-won total + first-place vote count. Visual hierarchy
/// parallels the LeaderboardRow so the two list surfaces feel related.
struct AwardVotingRow: View {
    let entry: AwardVotingEntry
    var showsChevron = true
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize { largeText } else if showsChevron { regular } else { narrow }
    }

    /// Beside a player the list is narrower: the stat line gets the full width
    /// under the name and points, where it was cut short next to them.
    private var narrow: some View {
        HStack(alignment: .top, spacing: 10) {
            rankBadge
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.player.name)
                        .font(.headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 8)
                    Text(pointsWonText)
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let votesFirst = entry.votes_first, votesFirst > 0 {
                    Text("\(votesFirst) 1st-place")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 6)
    }

    /// Side by side, the name shortened to "Yord…" at the accessibility text
    /// sizes, so each fact has the width to itself.
    private var largeText: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                rankBadge
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            Text(entry.player.name).font(.headline)
            if let subtitle {
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Text(pointsWonText).font(.subheadline.weight(.semibold)).monospacedDigit()
            if let votesFirst = entry.votes_first, votesFirst > 0 {
                Text("\(votesFirst) 1st-place").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 6)
    }

    private var regular: some View {
        // .top alignment keeps the rank badge and points column
        // anchored to the top of the name when the subtitle wraps to
        // a second line (Ohtani-style two-way stat rows). Without it
        // they'd float to the vertical center of the taller VStack
        // and the chevron would drift mid-name.
        HStack(alignment: .top, spacing: 10) {
            rankBadge
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.player.name)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        // Allow up to three lines for long stat
                        // strings — pitchers' "2.41 ERA · 16-7 ·
                        // 233 SO · 6.8 WAR" runs past iPhone width
                        // on tight points-column rows, and two-way
                        // players insert a "\n" break themselves
                        // to put batting on line 1 / pitching on
                        // line 2.
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(pointsWonText)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                if let votesFirst = entry.votes_first, votesFirst > 0 {
                    Text("\(votesFirst) 1st-place")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                // Inline the chevron with the player name baseline
                // rather than the top edge of the row.
                .padding(.top, 2)
        }
        // Bumped 4 → 6 so two-line subtitles have a small breathing
        // gap above and below the row.
        .padding(.vertical, 6)
    }

    /// Top-3 ranks get the accent fill (matches the LeagueRankings
    /// card convention); 4+ render as a plain neutral chip.
    private var rankBadge: some View {
        let isTopThree = entry.rank <= 3
        return Text("\(entry.rank)")
            .font(.callout.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(isTopThree ? Color.white : Color.primary)
            .modifier(BadgeFrame(side: 28))
            .background(
                Circle().fill(
                    isTopThree
                        ? Color.accentColor
                        : Color(.secondarySystemFill)
                )
            )
    }

    /// Compact season-stat line for the row subtitle. Picks the
    /// right format based on which side(s) of the ball the player
    /// has data on:
    ///   • Batting only  — ".301 · 44 HR · 130 RBI · 8.2 WAR · 132 OPS+"
    ///   • Pitching only — "2.41 ERA · 16-7 · 233 SO · 6.8 WAR · 158 ERA+"
    ///   • Two-way       — slimmed lines (WAR and OPS+/ERA+ both
    ///     dropped) so the row still fits in two lines without
    ///     overflowing. Explicit "\n" between segments so the
    ///     wrap point is deterministic. Cy Young rows are forced
    ///     pitching-only server-side, so no two-way branch fires.
    private var subtitle: String? {
        guard let stats = entry.season_stats else { return nil }
        let batting = stats.batting.flatMap { isMeaningfulBatting($0) ? $0 : nil }
        let pitching = stats.pitching.flatMap { isMeaningfulPitching($0) ? $0 : nil }

        if let b = batting, let p = pitching {
            let batLine = formatBattingLine(b, includeExtended: false)
            let pitLine = formatPitchingLine(p, includeExtended: false)
            switch (batLine, pitLine) {
            case let (.some(bl), .some(pl)): return "\(bl)\n\(pl)"
            case let (.some(bl), .none):     return bl
            case let (.none, .some(pl)):     return pl
            default:                         return nil
            }
        }
        if let b = batting  { return formatBattingLine(b, includeExtended: true) }
        if let p = pitching { return formatPitchingLine(p, includeExtended: true) }
        return nil
    }

    /// `includeExtended` gates WAR and OPS+ — both are dropped on
    /// two-way rows to keep each side's line short enough to fit.
    private func formatBattingLine(
        _ b: SeasonStatsBlock.SeasonBatting,
        includeExtended: Bool
    ) -> String? {
        var pieces: [String?] = [
            formatAvg(b.AVG),
            b.HR.map  { "\($0) HR" },
            b.RBI.map { "\($0) RBI" },
        ]
        if includeExtended {
            pieces.append(formatWar(b.WAR))
            pieces.append(formatOpsPlus(b.OPSplus))
        }
        return joined(pieces)
    }

    /// `includeExtended` gates WAR and ERA+ — both are dropped on
    /// two-way rows to keep each side's line short enough to fit.
    private func formatPitchingLine(
        _ p: SeasonStatsBlock.SeasonPitching,
        includeExtended: Bool
    ) -> String? {
        var pieces: [String?] = [
            formatEra(p.ERA),
            formatWL(p.W, p.L),
            p.SO.map { "\($0) SO" },
        ]
        if includeExtended {
            pieces.append(formatWar(p.WAR))
            pieces.append(formatEraPlus(p.ERAplus))
        }
        return joined(pieces)
    }

    /// The pieces on one line, or wrapped only BETWEEN them: no-break spaces hold
    /// "7.2 WAR" together and keep each dot at the end of a line.
    private func joined(_ pieces: [String?]) -> String? {
        let s = pieces.compactMap { $0?.replacingOccurrences(of: " ", with: "\u{00A0}") }
            .joined(separator: "\u{00A0}· ")
        return s.isEmpty ? nil : s
    }

    /// Filters out the single-PH-AB / one-relief-inning rows that
    /// happen when a player has a season row but didn't actually
    /// play that side of the ball meaningfully. Voting subtitles
    /// should reflect a real season, not a token appearance.
    private func isMeaningfulBatting(_ b: SeasonStatsBlock.SeasonBatting) -> Bool {
        (b.PA ?? 0) >= 30
    }

    private func isMeaningfulPitching(_ p: SeasonStatsBlock.SeasonPitching) -> Bool {
        (p.IP ?? 0) >= 10
    }

    /// ".301" — leading-zero stripped per Baseball Reference style.
    private func formatAvg(_ v: Double?) -> String? {
        guard let v else { return nil }
        let s = String(format: "%.3f", v)
        if s.hasPrefix("0.")  { return String(s.dropFirst()) }
        if s.hasPrefix("-0.") { return "-" + String(s.dropFirst(2)) }
        return s
    }

    private func formatEra(_ v: Double?) -> String? {
        guard let v else { return nil }
        return String(format: "%.2f ERA", v)
    }

    private func formatWL(_ w: Int?, _ l: Int?) -> String? {
        guard let w, let l else { return nil }
        return "\(w)-\(l)"
    }

    private func formatWar(_ v: Double?) -> String? {
        guard let v else { return nil }
        return String(format: "%.1f WAR", v)
    }

    /// "132 OPS+" — rounded to integer per Baseball Reference style.
    private func formatOpsPlus(_ v: Double?) -> String? {
        guard let v else { return nil }
        return "\(Int(v.rounded())) OPS+"
    }

    /// "158 ERA+" — same integer treatment as OPS+.
    private func formatEraPlus(_ v: Double?) -> String? {
        guard let v else { return nil }
        return "\(Int(v.rounded())) ERA+"
    }

    /// Vote total formatted to one decimal — Lahman's pointsWon
    /// frequently includes half-points from older ballot rules.
    /// "302.0 / 420" style; missing max collapses to bare points.
    private var pointsWonText: String {
        guard let won = entry.points_won else { return "—" }
        let wonStr = String(format: "%g", won)
        if let max = entry.points_max {
            return "\(wonStr) / \(String(format: "%g", max))"
        }
        return wonStr
    }
}
