//
//  TeamNewsListView.swift
//  BaseballStats
//
//  The full "See All" news screen for the Home news section. Pushed from that
//  section's header in either scope:
//    • .team   — the favorite team's full feed ("{Team} News").
//    • .league — the league-wide feed, deduped, with a per-article team badge
//                ("League News").
//  Tapping a row opens the article in the same in-app SafariView reader the
//  Home card uses (which honors the autoReaderMode setting itself).
//

import SwiftUI

/// Which news feed a surface is showing. Raw String so it persists cleanly via
/// @AppStorage; Hashable so it can ride inside a navigation destination.
enum NewsScope: String, Hashable, Codable {
    case team
    case league
}

/// Value-based navigation destination for the news list, pushed from any team
/// page and registered in `StackDestinations`. For `.team` it carries the
/// team's Lahman code + display name; for `.league` those are nil (the title is
/// fixed and the badges are derived per-article).
struct TeamNewsDestination: Hashable, Codable {
    let scope: NewsScope
    let lahmanCode: String?
    let teamName: String?
}

/// Small team chip — a team-colored capsule with the app's CONVENTIONAL
/// abbreviation. Both the abbreviation and the color route through the app's
/// existing team metadata (`teamAbbreviation(for:)` + `TeamColors.color(for:)`,
/// the same source every other surface uses), so the badge matches the codes
/// shown in standings, box scores, etc. — never the raw Lahman code.
struct NewsTeamBadge: View {
    /// The article's `teamCode` (a Lahman storage code, e.g. "LAN").
    let teamCode: String

    var body: some View {
        Text(teamAbbreviation(for: teamCode))   // "LAN" → "LAD", "SLN" → "STL"
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(TeamColors.color(for: teamCode) ?? .accentColor, in: Capsule())
    }
}

struct TeamNewsListView: View {
    let scope: NewsScope
    let lahmanCode: String?
    let teamName: String?

    @State private var articles: [NewsArticle] = []
    @State private var isLoading = true
    @State private var failed = false
    @State private var selectedArticle: NewsArticle?

    private var navTitle: String {
        switch scope {
        case .league: return "League News"
        case .team:   return teamName.map { "\($0) News" } ?? "Team News"
        }
    }

    private var showsTeamBadge: Bool { scope == .league }

    var body: some View {
        content
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .task { await load() }
            // Reuse the Home card's in-app reader. SafariView reads
            // autoReaderMode itself; appearanceOverride keeps the sheet in the
            // user's chosen light/dark mode.
            .sheet(item: $selectedArticle) { article in
                if let url = URL(string: article.url) {
                    SafariView(url: url)
                        .ignoresSafeArea()
                        .appearanceOverride()
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if failed && articles.isEmpty {
            LoadFailedView(title: "Couldn't load news") { await load() }
        } else if articles.isEmpty {
            // Reached intentionally, so a brief message is fine here (unlike
            // the Home card, which hides itself when empty).
            VStack(spacing: 8) {
                Image(systemName: "newspaper")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("No news available")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(articles) { article in
                Button { selectedArticle = article } label: {
                    NewsHeadlineRow(article: article, showsTeamBadge: showsTeamBadge)
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
            }
            .listStyle(.plain)
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            articles = try await fetched()
            failed = false
        } catch {
            failed = true
        }
    }

    private func fetched() async throws -> [NewsArticle] {
        switch scope {
        case .team:
            // limit=25 to show the full set the backend holds per team.
            return try await APIClient.shared.getNews(team: lahmanCode, limit: 25)
        case .league:
            // Team omitted → league-wide. The feed is heavily syndicated (one
            // wire story stored per team), so pull the endpoint max (50), dedup
            // the cross-team copies, then keep the newest 25 distinct stories.
            let raw = try await APIClient.shared.getNews(team: nil, limit: 50)
            return Array(NewsArticle.deduplicated(raw).prefix(25))
        }
    }
}
