//
//  SearchView.swift
//  BaseballStats
//
//  Root screen: a searchable list of players. The view is intentionally
//  thin — debounce, cancellation, and error handling all live in
//  SearchViewModel.
//

import SwiftUI
import UIKit

struct SearchView: View {
    /// This window's Search stack (see `SceneState`), so a resize keeps what's pushed.
    @ObservedObject private var stack: SearchSceneState
    @ObservedObject private var awards: AwardVotingBrowserViewModel
    @StateObject private var viewModel = SearchViewModel()
    /// Drives the (empty) Player Comparison sheet opened from the browse
    /// landing's "Compare Players" card.
    @State private var showingCompare = false
    /// Programmatic nav stack — heat cards resolve to a profile and push
    /// onto this; the existing value-based NavigationLinks push here too.
    /// Available here because Search is a real tab, inside the TabView that
    /// `ContentView` publishes both objects to. The SHEETS cannot rely on this
    /// — see `StackDestinations`.
    @EnvironmentObject private var navigation: AppNavigation
    @EnvironmentObject private var liveStore: LiveGameStore
    @EnvironmentObject private var scene: SceneState
    /// player_id being resolved from a heat-card tap (drives the card's
    /// inline spinner and guards against double-taps).
    @State private var resolvingHeatId: Int?
    @FocusState private var fieldFocused: Bool
    /// The results are on the left until the page beside them closes, so clearing the
    /// field to search again doesn't take the field away.
    @State private var resultsStay = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(stack: SearchSceneState) {
        self.stack = stack
        self.awards = stack.awards
    }

    var body: some View {
        // A ZStack, not a Group: the modifiers below must outlive the switch
        // between one page and two (see `LeaderboardsView`).
        ZStack {
            // Nothing until measured, so a wide window never flashes the one page.
            if stack.width == 0 { backgroundGradient } else { panes }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stack.width = $0 }
        .onChange(of: stack.path.count) { _, count in
            stack.forgetClosedPages()
            if count == 0 { resultsStay = false }
        }
        .onChange(of: listIsBeside && stack.section == nil, initial: true) { _, beside in
            if beside { resultsStay = true }
        }
        // Another ballot opens on its own winner, not on a player from the last one.
        .onChange(of: awards.destination) { old, _ in
            if old != nil, twoPanes, stack.section == .awards, stack.path.count > 1 {
                stack.path.removeLast(stack.path.count - 1)
            }
        }
        // The window keeps this path across a resize or a fold (see SceneState).
        .scenePathPersistence(stack, key: "search")
        .task {
            await viewModel.loadLanding()
        }
        .comparePresentation(isPresented: $showingCompare) {
            PlayerCompareView(navigation: navigation, liveStore: liveStore)
        }
    }

    // MARK: - One page or two

    private var twoPanes: Bool {
        SideBySide.twoPanes(width: stack.width,
                            regular: horizontalSizeClass == .regular && verticalSizeClass == .regular,
                            accessibilityText: dynamicTypeSize.isAccessibilitySize)
    }

    /// A list on the left: Award Voting's ballot, or the search results once one of
    /// them is open. The front page has the window to itself (Isaac, 2026-12-31), and
    /// so does a player opened from it; Playoff History has a list of its own.
    private var listIsBeside: Bool {
        guard twoPanes, !stack.path.isEmpty else { return false }
        return switch stack.section {
        case .awards:   true
        case .playoffs: false
        case nil:       resultsStay || query.count >= 2
        }
    }
    private var tabsCoverTop: Bool { listIsBeside && SideBySide.tabsFloat }

    /// `stack.listDepth` once something was opened from the list on the left, whose own
    /// Back button leaves it.
    private var depthFromList: Int? {
        listIsBeside && stack.chosen != nil ? stack.listDepth : nil
    }

    private var stackContext: BoxScoreContext {
        BoxScoreContext(
            path: $stack.path,
            owningTab: .search,
            navigation: navigation,
            liveStore: liveStore,
            depthFromList: depthFromList,
            drawsOwnBack: tabsCoverTop,
            leavesList: listIsBeside ? barLeavesList : nil,
            pageShown: { page, depth in
                if page == .playoffs { stack.section = .playoffs }
                else if depth == stack.listDepth { stack.chosen = page }
            }
        )
    }

    /// The right side has a page under the one showing. Award Voting's winner is
    /// under nothing: its list has the way back to Search.
    private var showsBack: Bool {
        SideBySide.showsBack(depth: stack.path.count, depthFromList: depthFromList,
                             listPages: stack.section == .awards ? 1 : 0)
    }

    /// One stack for both layouts, as on Leaders, with the list added beside it.
    private var panes: some View {
        HStack(spacing: 0) {
            if listIsBeside {
                listPane
                    .frame(width: SideBySide.listWidth(window: stack.width))
            }
            NavigationStack(path: $stack.path) {
                landingPage
                    .stackDestinations(stackContext)
                    .warMethodDestination(stackContext)
                    .navigationDestination(for: AwardVotingBrowserDestination.self) { _ in
                        awardVotingPage
                    }
            }
            .environment(\.warMethodOnPath, listIsBeside)
            .environment(\.listIsBeside, listIsBeside)
        }
        // Below the floating tabs, which would cover the list's heading.
        .safeAreaPadding(.top, tabsCoverTop ? SideBySide.floatingTabsHeight : 0)
        // One step at a time, then out of the list.
        .sideBySideBack(tabsCoverTop ? (showsBack ? { if !stack.path.isEmpty { stack.path.removeLast() } } : leaveList) : nil)
    }

    private var landingPage: some View {
        ZStack {
            backgroundGradient
            content()
        }
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $viewModel.searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search players and teams"
        )
        .textInputAutocapitalization(.words)
        .autocorrectionDisabled()
    }

    /// Award Voting: the ballot itself on one page; its winner when the ballot is
    /// on the left.
    private var awardVotingPage: some View {
        Group {
            if !twoPanes {
                AwardVotingBrowserView(vm: awards)
            } else if let winner = awards.winner {
                PlayerProfileView(player: winner, boxScoreContext: stackContext)
                    .id(winner.player_id)
            } else {
                backgroundGradient
            }
        }
        .navigationBarBackButtonHidden(twoPanes)
        .leavesListButton(twoPanes ? barLeavesList : nil)
        .onAppear { stack.section = .awards }
    }

    /// The left of a wide window: Award Voting's ballot while that is open, or
    /// else the search field over its results or the cards.
    private var listPane: some View {
        ZStack {
            backgroundGradient
            if stack.section == .awards {
                AwardVotingListPane(vm: awards, chosen: openPlayer) { player in
                    show(.player(player.player_id), player)
                }
            } else {
                VStack(spacing: 0) {
                    Text("Search")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    searchField
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                    content(onLeft: true)
                }
            }
        }
    }

    /// The system's field belongs to a navigation bar, which the list hasn't got.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search players and teams", text: $viewModel.searchText)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($fieldFocused)
                .accessibilityAddTraits(.isSearchField)
            if !viewModel.searchText.isEmpty {
                Button { viewModel.searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear text")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(Capsule().fill(Color(.tertiarySystemFill)))
        .contentShape(Capsule())
        .onTapGesture { fieldFocused = true }
    }

    private var openPlayer: Int? {
        if case .player(let id) = stack.chosen { id } else { nil }
    }

    /// Two pages: shows what was tapped beside the list, in place of whatever was there.
    private func show(_ page: StackPage, _ value: some Hashable & Codable) {
        fieldFocused = false
        var path = NavigationPath()
        if stack.section == .awards { path.append(AwardVotingBrowserDestination()) }
        path.append(value)
        withoutAnimation {
            stack.path = path
            stack.chosen = page
        }
    }

    /// Opens a Baseball History page. On a wide window the list changes with it,
    /// so the page doesn't slide.
    private func open(_ section: SearchSceneState.Section, _ value: some Hashable & Codable) {
        fieldFocused = false
        let change = {
            if twoPanes { stack.path = NavigationPath(); stack.chosen = nil }
            stack.section = section
            stack.path.append(value)
        }
        if twoPanes { withoutAnimation(change) } else { change() }
    }

    /// The page's bar has the way out, where every other page has Back. Not on an
    /// iPad, whose bar starts halfway across: `panes` draws one at the left.
    private var barLeavesList: (() -> Void)? {
        if SideBySide.tabsFloat { return nil }
        return { leaveList() }
    }

    /// Back to Search's front page. No slide: the list goes at once, and a page
    /// sliding beside it stuck on the right for a moment.
    private func leaveList() { withoutAnimation { stack.path = NavigationPath() } }

    private func withoutAnimation(_ change: () -> Void) {
        var swap = Transaction()
        swap.disablesAnimations = true
        withTransaction(swap, change)
    }

    // MARK: - Chrome

    /// Subtle vertical fade — light gray at the top to white at the bottom.
    /// Sits behind the list (which has scrollContentBackground hidden) so
    /// the gradient is visible through the rows.
    private var backgroundGradient: some View {
        LinearGradient(
            colors: [
                Color(.systemGray6),
                Color(.systemBackground),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    // MARK: - Content states

    private var query: String { viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// `onLeft`: beside an open page rather than on a page of its own.
    @ViewBuilder
    private func content(onLeft: Bool = false) -> some View {
        let trimmed = query
        let teams = MLBTeamCatalog.matching(trimmed)
        if !teams.isEmpty {
            resultsList(teams: teams, onLeft: onLeft)
        } else if viewModel.isWaiting && viewModel.results.isEmpty {
            loadingState
        } else if let message = viewModel.errorMessage, viewModel.results.isEmpty {
            errorState(message)
        } else if trimmed.count < 2 {
            // Idle landing — no query (or below the 2-char floor that
            // would trigger a fetch). Show the curated browse shelf
            // instead of a blank "type something" placeholder.
            if onLeft { menu } else { browseLanding }
        } else if viewModel.results.isEmpty {
            // Query is at-or-above the fetch floor but matched nothing.
            ContentUnavailableView.search(text: trimmed)
        } else {
            resultsList(teams: [], onLeft: onLeft)
        }
    }

    private var loadingState: some View {
        ProgressView()
            .controlSize(.large)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't search", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") {
                Task { await viewModel.search() }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    /// Clubs first when the search names one, then the players.
    private func resultsList(teams: [MLBTeamCatalog.Entry], onLeft: Bool) -> some View {
        let shared = PlayerSearchResult.sharedNames(in: viewModel.results)
        return List {
            if !teams.isEmpty {
                Section("Teams") {
                    ForEach(teams) { team in
                        resultLink(TeamDestination(bdlTeamId: team.bdlTeamId), page: .team(team.bdlTeamId)) {
                            TeamResultRow(team: team, showsChevron: !onLeft)
                        }
                    }
                }
            }
            if !viewModel.results.isEmpty {
                Section {
                    ForEach(viewModel.results) { player in
                        resultLink(player, page: .player(player.player_id)) {
                            PlayerSearchResultRow(player: player, sharesName: player.sharesName(in: shared),
                                                  showsChevron: !onLeft)
                        }
                    }
                } header: {
                    if !teams.isEmpty { Text("Players") }
                }
            } else if viewModel.isWaiting {
                Section("Players") { ProgressView().frame(maxWidth: .infinity) }
            } else if viewModel.errorMessage != nil {
                Section("Players") {
                    HStack {
                        Text("Couldn't search").foregroundStyle(.secondary)
                        Spacer()
                        Button("Try Again") { Task { await viewModel.search() } }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, onLeft && teams.isEmpty ? 4 : nil, for: .scrollContent)
        .readableListWidth(narrowMargin: onLeft ? 16 : nil)
    }

    /// Hidden NavigationLink behind the row so we keep the row's custom
    /// chevron/look without the system disclosure indicator a visible
    /// NavigationLink would add inside a List.
    /// With a page beside the list, the row puts it there instead.
    private func resultLink(_ value: some Hashable & Codable, page: StackPage,
                            @ViewBuilder row: () -> some View) -> some View {
        let highlighted = twoPanes && !stack.path.isEmpty && stack.chosen == page
        return Group {
            if twoPanes {
                Button { show(page, value) } label: { row() }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(highlighted ? .isSelected : [])
            } else {
                ZStack {
                    NavigationLink(value: value) { EmptyView() }
                        .opacity(0)
                        .accessibilityHidden(true)
                    row()
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                }
            }
        }
        .listRowBackground(twoPanes ? SideBySideRowBackground(highlighted: highlighted) : nil)
        .listRowSeparatorTint(Color(.systemGray4))
    }

    // MARK: - Browse landing

    @ViewBuilder
    private var browseLanding: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(spacing: 12) {
                    askEntryCard
                    compareEntryCard
                }

                shelves

                // Once the shelves above are known, so it doesn't jump down past them.
                if viewModel.landingDecided { baseballHistorySection }
            }
            .padding(.top, 16)
            .padding(.bottom, 24)
            .readableContentWidth(twoPanes ? 740 : ReadableContentWidth.standard)      // five stars a row
            // The shelves run past the column to the page's edge, and no further:
            // unfolded, a Duo keeps its tabs beside the page.
            .clipped()
        }
        .scrollIndicators(.hidden)
    }

    /// The landing's cards alone, where the results were before the field was cleared.
    private var menu: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(spacing: 12) {
                    askEntryCard
                    compareEntryCard
                }
                baseballHistorySection
            }
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
    }

    /// Who's hot and cold, or Active Stars when nobody is rated.
    @ViewBuilder
    private var shelves: some View {
        if viewModel.hasHeat {
            heatSection(
                title: "Heating Up", icon: "flame.fill", iconColor: .orange,
                hitters: viewModel.heat.hot_hitters,
                starters: viewModel.heat.hot_starters,
                relievers: viewModel.heat.hot_relievers,
            )
            heatSection(
                title: "Cooling Down", icon: "snowflake", iconColor: .cyan,
                hitters: viewModel.heat.cold_hitters,
                starters: viewModel.heat.cold_starters,
                relievers: viewModel.heat.cold_relievers,
            )
        } else if !viewModel.landingDecided {
            // The shelf's own shape, so nothing moves when it fills.
            browseShelf(title: "Active Stars", players: [], hidesTitle: true)
        } else {
            // Fallback when no heat is computed yet — keep the
            // landing from going blank with the curated shelf.
            browseShelf(title: "Active Stars", players: viewModel.activeStars)
        }
    }

    // MARK: - Baseball History

    /// Evergreen browse section (independent of search / heat) for historical
    /// reference features. One entry today: Award Voting.
    private var baseballHistorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Baseball History")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)

            awardVotingEntryCard
            playoffHistoryEntryCard
        }
    }

    /// Pushes the award-voting picker, which presents the `AwardVotingView`
    /// breakdown as a sheet, so the breakdown has a clean pushed parent.
    private var awardVotingEntryCard: some View {
        entryCard(icon: "trophy.fill", title: "Award Voting",
                  caption: "MVP, Cy Young, Rookie of the Year by season") {
            open(.awards, AwardVotingBrowserDestination())
        }
    }

    /// Pushes the by-year playoff bracket.
    private var playoffHistoryEntryCard: some View {
        entryCard(icon: "trophy.circle.fill", title: "Playoff History",
                  caption: "Postseason brackets by year") {
            open(.playoffs, PostseasonBracketDestination())
        }
    }

    /// One entry on the landing: icon, title, caption, chevron.
    private func entryCard(icon: String, title: String, caption: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(minWidth: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(SearchCardBackground())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
    }

    // MARK: - Heat sections

    /// One direction's section: a flame/snowflake header over labeled
    /// Hitters / Starters / Relievers sub-rows (each side is rated
    /// differently, so they're kept visually distinct). Empty sub-rows are
    /// omitted so a side with no qualifiers doesn't leave a dangling label.
    @ViewBuilder
    private func heatSection(
        title: String, icon: String, iconColor: Color,
        hitters: [HeatLeader], starters: [HeatLeader], relievers: [HeatLeader],
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(iconColor)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 16)

            if !hitters.isEmpty {
                heatSubRow(label: "Hitters", leaders: hitters)
            }
            if !starters.isEmpty {
                heatSubRow(label: "Starters", leaders: starters)
            }
            if !relievers.isEmpty {
                heatSubRow(label: "Relievers", leaders: relievers)
            }
        }
    }

    private func heatSubRow(label: String, leaders: [HeatLeader]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(leaders) { leader in
                        heatCardButton(leader)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    /// A heat card resolves its lightweight `HeatLeader` to a full
    /// `PlayerSearchResult` (for a complete profile header) on tap, then
    /// pushes it onto the nav stack.
    private func heatCardButton(_ leader: HeatLeader) -> some View {
        Button {
            guard resolvingHeatId == nil else { return }
            resolvingHeatId = leader.player_id
            Task {
                if let player = await viewModel.resolveHeatPlayer(leader.player_id) {
                    stack.path.append(player)
                }
                resolvingHeatId = nil
            }
        } label: {
            HeatPlayerCard(leader: leader, isResolving: resolvingHeatId == leader.player_id)
        }
        .buttonStyle(.plain)
    }

    /// Opens Ask, as the sparkle button on Home and Scores does.
    private var askEntryCard: some View {
        entryCard(icon: "sparkles", title: "Ask a Question",
                  caption: "Type a stats question in your own words") {
            scene.ask.presented = true
        }
    }

    /// Discovery entry point for the Player Comparison feature — opens an
    /// empty comparison the user fills in from scratch.
    private var compareEntryCard: some View {
        entryCard(icon: "person.2.crop.square.stack.fill", title: "Compare Players",
                  caption: "Stack 2–4 players side by side") {
            showingCompare = true
        }
    }

    private func browseShelf(
        title: String,
        players: [PlayerSearchResult],
        hidesTitle: Bool = false,
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)
                .opacity(hidesTitle ? 0 : 1)
                .accessibilityHidden(hidesTitle)

            if twoPanes {
                // Room for every card at once.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 12, alignment: .leading)], spacing: 12) {
                    if players.isEmpty {
                        ForEach(0..<10, id: \.self) { _ in BrowseCard.placeholder }
                    }
                    ForEach(players) { player in
                        NavigationLink(value: player) { BrowseCard(player: player) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            } else if players.isEmpty {
                // The fetch hasn't landed yet (or every id failed).
                // Render a row of skeleton cards so the layout doesn't
                // pop on first paint.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(0..<6, id: \.self) { _ in
                            BrowseCard.placeholder
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollClipDisabled()       // the scroll view would cut the shadows off square
                .disabled(true)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(players) { player in
                            NavigationLink(value: player) {
                                BrowseCard(player: player)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollClipDisabled()       // the scroll view would cut the shadows off square
            }
        }
    }
}

// MARK: - TeamResultRow

/// A club in the results: its colour, name and abbreviation.
private struct TeamResultRow: View {
    let team: MLBTeamCatalog.Entry
    var showsChevron = true

    var body: some View {
        HStack(spacing: 12) {
            TeamColorSwatch(code: team.lahmanCode, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(team.fullName)
                    .font(.title3.weight(.semibold))
                Text(team.abbreviation)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

// MARK: - HeatPlayerCard

/// Compact horizontally-scrollable card for the Hot/Cold shelves. No
/// headshot — a tier flame/snowflake + label up top, then name + position·
/// team. Reuses `HeatTierStyle` so colors/icons match the profile meter.
private struct HeatPlayerCard: View {
    let leader: HeatLeader
    var isResolving: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    /// Team brand color drives the per-card identity now — no repeated
    /// heat icon (the section header already says hot/cold, and the row is
    /// sorted hottest-first so position implies intensity).
    private var tint: Color {
        TeamColors.color(for: leader.team_code) ?? .accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(leader.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text(detailLine ?? " ")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: 132, alignment: .leading)
        .padding(12)
        .background(cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
        .overlay {
            if isResolving { ProgressView().controlSize(.small) }
        }
        .opacity(isResolving ? 0.55 : 1)
    }

    /// Glass base + a soft team-color wash, matching the player-profile
    /// header's adaptive 4-stop gradient exactly (stronger in dark mode so
    /// the tint registers). Subtle enough that `.primary` text keeps
    /// contrast across all 30 team colors in both appearances.
    private var cardBackground: some View {
        let isDark = colorScheme == .dark
        return RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: tint.opacity(isDark ? 0.25  : 0.18 ), location: 0.0),
                                .init(color: tint.opacity(isDark ? 0.21  : 0.14 ), location: 0.30),
                                .init(color: tint.opacity(isDark ? 0.056 : 0.035), location: 0.70),
                                .init(color: .clear,                                location: 1.00),
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
            }
    }

    /// Darker shade of the team color for the card edge. Darkened more in
    /// light mode (where a true darker tint reads cleanly); darkened less
    /// in dark mode so the edge doesn't vanish against the dark glass.
    private var borderColor: Color {
        let isDark = colorScheme == .dark
        return darkened(tint, by: isDark ? 0.08 : 0.25).opacity(isDark ? 0.7 : 0.6)
    }

    /// Reduce a color's HSB brightness for a genuinely darker shade (not
    /// just a more opaque one).
    private func darkened(_ color: Color, by amount: Double) -> Color {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(
            hue: Double(h), saturation: Double(s),
            brightness: max(0, Double(b) - amount), opacity: Double(a),
        )
    }

    /// "SS · NYY" / "RF" / "Team" — position first, then resolved team code.
    private var detailLine: String? {
        let pos = leader.position?.browseNonEmpty
        let team = leader.team_code?.browseNonEmpty.map { teamAbbreviation(for: $0) }
        switch (pos, team) {
        case let (p?, t?): return "\(p) · \(t)"
        case let (p?, nil): return p
        case let (nil, t?): return t
        default: return nil
        }
    }
}

// MARK: - Card surface

/// Search's card: the same solid surface as the leaderboard list, with the shadow
/// on the shape alone. A translucent material under a view-level shadow showed the
/// shadow THROUGH the card in light mode, so the cards read as grey smudges.
private struct SearchCardBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(.secondarySystemGroupedBackground))
            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
    }
}

// MARK: - BrowseCard

/// Compact horizontally-scrollable card for the discover shelf.
/// Glass background to match the row's headshot ring and the rest of
/// the app's ultra-thin-material cards.
private struct BrowseCard: View {
    let player: PlayerSearchResult
    /// Grows with the text, so a name isn't cut to three letters at the largest sizes.
    @ScaledMetric(relativeTo: .subheadline) private var width: CGFloat = 116

    // RECLAIMED, and the card shrinks with it — the width is pinned at 116pt
    // but the height was only ever the sum of its parts, so losing the 64pt
    // disc takes the card from ~136pt to ~64pt. The shelf becomes a row of
    // name chips rather than a row of portraits. `placeholder` below mirrors
    // this exactly; the two must stay in step or the skeleton-to-real swap
    // stops being invisible.
    var body: some View {
        VStack(spacing: 8) {
            Text(player.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .multilineTextAlignment(.center)
            Text(detailLine ?? " ")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: width)
        .padding(.vertical, 12)
        .padding(.horizontal, 8)
        .background(SearchCardBackground())
        .foregroundStyle(.primary)
    }

    /// Skeleton card: the real card's own lines of text, blank, with a grey bar on each, so it is the
    /// same size at every text size and nothing moves when the player lands.
    static var placeholder: some View { Placeholder() }

    private struct Placeholder: View {
        @ScaledMetric(relativeTo: .subheadline) private var width: CGFloat = 116

        var body: some View {
            VStack(spacing: 8) {
                Text(" ").font(.subheadline.weight(.semibold)).frame(width: width * 0.7).overlay { bar(12) }
                Text(" ").font(.caption2).frame(width: width * 0.48).overlay { bar(10) }
            }
            .frame(width: width)
            .padding(.vertical, 12)
            .padding(.horizontal, 8)
            .background(SearchCardBackground())
            .accessibilityHidden(true)
        }

        private func bar(_ height: CGFloat) -> some View {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color(.systemGray5))
                .frame(height: height)
        }
    }

    /// "OF · NYY" / "RF" / "Team" — same precedence the row uses
    /// (position first, then team code), just compacted for the
    /// 116-pt card width. Lahman codes (`LAN`, `NYA`, `SLN`, …) get
    /// resolved to fan-facing abbreviations via the same lookup the
    /// Leaderboards tab uses, so the card never reads "LAN".
    private var detailLine: String? {
        let pos = player.position?.browseNonEmpty
        let team = player.teamCode?.browseNonEmpty.map { teamAbbreviation(for: $0) }
        switch (pos, team) {
        case let (p?, t?): return "\(p) · \(t)"
        case let (p?, nil): return p
        case let (nil, t?): return t
        default: return nil
        }
    }
}

private extension String {
    /// Returns nil when the string is empty; otherwise self. Prefixed
    /// to avoid colliding with the row's private `nonEmpty` in the
    /// neighboring file (Swift extensions don't conflict across
    /// files but the duplicate name is confusing to readers).
    var browseNonEmpty: String? { isEmpty ? nil : self }
}

#Preview {
    SearchView(stack: SearchSceneState())
}
