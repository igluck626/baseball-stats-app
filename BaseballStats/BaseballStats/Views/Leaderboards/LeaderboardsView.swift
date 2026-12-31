//
//  LeaderboardsView.swift
//  BaseballStats
//
//  Leaderboards tab — top 25 players for a given (player kind, stat, year).
//  UI: Batting/Pitching segmented control, stat menu, season menu in the
//  toolbar, ranked list below. Tapping a row navigates to the existing
//  PlayerProfileView. Defaults: current year, Batting, WAR.
//

import SwiftUI

/// The Leaders tab, reading its stack and filters from this window's store
/// (`SceneState.leaders`), so a resize or a fold keeps them. See `SceneState`.
struct LeadersTab: View {
    @EnvironmentObject private var scene: SceneState

    var body: some View {
        LeaderboardsView(leaders: scene.leaders)
    }
}

struct LeaderboardsView: View {
    /// The window's Leaders stack (see `SceneState`); its view model holds the
    /// filters. The stack's path: value-based `NavigationLink`s append to it
    /// whether or not a binding was supplied, so supplying one changes nothing
    /// about them — it only makes a programmatic push possible, which is what a
    /// box score needs.
    @ObservedObject private var leaders: LeadersSceneState
    @ObservedObject private var viewModel: LeaderboardsViewModel
    /// Cross-tab deeplink coordinator — read here so we can apply
    /// (and clear) a pending leaderboard destination when other tabs
    /// route the user into this one (e.g. "View on the all-time
    /// leaderboard" from the player profile's All-Time Rankings).
    @EnvironmentObject private var navigation: AppNavigation
    /// Available here because Leaders is a real tab, inside the TabView that
    /// `ContentView` publishes both objects to. Sheets cannot rely on this.
    @EnvironmentObject private var liveStore: LiveGameStore
    /// Secondary filters (league, team, year-range) collapse behind a
    /// toggle by default so the list gets maximum vertical real
    /// estate — the previous always-visible layout left only ~4
    /// player rows. Primary navigation (mode pills, kind toggle,
    /// stat picker) stays pinned at the top regardless.
    @State private var showFilters = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// Hashable identifier for the `.task(id:)` modifier. The VM
    /// owns all the actual filter state and a `commitToken` that
    /// bumps once per debounced commit (200ms for menu changes,
    /// 500ms for slider drags) plus once per "Show more" tap. Rapid
    /// sequential filter changes coalesce into a single token bump
    /// — that's the whole point of routing the FetchKey through one
    /// scalar instead of the previous tuple of every field.
    private struct FetchKey: Hashable {
        let token: Int
    }

    private var fetchKey: FetchKey {
        FetchKey(token: viewModel.commitToken)
    }

    init(leaders: LeadersSceneState) {
        self.leaders = leaders
        self.viewModel = leaders.model
    }

    var body: some View {
        // A ZStack, not a Group: the modifiers below must outlive the switch
        // between one page and two, or a fold would load the board again.
        ZStack {
            // Nothing until measured, so a wide window never flashes the one page.
            if leaders.width == 0 { backgroundGradient } else { panes }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { leaders.width = $0 }
        .onChange(of: leaders.path.isEmpty) { _, empty in
            if empty { leaders.chosenPlayerId = nil }
        }
        // The window keeps this path across a resize or a fold (see SceneState).
        .scenePathPersistence(leaders, key: "leaders")
        // Single source of truth for fetching — runs once on mount and
        // again whenever any selection field changes. SwiftUI cancels
        // the in-flight fetch automatically when the id changes mid-
        // request, so there's no chance of a stale response landing.
        .task(id: fetchKey) {
            await viewModel.load()
        }
        // Every filter onChange routes through one of two VM helpers:
        //   • filterDidChange — 200ms debounce (menu / segmented taps)
        //   • rangeDidChange  — 500ms debounce (year-range slider)
        // Both clear `error` synchronously, reset pagination, and bump
        // `commitToken` after the wait. The `.task(id:)` above only
        // re-fires when the token actually changes, so rapid taps
        // collapse into a single API call.
        .onChange(of: viewModel.playerKind) { _, _ in
            viewModel.resetStatForCurrentKind()
            viewModel.filterDidChange()
        }
        .onChange(of: viewModel.selectedStat) { _, _ in
            viewModel.filterDidChange()
        }
        .onChange(of: viewModel.selectedYear) { _, _ in
            viewModel.filterDidChange()
        }
        .onChange(of: viewModel.selectedLeague) { _, _ in
            viewModel.resetTeamIfHidden()
            viewModel.filterDidChange()
        }
        .onChange(of: viewModel.selectedTeam) { _, _ in
            viewModel.filterDidChange()
        }
        .onChange(of: viewModel.selectedMode) { _, _ in
            viewModel.filterDidChange()
        }
        .onChange(of: viewModel.selectedYearFrom) { _, _ in
            viewModel.rangeDidChange()
        }
        .onChange(of: viewModel.selectedYearTo) { _, _ in
            viewModel.rangeDidChange()
        }
        // Deeplink hookup — apply any pending destination on first
        // mount and on every subsequent change. .onAppear handles
        // the case where the deeplink was queued *before* this view
        // existed (cold-start path); .onChange handles the live case
        // where the user is already on this tab and another view
        // pushes a fresh destination.
        .onAppear { applyPendingDestination() }
        .onChange(of: navigation.pendingLeaderboardDestination) { _, _ in
            applyPendingDestination()
        }
    }

    // MARK: - One page or two

    private var twoPanes: Bool {
        LeadersLayout.twoPanes(width: leaders.width,
                               regular: horizontalSizeClass == .regular && verticalSizeClass == .regular,
                               accessibilityText: dynamicTypeSize.isAccessibilitySize)
    }

    /// The same path either way, so a fold keeps the open player: on one page he
    /// is pushed over the list, on two he is beside it.
    private var stackContext: BoxScoreContext {
        BoxScoreContext(
            path: $leaders.path,
            owningTab: .leaders,
            navigation: navigation,
            liveStore: liveStore,
            listIsBeside: twoPanes,
            drawsOwnBack: twoPanes && tabsFloat,
            firstPlayerShown: { leaders.chosenPlayerId = $0.player_id }
        )
    }

    /// An iPad floats its tabs over the middle of the window, on the row where a
    /// navigation bar keeps its Back button.
    private var tabsFloat: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// One stack for both layouts, with the list added beside it when there's room.
    /// Swapping one stack for another as a Duo folds emptied the path now and then,
    /// which closed the open player.
    ///
    /// A list and a stack in a row rather than a `NavigationSplitView`: opened by
    /// switching tabs on an iPad (iOS 27), a split view keeps a blank strip under
    /// the tabs until the window turns.
    private var panes: some View {
        HStack(spacing: 0) {
            if twoPanes {
                listPane
                    .frame(width: LeadersLayout.listWidth(window: leaders.width))
            }
            NavigationStack(path: $leaders.path) {
                Group {
                    if !twoPanes {
                        listScreen
                    } else if let leader = viewModel.entries.first?.player {
                        // Nobody chosen yet: whoever leads the board.
                        PlayerProfileView(player: leader, boxScoreContext: stackContext)
                            .id(leader.player_id)
                    } else {
                        backgroundGradient
                    }
                }
                .leadersDestinations(stackContext)
            }
            .environment(\.warMethodOnPath, twoPanes)
            .overlay(alignment: .topLeading) {
                if twoPanes, tabsFloat, LeadersLayout.showsBack(depth: leaders.path.count,
                                                                firstIsPlayer: leaders.chosenPlayerId != nil) {
                    backButton
                }
            }
        }
        // Below the floating tabs, which covered the list's heading.
        .safeAreaPadding(.top, twoPanes && tabsFloat ? LeadersLayout.floatingTabsHeight : 0)
    }

    private var backButton: some View {
        Button {
            if !leaders.path.isEmpty { leaders.path.removeLast() }
        } label: {
            Image(systemName: "chevron.left")
                .font(.title3.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel("Back")
        .padding(.leading, 12)
        .padding(.top, 4)
    }

    /// The list beside a player, under its own heading. A navigation bar here
    /// would set the list in from the unfolded Duo's tabs, a column away.
    private var listPane: some View {
        ZStack {
            backgroundGradient
            VStack(spacing: 0) {
                Text("Leaders")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .overlay(alignment: .trailing) {
                        if viewModel.selectedMode.usesYear {
                            Menu { yearPicker } label: { MenuPillLabel(text: String(viewModel.selectedYear)) }
                                .accessibilityLabel("Year, \(String(viewModel.selectedYear))")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                content
            }
        }
    }

    private var listScreen: some View {
        ZStack {
            backgroundGradient
            content
        }
        .navigationTitle("Leaders")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Year picker only meaningful in season mode —
                // all-time / career take their scope from the whole
                // database. Hidden via the if rather than disabled
                // so the toolbar doesn't carry a stale-looking
                // greyed control.
                if viewModel.selectedMode.usesYear {
                    yearMenu
                }
            }
        }
    }

    /// Two pages: shows a player beside the list, in place of whoever was there.
    private func show(_ entry: LeaderboardEntry) {
        var path = NavigationPath()
        path.append(entry.player)
        var swap = Transaction()
        swap.disablesAnimations = true
        withTransaction(swap) {
            leaders.path = path
            leaders.chosenEntryId = entry.id
            leaders.chosenPlayerId = entry.player.player_id
        }
    }

    /// Consume the one-shot deeplink. Setting `playerKind` triggers
    /// the View's existing onChange handler, which calls
    /// `resetStatForCurrentKind()` and would otherwise overwrite our
    /// desired stat back to the kind's default. Setting `selectedStat`
    /// inside a follow-up Task pushes the write to the next runloop
    /// tick, so it lands after the kind-onChange has fired and reset
    /// the stat — at which point our explicit value sticks.
    private func applyPendingDestination() {
        guard let dest = navigation.pendingLeaderboardDestination else { return }
        // Clear any prior error and force the loading flag up front
        // so the View's `list` branch picks ProgressView over the
        // error card during the gap between this tab-switch and the
        // debounced fetch landing. Without this, a stale "Couldn't
        // Load Leaderboard" can flash for ~200ms (filter debounce)
        // before the new fetch completes.
        viewModel.error = nil
        viewModel.isLoading = true
        viewModel.playerKind = dest.playerKind
        viewModel.selectedMode = dest.mode
        Task { @MainActor in
            viewModel.selectedStat = dest.stat
        }
        navigation.pendingLeaderboardDestination = nil
    }

    // MARK: - Chrome

    private var backgroundGradient: some View {
        LinearGradient(
            colors: [Color(.systemGray6), Color(.systemBackground)],
            startPoint: .top, endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    /// Year picker — current year down to 1900, newest first. The
    /// modern game's record-keeping starts in 1901, but Lahman carries
    /// usable counting-stat rows for 1900 so we extend that far back.
    /// Pre-1900 NL / "deadball-era" seasons exist in the archive but
    /// lack many of the columns (BB rules, sac flies) and would skew
    /// rate leaderboards unfairly — so 1900 is the floor.
    private var yearMenu: some View {
        yearPicker
            .pickerStyle(.menu)
            .labelsHidden()
    }

    private var yearPicker: some View {
        let years = Array((1900...LeaderboardsViewModel.currentYear).reversed())
        return Picker("Year", selection: $viewModel.selectedYear) {
            ForEach(years, id: \.self) { year in
                Text(String(year)).tag(year)
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 10) {
            // Primary nav stays pinned. League / team / year-range
            // collapse behind the filter toggle in `kindAndStatBar` so
            // the list below has full breathing room by default.
            VStack(spacing: 10) {
                modePicker
                kindAndStatBar
                if LeaderboardsViewModel.warStats.contains(viewModel.selectedStat) {
                    warMethodLink
                }
                if showFilters {
                    secondaryFilters
                        // Slide down from the top edge + fade, so
                        // the panel reads as expanding out of the
                        // filter button above it.
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .readableContentWidth()

            // ...but the list itself sits flush so the inset-grouped
            // card spans nearly the full screen, giving the player
            // name + team line as much room as possible.
            list
        }
    }

    /// Tap-to-expand year-range picker. Collapsed: one-line chip
    /// reading "Year range  1871 – 2026". Expanded: From / To sliders
    /// reveal underneath. All chrome lives inside the component now.
    private var yearRangePicker: some View {
        YearRangeSlider(
            lowerValue: $viewModel.selectedYearFrom,
            upperValue: $viewModel.selectedYearTo,
            bounds: LeaderboardsViewModel.yearRangeBounds
        )
        .padding(.horizontal, 4)
    }

    /// Season / All-Time / Career segmented control sitting above the
    /// kind toggle. Drives both the API request shape (year on/off)
    /// and the toolbar year picker's visibility.
    private var modePicker: some View {
        Picker("Mode", selection: $viewModel.selectedMode) {
            ForEach(LeaderboardsViewModel.Mode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    /// Top control row — kind (segmented) flexes on the left, stat
    /// menu pill in the middle, filter toggle icon on the right. The
    /// filter toggle reveals / hides the secondary filters panel
    /// below the row.
    private var kindAndStatBar: some View {
        // Accessibility sizes: Batting/Pitching take their own line.
        let row = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return row {
            Picker("Kind", selection: $viewModel.playerKind) {
                ForEach(LeaderboardsViewModel.PlayerKind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: .infinity)

            HStack(spacing: 10) {
                statMenu
                filterToggleButton
            }
        }
    }

    /// SF-symbol button that toggles the secondary-filters panel.
    /// Renders filled + accent-tinted when any of league / team /
    /// year-range is off its default, so the user can tell at a
    /// glance that something is narrowing the leaderboard even
    /// while the panel is collapsed.
    private var filterToggleButton: some View {
        let active = hasActiveFilters
        return Button {
            // withAnimation here (rather than .animation(_:value:) on
            // the parent) so the slide is bounded to this toggle's
            // state change and doesn't accidentally animate
            // unrelated re-renders.
            withAnimation(.spring(response: 0.3)) {
                showFilters.toggle()
            }
        } label: {
            Image(systemName: active
                  ? "line.3.horizontal.decrease.circle.fill"
                  : "line.3.horizontal.decrease.circle")
                .font(.title3)
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .symbolRenderingMode(.hierarchical)
        }
        .accessibilityLabel("Filters")
        .accessibilityHint(showFilters ? "Tap to hide filters" : "Tap to show filters")
    }

    /// Collapsible panel — league segmented, team menu, and the
    /// year-range slider (only when the active mode actually uses a
    /// range). Wrapped here so the conditional rendering in `content`
    /// stays one line.
    @ViewBuilder
    private var secondaryFilters: some View {
        VStack(spacing: 10) {
            leaguePicker
            teamPicker
            if !viewModel.selectedMode.usesYear {
                yearRangePicker
            }
        }
    }

    /// True when any of the collapsible filters is off its default.
    /// Drives the toggle button's "active" highlight. Excludes the
    /// year range in Season mode since the slider isn't sent to the
    /// backend in that mode anyway.
    private var hasActiveFilters: Bool {
        if viewModel.selectedLeague != .all { return true }
        if viewModel.selectedTeam.apiCode != nil { return true }
        if !viewModel.selectedMode.usesYear {
            let bounds = LeaderboardsViewModel.yearRangeBounds
            if viewModel.selectedYearFrom != bounds.lowerBound { return true }
            if viewModel.selectedYearTo   != bounds.upperBound { return true }
        }
        return false
    }

    /// All / AL / NL segmented filter sitting under the kind toggle.
    /// Maps to the backend's optional `league` query param via
    /// `LeagueFilter.apiValue`.
    private var leaguePicker: some View {
        Picker("League", selection: $viewModel.selectedLeague) {
            ForEach(LeaderboardsViewModel.LeagueFilter.allCases) { league in
                Text(league.label).tag(league)
            }
        }
        .pickerStyle(.segmented)
    }

    /// Full-width Menu picker for team selection — defaults to "All
    /// Teams". The list narrows based on the active league filter so
    /// AL + NL-only teams (e.g. Yankees while NL is selected) can't
    /// produce a guaranteed-empty leaderboard.
    private var teamPicker: some View {
        Menu {
            Picker("Team", selection: $viewModel.selectedTeam) {
                ForEach(viewModel.availableTeams) { team in
                    Text(team.displayName).tag(team)
                }
            }
        } label: {
            HStack {
                Text(viewModel.selectedTeam.displayName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    /// Shown while WAR is the chosen stat: opens "How we calculate WAR" (the ⓘ approved for the WAR board).
    private var warMethodLink: some View {
        // A value on the path, so on a wide window it opens in the player's pane.
        Button {
            leaders.path.append(WARMethodDestination())
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("How we calculate WAR")
                Image(systemName: "info.circle")
                    .accessibilityHidden(true)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("leaderboardWarInfo")
    }

    private var statMenu: some View {
        Menu {
            Picker("Stat", selection: $viewModel.selectedStat) {
                ForEach(viewModel.availableStats, id: \.self) { stat in
                    Text(LeaderboardsViewModel.displayName(stat)).tag(stat)
                }
            }
        } label: {
            MenuPillLabel(text: LeaderboardsViewModel.shortName(viewModel.selectedStat))
        }
    }

    @ViewBuilder
    private var list: some View {
        if viewModel.isLoading && viewModel.entries.isEmpty {
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = viewModel.error,
                  viewModel.entries.isEmpty,
                  !viewModel.isRangeAdjusting {
            // Don't paint the error UI while the user is mid-drag on
            // the year-range slider — the next debounced fetch is
            // about to land. Showing a transient "Couldn't load…"
            // card during slider interaction reads as a hard failure
            // even though it's just an in-flight request the user
            // is about to supersede anyway.
            errorState(error)
        } else if viewModel.isReplacing && viewModel.entries.isEmpty {
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.entries.isEmpty,
                  !viewModel.isRangeAdjusting {
            emptyState
        } else if !viewModel.entries.isEmpty {
            resultsList
        }
        // else: dragging in-flight with no cached results yet —
        // render nothing (the slider stays interactive at the top).
    }

    private var resultsList: some View {
        let shared = PlayerSearchResult.sharedNames(in: viewModel.entries.map(\.player))
        let highlighted = twoPanes ? highlightedEntry : nil
        return List {
            ForEach(viewModel.entries) { entry in
                let row = LeaderboardRow(entry: entry, format: rowFormat, showHeat: showHeat,
                                         // A season board's year is in the toolbar; only All-Time rows need their own.
                                         showsYear: viewModel.shownMode != .season,
                                         statName: LeaderboardsViewModel.displayName(viewModel.shownStat),
                                         sharesName: entry.player.sharesName(in: shared),
                                         showsChevron: !twoPanes)
                Group {
                    if twoPanes {
                        Button { show(entry) } label: { row.contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(entry.id == highlighted ? .isSelected : [])
                    } else {
                        ZStack {
                            NavigationLink(value: entry.player) { EmptyView() }
                                .opacity(0)
                            row
                        }
                    }
                }
                .listRowBackground(twoPanes ? rowBackground(highlighted: entry.id == highlighted) : nil)
                // Reclaims the vertical half of `.insetGrouped`'s default row
                // inset: 6 rows fit before, 8 after, with the row itself
                // untouched at 56pt — no font, padding or line count changes.
                //
                // The horizontal 16 is NOT arbitrary and must not be dropped:
                // `listRowInsets` replaces ALL FOUR edges, so specifying only
                // the vertical would zero the sides and shove the rows against
                // the card edge. 16 is the measured default — content sits
                // 65.0pt from the screen edge with no modifier, and 16 keeps it
                // there (20 pushed it to 68.7pt, which is how this was caught).
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                .listRowSeparatorTint(Color(.systemGray4))
            }
            if viewModel.canLoadMore {
                showMoreRow
                    .listRowBackground(twoPanes ? rowBackground(highlighted: false) : nil)
            }
        }
        .listStyle(.insetGrouped)
        // The style's own top margin left an empty strip under the controls, "How we calculate WAR" most of all.
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .refreshable { await viewModel.refresh() }
        // Beside a player the list has no screen edge on its right to take a margin from.
        .readableListWidth(narrowMargin: twoPanes ? 16 : nil)
        // Rows of the last choice, while the new board loads.
        .opacity(viewModel.isReplacing ? 0.3 : 1)
        .allowsHitTesting(!viewModel.isReplacing)
        .accessibilityHidden(viewModel.isReplacing)
        .overlay {
            if viewModel.isReplacing { ProgressView().controlSize(.large) }
        }
        .animation(.easeInOut(duration: 0.15), value: viewModel.isReplacing)
    }

    /// The row of the player beside the list. All-Time can list one player several
    /// times: the row that was tapped, or else the first of them.
    private var highlightedEntry: LeaderboardEntry.ID? {
        let id = LeadersLayout.highlighted(chosen: leaders.chosenPlayerId, pathIsEmpty: leaders.path.isEmpty,
                                           first: viewModel.entries.first?.player.player_id)
        let rows = viewModel.entries.filter { $0.player.player_id == id }
        return (rows.first { $0.id == leaders.chosenEntryId && !leaders.path.isEmpty } ?? rows.first)?.id
    }

    /// The one-page list's own card, with the open player's row tinted.
    private func rowBackground(highlighted: Bool) -> some View {
        ZStack {
            Color(.secondarySystemGroupedBackground)
            if highlighted { Color.accentColor.opacity(0.16) }
        }
    }

    /// Footer row inside the inset-grouped card. A button styled to
    /// blend with the card chrome (no row chevron, accent color text)
    /// that bumps the displayed limit by one page until it caps at 100.
    /// Hidden via `viewModel.canLoadMore` once the cap is reached or
    /// the dataset is exhausted.
    private var showMoreRow: some View {
        Button {
            // Just bumps displayedLimit — the .task(id: fetchKey) above
            // sees the new key and fires the load.
            viewModel.loadMore()
        } label: {
            HStack {
                Spacer()
                if viewModel.isLoadingMore {
                    ProgressView()
                } else {
                    Text("Show more")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .disabled(viewModel.isLoadingMore)
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
    }

    private func errorState(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't load leaders", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") { Task { await viewModel.load() } }
                .buttonStyle(.borderedProminent)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No leaders", systemImage: "list.number")
        } description: {
            Text("No \(LeaderboardsViewModel.displayName(viewModel.selectedStat)) leaders for \(emptyStateScope).")
        }
    }

    /// "2026" in season mode, "all time" / "career" otherwise — keeps
    /// the empty-state copy honest about which window the user is on.
    private var emptyStateScope: String {
        switch viewModel.selectedMode {
        case .season:  return String(viewModel.selectedYear)
        case .allTime: return "all time"
        case .career:  return "career"
        }
    }

    /// Display format for the trailing value cell. Picks the right number
    /// of decimal places per stat. WAR and IP both render one decimal,
    /// but IP uses the grouped variant so career IP reads as
    /// "7,356.0" — career WAR stays plain since it never crosses
    /// 999.
    private var rowFormat: LeaderboardRow.ValueFormat {
        LeaderboardRow.valueFormat(for: viewModel.shownStat)
    }

    /// The hot/cold form badge only makes sense on current-season data —
    /// heat is last-15-games / last-5-starts form. A 1961 Maris or a 2024
    /// leader showing "hot" would reflect today's form, not theirs. So
    /// gate it to Season mode on the current year; hide for past seasons,
    /// all-time, and career.
    private var showHeat: Bool {
        viewModel.shownMode == .season
            && viewModel.selectedYear == LeaderboardsViewModel.currentYear
    }
}

/// Pushes "How we calculate WAR" from Leaders. Codable, like every value on a saved path.
struct WARMethodDestination: Hashable, Codable {}

private extension View {
    /// What the Leaders stack can push: the app's shared pages and the WAR one.
    func leadersDestinations(_ context: BoxScoreContext) -> some View {
        stackDestinations(context)
            .navigationDestination(for: WARMethodDestination.self) { _ in
                WARMethodView().navigationBarBackButtonHidden(context.drawsOwnBack)
            }
    }
}

#Preview {
    LeadersTab()
        .environmentObject(SceneState())
}
