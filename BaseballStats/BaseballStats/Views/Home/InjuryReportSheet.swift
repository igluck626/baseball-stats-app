//
//  InjuryReportSheet.swift
//  BaseballStats
//
//  See-All sheet for the Home tab's Injury Report section. Players
//  are bucketed by IL designation — least severe first (Day-To-Day
//  → 10-Day → 15-Day → 60-Day) — and rendered in the same row idiom
//  as `LeaderboardRow` (prominent name, secondary subtitle, trailing
//  value cell). Tapping a row pushes the player's profile onto the
//  sheet's internal nav stack so back returns to the list rather
//  than dismissing the sheet.
//

import SwiftUI

struct InjuryReportSheet: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let entry: MLBTeamCatalog.Entry
    let players: [InjuredPlayer]
    /// `{bdl_id → resolved PlayerSearchResult}`. Rows whose `bdl_id`
    /// isn't in this dict render without a tap target.
    let resolved: [Int: PlayerSearchResult]
    let isLoading: Bool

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
    @Environment(\.dismiss) private var dismiss

    /// Section order — least severe first. Each entry pairs the
    /// uppercase display label with the BDL hyphenated wire string
    /// that matches into it. A status not listed here (BDL also sends
    /// "Out") still gets a section, after these — see `grouped`.
    private static let sections: [(label: String, status: String)] = [
        ("DAY-TO-DAY", "Day-To-Day"),
        ("10-DAY IL",  "10-Day-IL"),
        ("15-DAY IL",  "15-Day-IL"),
        ("60-DAY IL",  "60-Day-IL"),
    ]

    /// Every player, under his status: the known statuses in `sections` order,
    /// then any other under its own name, in the order the server sent them.
    /// Nobody is dropped, so the list always matches the count on the team page.
    static func grouped(_ players: [InjuredPlayer]) -> [(label: String, players: [InjuredPlayer])] {
        let known = Set(sections.map(\.status))
        var others: [String] = []
        for p in players where !known.contains(p.status) && !others.contains(p.status) {
            others.append(p.status)
        }
        return (sections + others.map { (label: $0.uppercased(), status: $0) }).compactMap { section in
            let bucket = players.filter { $0.status == section.status }
            return bucket.isEmpty ? nil : (section.label, bucket)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 6) {
                            TeamLogoView(team: entry.teamInfo, size: 22)
                            Text("Injury Report")
                                .font(.headline.weight(.semibold))
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
                // Profiles push onto the sheet's own nav stack — back
                // returns to the injury list instead of dismissing.
                .stackDestinations(BoxScoreContext(
                    path: $path,
                    owningTab: .home,
                    navigation: navigation,
                    liveStore: liveStore,
                ))
        }
        .presentationBackground(.ultraThinMaterial)
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && players.isEmpty {
            VStack {
                Spacer()
                ProgressView()
                Spacer()
            }
        } else if players.isEmpty {
            VStack(spacing: 6) {
                Spacer()
                Image(systemName: "cross.case")
                    .font(.title)
                    .foregroundStyle(.tertiary)
                Text("No injured players")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Self.grouped(players), id: \.label) { section in
                        sectionHeader(section.label)
                        ForEach(Array(section.players.enumerated()), id: \.offset) { _, player in
                            rowButton(player)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }

    /// Plain bold uppercase label + Divider underneath. Matches the
    /// Leaders tab's chrome — no capsule accent, no shaded band; the
    /// underline carries the visual separation.
    private func sectionHeader(_ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.bold))
                .tracking(0.8)
                .accessibilityAddTraits(.isHeader)
                .foregroundStyle(.primary)
            Divider()
        }
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func rowButton(_ player: InjuredPlayer) -> some View {
        if let pick = resolved[player.bdl_id] {
            NavigationLink(value: pick) {
                row(player)
            }
            .buttonStyle(.plain)
        } else {
            row(player)
        }
    }

    /// Row chrome borrowed from `LeaderboardRow` — name in
    /// `.title3.weight(.semibold)`, subtitle in `.subheadline
    /// .secondary`, trailing status badge. No navigation chevron —
    /// rows are still tappable via the `NavigationLink` wrapper.
    private func row(_ player: InjuredPlayer) -> some View {
        // Beside its badge a name shortened to "Gavin St…" at the accessibility sizes.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(player.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(typeSize.isAccessibilitySize ? 1 : 0.75)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                let pos = Self.abbreviatePosition(player.position)
                if !pos.isEmpty {
                    Text(pos)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            statusBadge(for: player.status)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
    }

    private func statusBadge(for status: String) -> some View {
        Text(status)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Self.color(for: status), in: Capsule())
    }

    /// IL severity → fill color. Same palette as the previous design:
    /// red / orange / yellow / gray, falling through to gray for any
    /// unrecognized BDL status string. Match keys are BDL's
    /// hyphenated wire format.
    private static func color(for status: String) -> Color {
        switch status {
        case "60-Day-IL":  return .red
        case "15-Day-IL":  return .orange
        case "10-Day-IL":  return .yellow
        case "Day-To-Day": return Color(.systemGray)
        default:           return Color(.systemGray)
        }
    }

    /// Short form of a BDL position string. The table itself lives in
    /// `PositionAbbreviation` beside `RosterPositionGroup`, so display and
    /// bucketing cannot drift apart — it used to live here and the Roster
    /// sheet never found it.
    static func abbreviatePosition(_ pos: String?) -> String {
        PositionAbbreviation.canonical(pos)
    }
}
