//
//  LeaderboardRow.swift
//  BaseballStats
//
//  One ranked row in the leaderboards list. Mirrors the player profile
//  header's portrait headshot style (rounded rectangle, no chrome) with
//  a leading rank cell and a trailing stat value.
//

import SwiftUI

struct LeaderboardRow: View {
    let entry: LeaderboardEntry
    /// Format used for the trailing value cell. Picked by the parent
    /// based on the active stat. Two flavors of one-decimal exist
    /// because WAR caps under 200 (no separator needed) while career
    /// IP runs into five figures and reads better with the locale's
    /// thousands separator.
    let format: ValueFormat
    /// Whether to surface the hot/cold form badge. Heat reflects CURRENT
    /// form (last 15 games / 5 starts), so it's only meaningful when the
    /// list shows current-season data — the parent passes false for past
    /// seasons, all-time, and career. Defaults to false so any caller that
    /// forgets to set it can't accidentally show stale form.
    var showHeat: Bool = false
    /// Whether the row carries its season ("LAA · 2004"): only where rows are of different years.
    var showsYear: Bool = true
    /// The stat the value is of, for VoiceOver.
    var statName: String? = nil
    /// Someone else on the board has the same name, so the years go beside it.
    var sharesName: Bool = false
    /// Off beside the player's page (a wide Leaders), where the row is highlighted instead.
    var showsChevron: Bool = true

    enum ValueFormat {
        /// Counting stats — HR / H / R / RBI / SB / BB / SO / W / SV /
        /// AB / PA / 2B / 3B. Uses `.formatted(.number)` so values
        /// above 999 pick up the locale's grouping separator
        /// (e.g. "4,256" for Pete Rose's hits).
        case integer
        /// WAR — one decimal, no grouping. Career WAR max is ~165;
        /// season WAR under 13.
        case oneDecimal
        /// IP — baseball notation with grouping: career IP "7,356.0", a season "200.2" (not the raw
        /// decimal "200.7"). `StatNumber.innings`.
        case oneDecimalGrouped
        /// ERA / WHIP / FIP — two decimals, no grouping (range 0–10).
        case twoDecimal
        /// AVG / OBP / SLG / OPS / wOBA / ISO — three decimals,
        /// leading-zero stripped per Baseball Reference convention.
        case threeDecimal
        /// K% / BB% — stored as a fraction (0.225), rendered "22.5%".
        case percent
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// 22pt at the default size; grows with the rank's own text.
    @ScaledMetric(relativeTo: .callout) private var rankWidth: CGFloat = 22

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize { stackedRow } else { singleLineRow }
        }
        .padding(.vertical, 6)
        // One row, one button to VoiceOver, instead of four loose texts and an arrow.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(.isButton)
    }

    /// Accessibility sizes: the name gets the full width, under its rank and value.
    private var stackedRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                rankText
                Spacer(minLength: 0)
                valueText
                chevron
            }
            nameLine(lines: 2)
            teamText
        }
    }

    private var singleLineRow: some View {
        HStack(spacing: 10) {
            rankCell

            // Name + team stack flexes to fill the leftover row width.
            // The name's .frame(maxWidth: .infinity) is load-bearing —
            // without it the inner HStack hugs the text's intrinsic
            // width, so SwiftUI never offers a constrained width and
            // .minimumScaleFactor never kicks in. With the explicit
            // flex, long names ("Vladimir Guerrero Jr.") shrink down
            // to 75% before any truncation happens.
            VStack(alignment: .leading, spacing: 2) {
                nameLine(lines: 1)
                teamText
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            valueText
            chevron
        }
    }

    // MARK: - Subviews

    private func nameLine(lines: Int) -> some View {
        HStack(spacing: 6) {
            entry.player.nameText(withYears: sharesName)
                .font(.title3.weight(.semibold))
                .lineLimit(lines)
                .minimumScaleFactor(lines == 1 ? 0.75 : 0.6)
                .layoutPriority(1)
            // Side-specific form accent (batting heat on batting
            // boards, pitching heat on pitching boards — the backend
            // resolves the correct side). Hidden for nil/neutral.
            if showHeat {
                HeatTierBadge(tier: entry.player.heat_tier)
            }
            Spacer(minLength: 0)
            if entry.player.is_hof == true {
                hofBadge
            }
        }
    }

    @ViewBuilder
    private var teamText: some View {
        if let teamLine {
            Text(teamLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
    }

    private var valueText: some View {
        Text(formattedValue)
            .font(.title3.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .lineLimit(1)
    }

    @ViewBuilder
    private var chevron: some View {
        if showsChevron {
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
    }

    /// "Rank 1, Pete Crow-Armstrong, CHC, 9.1 WAR".
    private var spokenLabel: String {
        let heat = showHeat ? entry.player.heat_tier.flatMap { HeatTierBadge.spoken($0) } : nil
        return ["Rank \(entry.rank)", entry.player.name, sharesName ? entry.player.careerYears : nil,
                entry.player.is_hof == true ? "Hall of Fame" : nil,
                teamLine?.replacingOccurrences(of: " · ", with: " "),
                [formattedValue, statName].compactMap { $0 }.joined(separator: " "),
                heat].compactMap { $0 }.joined(separator: ", ")
    }

    private var rankText: some View {
        Text("\(entry.rank)")
            .font(.callout.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.secondary)
    }

    private var rankCell: some View {
        rankText
            // Fixed width keeps the NAME column aligned across single/
            // double-digit ranks — it kept the headshot column aligned before
            // that, which is where the 22pt came from.
            .frame(width: rankWidth, alignment: .trailing)
    }

    // A 50×60 portrait sat between the rank and the name until the imagery
    // removal. RECLAIMED, not filled: it was the tallest thing in the row, so
    // dropping it takes the row from ~72pt to ~56pt — five rows now occupy
    // what four did, and the name gets the width back (long ones no longer
    // shrink). An initials monogram was the alternative; it would have kept
    // the 72pt rhythm while repeating information the name beside it already
    // carries, so the density won.

    /// Compact HOF capsule, identical to the one in
    /// PlayerSearchResultRow so the indicator reads the same on every
    /// list screen. Self-explanatory text — "HOF" vs an icon the user
    /// has to learn.
    private var hofBadge: some View {
        Text("HOF")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            // Keep "HOF" on one horizontal line at its intrinsic width even
            // when the row is tight (long names) — the name (which scales /
            // truncates) yields space, not the badge. Without this the badge
            // compresses and the text wraps to "H/O/F".
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(LeaderboardRow.baseballRed.gradient))
            .accessibilityLabel("Hall of Fame")
    }

    /// Same red as the search-row HOF badge, kept on a static so the
    /// shape can be referenced from `hofBadge` without re-allocating.
    private static let baseballRed = Color(red: 0.8, green: 0.1, blue: 0.1)

    // MARK: - Derived display strings

    /// Compact team code + (in all-time mode) the season year. Format:
    /// "LAA · 2004" for an all-time HR row, plain "LAA" for season /
    /// career rows. Uses the 3-letter abbreviation rather than the
    /// full name ("Los Angeles Angels") so the year can't truncate in
    /// the narrow leaderboard row — full names appear on the player
    /// profile after tap-through. Year alone (no team) is the fallback
    /// for the rare case where the team can't be resolved.
    private var teamLine: String? {
        let teamCode: String? = {
            guard let code = entry.player.teamCode, !code.isEmpty else { return nil }
            return teamAbbreviation(for: code)
        }()
        let yearText = showsYear ? entry.year.map(String.init) : nil
        switch (teamCode, yearText) {
        case let (team?, year?): return "\(team) · \(year)"
        case let (team?, nil):   return team
        case let (nil, year?):   return year
        default:                 return nil
        }
    }

    private var formattedValue: String {
        LeaderboardRow.formatted(entry.value, as: format)
    }

    /// Map a stat key to its display format. Shared with the Team Leaders
    /// sheet so both lists format identically — keep the two in sync by
    /// calling this rather than duplicating the switch.
    static func valueFormat(for stat: String) -> ValueFormat {
        switch stat {
        case "AVG", "OBP", "SLG", "OPS", "wOBA", "ISO": return .threeDecimal
        case "ERA", "WHIP", "FIP", "BB/9":             return .twoDecimal
        case "WAR", "oWAR", "dWAR", "SO/9":            return .oneDecimal
        case "IP":                                     return .oneDecimalGrouped
        case "K%", "BB%":                              return .percent
        // OPS+ / ERA+ are integers — fall through to .integer.
        default:                                       return .integer
        }
    }

    /// Format a leaderboard value for display. Pulled out as a static so
    /// the Team Leaders sheet renders values byte-for-byte the same way.
    static func formatted(_ value: Double?, as format: ValueFormat) -> String {
        guard let v = value else { return "—" }
        switch format {
        case .integer:
            // .formatted(.number) picks up the locale's thousands
            // separator above 999 — "1,234" instead of "1234".
            // Round-trip through Int first so we don't accidentally
            // emit "762.0" for an integer-typed Double from the API.
            return Int(v.rounded()).formatted(.number)
        case .oneDecimal:
            return String(format: "%.1f", v)
        case .oneDecimalGrouped:
            return StatNumber.innings(v)
        case .twoDecimal:
            return String(format: "%.2f", v)
        case .threeDecimal:
            // ".342" — leading-zero stripped, baseball convention.
            let s = String(format: "%.3f", v)
            if s.hasPrefix("0.")  { return String(s.dropFirst()) }
            if s.hasPrefix("-0.") { return "-" + String(s.dropFirst(2)) }
            return s
        case .percent:
            // Stored as a fraction (0.225) → "22.5%".
            return String(format: "%.1f%%", v * 100)
        }
    }
}
