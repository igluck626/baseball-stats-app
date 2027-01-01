//
//  PlayerProfileView.swift
//  BaseballStats
//
//  Player detail screen: cinematic full-bleed header up top, then a
//  segmented control switching between Overview / Career / Game Logs.
//
//  Role handling: batter-only players see batting content directly;
//  pitcher-only players see pitching content directly; two-way players
//  (Ohtani, etc.) get an extra "Batting / Pitching" role picker above
//  the tab bar that drives both Overview and Career. Game Logs is still
//  a placeholder for everyone.
//

import Combine
import SwiftUI
import UIKit

/// Calendar year — single source of truth for "the current season"
/// used by every Overview-tab fetch (current-season stats card,
/// Recent Games window, rank lookups). File-private so the rank VM
/// can be instantiated in `PlayerProfileView.init` without depending
/// on a static on the surrounding struct.
fileprivate var currentOverviewSeason: Int {
    CurrentSeason.year
}

/// A player's profile. Its on-screen choices (tab, side, Career table settings,
/// Game Logs year and scope) come from the window's `ProfileUIStore`, keyed by
/// player, so a resize or size-class change keeps them; where no store was
/// injected the profile keeps its own for its lifetime, as it always did.
struct PlayerProfileView: View {
    let player: PlayerSearchResult
    var boxScoreContext: BoxScoreContext?
    @Environment(\.profileUIStore) private var store
    /// Pins the state this view resolved, so it keeps the same object for its
    /// whole life even if the store later drops the player.
    @StateObject private var holder = ProfileUIHolder()

    init(player: PlayerSearchResult, boxScoreContext: BoxScoreContext? = nil) {
        self.player = player
        self.boxScoreContext = boxScoreContext
    }

    var body: some View {
        PlayerProfileScreen(player: player, boxScoreContext: boxScoreContext,
                            ui: holder.resolve(player: player, store: store))
    }
}

@MainActor
private final class ProfileUIHolder: ObservableObject {
    private var ui: ProfileUIState?
    func resolve(player: PlayerSearchResult, store: ProfileUIStore?) -> ProfileUIState {
        if let ui { return ui }
        let resolved = store?.state(for: player) ?? ProfileUIState(player: player)
        ui = resolved
        return resolved
    }
}

struct PlayerProfileScreen: View {
    let player: PlayerSearchResult
    /// What this profile needs to open a box score, when its host stack can.
    ///
    /// ⚠️ NIL IS THE CAPABILITY TEST, not an omission — see `BoxScoreContext`.
    /// Carried rather than unpacked because `AwardVotingView`, presented from
    /// here, needs the same thing to open a box score of its own.
    var boxScoreContext: BoxScoreContext?

    /// The `game_id` currently being resolved, so its row can show a spinner.
    @State private var pendingGameLogId: String?
    /// Set when a resolve fails for a reason that may not recur — the tap
    /// stays available. A row that could never resolve is not tappable in the
    /// first place, so this only ever holds a transient failure.
    @State private var gameLogTapError: String?
    @StateObject private var viewModel: PlayerViewModel
    /// Current-season rank lookups for the Overview grid. One VM per
    /// role so two-way players (Ohtani) get independent loads when
    /// they toggle between the batting and pitching Overview tabs.
    @StateObject private var battingRanksVM:  CurrentSeasonRanksViewModel
    @StateObject private var pitchingRanksVM: CurrentSeasonRanksViewModel
    /// This profile's choices, from the window's store (see `PlayerProfileView`).
    /// The properties below read and write through it.
    @ObservedObject private var ui: ProfileUIState
    private var selectedTab: Tab {
        get { ui.selectedTab } nonmutating set { ui.selectedTab = newValue }
    }
    /// nil until the user explicitly toggles. While nil, the picker
    /// reflects `defaultRole`, which depends on the loaded VM data
    /// (two-way → batting; pitcher with batting history → pitching).
    private var selectedRole: Role? {
        get { ui.selectedRole } nonmutating set { ui.selectedRole = newValue }
    }

    // Career-table column visibility. Sets contain the keys for every
    // optional column the user wants to show; core columns (WAR/G/PA/AB
    // for batting, WAR/G for pitching) are always rendered regardless.
    @State private var showingColumnFilter = false
    /// Traded seasons whose club rows are showing, keyed by role and year
    /// (`tradedKey`). Collapsed by default. View state, deliberately not part of
    /// `ProfileUIState`: it survives a push from this page (a box score and
    /// back) because the page stays in the stack, and dies when the page is
    /// popped — never restored, never carried to a later visit.
    @State private var expandedTraded: Set<String> = []
    /// Career tab: regular-season table or the postseason one. Offered only
    /// when the side being shown has a postseason; otherwise it is ignored.
    private var careerScope: CareerScope {
        get { ui.careerScope } nonmutating set { ui.careerScope = newValue }
    }
    /// The postseason season whose rounds sheet is showing.
    @State private var postseasonSheet: PostseasonSheetItem?
    private var visibleBattingColumns: Set<String> {
        get { ui.visibleBattingColumns } nonmutating set { ui.visibleBattingColumns = newValue }
    }
    private var visiblePitchingColumns: Set<String> {
        get { ui.visiblePitchingColumns } nonmutating set { ui.visiblePitchingColumns = newValue }
    }

    // Career-table sort state. Default: most-recent season first
    // (chronological descending), matching the historical behavior.
    private var battingSort: CareerSort {
        get { ui.battingSort } nonmutating set { ui.battingSort = newValue }
    }
    private var pitchingSort: CareerSort {
        get { ui.pitchingSort } nonmutating set { ui.pitchingSort = newValue }
    }

    // Cross-tab navigation state — when the user taps a season row on
    // the Career tab, we set this year and flip selectedTab to .gameLogs.
    // GameLogsView binds to it so the picker syncs in both directions.
    private var gameLogYear: Int {
        get { ui.gameLogYear } nonmutating set { ui.gameLogYear = newValue }
    }
    /// Game Logs' Regular Season | Postseason, and the postseason shown —
    /// set together by the Overview's postseason card.
    private var gameLogScope: GameLogScope {
        get { ui.gameLogScope } nonmutating set { ui.gameLogScope = newValue }
    }
    private var postseasonGameLogYear: Int {
        get { ui.postseasonGameLogYear } nonmutating set { ui.postseasonGameLogYear = newValue }
    }

    /// Presents the award-voting sheet when the user taps an MVP /
    /// CY / ROY chiclet on a career row. Cleared on dismiss; the
    /// `.sheet(item:)` driver re-presents whenever a non-nil value
    /// is assigned, so a follow-up tap on a different chiclet
    /// re-opens the sheet with the new (award, year, league).
    @State private var presentingVoting: AwardVotingDestination?

    /// Career-table multi-season selection. Tapping a row's body
    /// (any cell except Year/Age) flips the year in and out of this
    /// set; 2+ selected years reveals the floating Compare bar at
    /// the bottom of the page, and tapping Compare opens the
    /// aggregate-summary sheet. Cleared on role flip so a batting-
    /// side selection doesn't bleed into the pitching table (or
    /// vice versa) and by the Clear button on the floating bar.
    private var selectedSeasons: Set<Int> {
        get { ui.selectedSeasons } nonmutating set { ui.selectedSeasons = newValue }
    }

    /// Drives the multi-year compare sheet. Decoupled from
    /// `selectedSeasons` so dismissing the sheet (drag-down or X)
    /// only closes the sheet — the selection stays intact and the
    /// floating Compare bar remains visible, ready to re-open with
    /// the same set or to be modified by toggling more rows.
    @State private var showingTotalsSheet: Bool = false

    /// Drives the cross-PLAYER comparison sheet (distinct from the
    /// same-player multi-season `showingTotalsSheet` above). Opened from
    /// the Career toolbar's "Compare" button, seeded with this player on
    /// whichever side (batting/pitching) is being viewed.
    @State private var showingPlayerCompare: Bool = false

    /// "Added to My Players" for a moment after the star is tapped.
    @State private var favoriteNote: String?
    @ObservedObject private var favorites = FavoritePlayersStore.shared

    /// The header's name is above the top edge, so the bar shows it.
    @State private var nameScrolledAway = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.listIsBeside) private var listIsBeside
    /// The page's measured width: one column or two.
    @State private var width: CGFloat = 0
    /// His cards beside his career (see `SideBySide`), where the page has the
    /// window to itself. Overview is then the left column rather than a tab.
    private var twoColumns: Bool {
        !listIsBeside && SideBySide.twoPanes(width: width,
                                             regular: horizontalSizeClass == .regular && verticalSizeClass == .regular,
                                             accessibilityText: typeSize.isAccessibilitySize)
    }
    /// The tab on screen. `selectedTab` keeps Overview through two columns, so
    /// folding a Duo goes back to it.
    private var shownTab: Tab {
        twoColumns && selectedTab == .overview ? .career : selectedTab
    }
    private var showsOverview: Bool { twoColumns ? !viewModel.isRetired : selectedTab == .overview }
    /// A folded iPhone stands its bar buttons in a column down one side and
    /// leaves the bar's title out. Every other window's sides match.
    @State private var barIsOnTheSide = false
    /// The name floats over the page instead of sitting in the bar.
    private var nameFloats: Bool { horizontalSizeClass == .regular || barIsOnTheSide }
    /// Tracks light vs. dark so the header's team-color backdrop can
    /// nudge its opacity up in dark mode (the tint reads weaker
    /// against the system dark background otherwise).
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    // Default to every togglable column on. Users opt out of stats
    // they don't care about; nothing is hidden behind a setting they
    // didn't know existed. Computed once from the filter groups so a
    // future addition to the groups picks up the default automatically.
    static let defaultBattingColumns: Set<String> = {
        Set(battingFilterGroups.flatMap { group in group.columns.map(\.key) })
    }()

    static let defaultPitchingColumns: Set<String> = {
        Set(pitchingFilterGroups.flatMap { group in group.columns.map(\.key) })
    }()

    enum Tab: String, CaseIterable, Identifiable {
        case overview  = "Overview"
        case career    = "Career"
        case gameLogs  = "Game Logs"
        var id: String { rawValue }
    }

    enum Role: String, CaseIterable, Identifiable {
        case batting  = "Batting"
        case pitching = "Pitching"
        var id: String { rawValue }
    }

    init(player: PlayerSearchResult,
         boxScoreContext: BoxScoreContext? = nil,
         ui: ProfileUIState) {
        self.player = player
        self.boxScoreContext = boxScoreContext
        self.ui = ui
        let vm = PlayerViewModel(player: player)
        _viewModel = StateObject(wrappedValue: vm)
        let season = currentOverviewSeason
        _battingRanksVM = StateObject(wrappedValue: CurrentSeasonRanksViewModel(
            playerId:  player.player_id,
            isPitcher: false,
            season:    season,
            teamCode:  player.teamCode
        ))
        _pitchingRanksVM = StateObject(wrappedValue: CurrentSeasonRanksViewModel(
            playerId:  player.player_id,
            isPitcher: true,
            season:    season,
            teamCode:  player.teamCode
        ))
        // The starting tab (Career for a retired player, Overview for an
        // active one) is `ProfileUIState`'s, set when the window first opens
        // this player.
    }

    var body: some View {
        // Outer ZStack so the column-filter overlay can slide up from
        // the bottom over the profile content. We render the overlay
        // ourselves instead of using .sheet — under iOS 26 the system
        // sheet card stamps its own opaque chrome that .presentation-
        // Background can't reliably clear, so a custom panel is the
        // only way to get a real glass effect.
        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if twoColumns { columns } else { oneColumn }
                    }
                    // The Overview's rank lines, asked for with everything else.
                    .task(id: showsOverview ? (showingBatting ? "bat" : "pit") : "") {
                        guard showsOverview else { return }
                        await (showingBatting ? battingRanksVM : pitchingRanksVM).load()
                    }
                    .readableContentWidth(twoColumns ? SideBySide.playerPageCap : ReadableContentWidth.standard)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                // Hide the default scroll content background; layer
                // the team-color tint on top of systemGroupedBackground
                // so the page reads as a single grouped surface with
                // a hint of brand color behind the header that fades
                // naturally into the stats content below.
                //
                // Layer order (front → back): content cards, gradient,
                // gray. `.background` modifiers stack with later ones
                // going deeper, so the gradient (applied first) sits
                // in front of the gray (applied second).
                //
                // Stops are shaped so the color holds through the
                // whole header + tab-selector region (top 30%), eases
                // through the first stat card (30→70%), and is gone
                // by the time the user scrolls into the lower cards.
                // Opacities multiplied by ~0.7 vs. the original curve
                // so the tint reads as a subtle atmospheric wash — the
                // brighter / more saturated team colors were coming
                // through as colored walls at full strength.
                // Dark-mode values stay proportionally higher so the
                // tint registers against system dark at all.
                .scrollContentBackground(.hidden)
                .background {
                    if let tint = TeamColors.color(for: player.teamCode) {
                        let isDark = colorScheme == .dark
                        LinearGradient(
                            // ~50% stronger than the previous values so the
                            // team color reads clearly (was too pale). Bumped
                            // in proportion with the Home page wash so the two
                            // surfaces stay in sync. Content sits on opaque
                            // cards, so dark-team primaries stay legible.
                            stops: [
                                .init(color: tint.opacity(isDark ? 0.375 : 0.27 ), location: 0.0),
                                .init(color: tint.opacity(isDark ? 0.315 : 0.21 ), location: 0.30),
                                .init(color: tint.opacity(isDark ? 0.084 : 0.052), location: 0.70),
                                .init(color: .clear,                               location: 1.00),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea()
                    }
                }
                .background(Color(.systemGroupedBackground).ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                // Material nav-bar matches the rest of the app's chrome.
                // No more transparent / dark-scheme overrides — the
                // header is no longer a cinematic photo, so the system
                // back chevron renders against the standard nav surface.
                .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
                // With the buttons down the side, all that is left of the bar
                // is a thin stripe of that material across the page.
                .toolbarBackgroundVisibility(barIsOnTheSide ? .hidden : .automatic, for: .navigationBar)
                .toolbar {
                    // Whose page this is, once the header has scrolled away.
                    // Not on an iPad: the tabs own the bar's one row there, and
                    // a title adds a second, blank until needed.
                    if !nameFloats {
                        ToolbarItem(placement: .principal) {
                            Text(player.name)
                                .font(.headline)
                                .lineLimit(1)
                                .opacity(nameScrolledAway ? 1 : 0)
                                .animation(.easeInOut(duration: 0.2), value: nameScrolledAway)
                                .accessibilityHidden(!nameScrolledAway)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) { favoriteButton }
                }
                .onGeometryChange(for: Bool.self) {
                    abs($0.safeAreaInsets.leading - $0.safeAreaInsets.trailing) > 1
                } action: { barIsOnTheSide = $0 }
                // Elsewhere the same name floats under the bar, over the page,
                // so nothing moves to make room for it.
                .overlay(alignment: .top) {
                    if nameFloats {
                        Text(player.name)
                            .font(.headline)
                            .lineLimit(1)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .glassEffect(.regular, in: Capsule())
                            .padding(.top, 8)
                            .opacity(nameScrolledAway ? 1 : 0)
                            .animation(.easeInOut(duration: 0.2), value: nameScrolledAway)
                            .allowsHitTesting(false)
                            .accessibilityHidden(!nameScrolledAway)
                            // In two columns over his cards, clear of the table's headings.
                            .frame(width: twoColumns ? cardsColumn : nil)
                            .frame(maxWidth: twoColumns ? SideBySide.playerPageCap : nil, alignment: .leading)
                    }
                }
                .task { await viewModel.loadData() }
                // Cancel the live-stats poll loop when the profile
                // goes off-screen (back-button, switch tab, etc.) so
                // we don't keep hitting MLB Stats API for a player
                // the user has navigated away from.
                .onDisappear { viewModel.stopRecentGameRefresh() }
                .onChange(of: selectedTab) { _, _ in
                    // No animation — withAnimation here would interpolate
                    // the scroll offset over time and re-introduce the
                    // mid-transition layout glitches we're fixing.
                    // At the accessibility sizes the bio alone fills the screen,
                    // so what was just picked would be out of sight.
                    proxy.scrollTo(typeSize.isAccessibilitySize ? "tabs" : "top", anchor: .top)
                }
            }

            if let favoriteNote {
                Text(favoriteNote)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: Capsule())
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(3)
            }

            // Dim layer + filter panel. Both are conditionally rendered
            // so the .move / .opacity transitions fire on dismiss as
            // well as present. .animation on this ZStack drives the
            // spring; explicit `withAnimation` in callbacks isn't
            // needed.
            if showingColumnFilter {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture { showingColumnFilter = false }
                    .zIndex(1)

                columnFilterPanel
                    .transition(.move(edge: .bottom))
                    .zIndex(2)
            }

            // Floating Totals bar pinned to the bottom of the
            // career tab. Appears whenever 2+ rows are selected and
            // the Career tab is on-screen. Tapping Totals presents
            // the aggregate sheet; Clear empties the set (which
            // also hides the bar).
            if shownTab == .career && selectedSeasons.count >= 2 {
                totalsBar
                    .frame(maxWidth: twoColumns ? 480 : nil)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(0)
            }
        }
        .animation(.spring(response: 0.3), value: selectedSeasons.count >= 2)
        .animation(.spring(response: 0.42, dampingFraction: 0.88), value: showingColumnFilter)
        // Clearing selection on role flip — a "2018-2021 batting agg"
        // doesn't translate to pitching even when the years line up
        // (Ohtani et al.), so we reset rather than reinterpret.
        .onChange(of: showingBatting) { _, _ in
            selectedSeasons.removeAll()
        }
        // Award-voting sheet — driven off the per-row chiclet tap.
        // Re-presents whenever `presentingVoting` becomes non-nil
        // with a different (award, year, league), so consecutive
        // chiclet taps swap the sheet's content instead of
        // requiring a dismiss in between.
        .alert("Couldn't open that box score", isPresented: Binding(
            get: { gameLogTapError != nil },
            set: { if !$0 { gameLogTapError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(gameLogTapError ?? "")
        }
        .sheet(item: $presentingVoting) { destination in
            AwardVotingView(destination: destination,
                            boxScoreContext: boxScoreContext)
        }
        // Multi-year aggregate sheet. Explicit toggle binding —
        // dismissal (drag-down or in-sheet X) just closes the sheet
        // and leaves `selectedSeasons` untouched; the user clears
        // selection via the Clear button on the floating bar.
        .sheet(isPresented: $showingTotalsSheet) {
            MultiYearSummarySheet(
                showingBatting:  showingBatting,
                battingSeasons:  viewModel.careerBatting?.seasons ?? [],
                pitchingSeasons: viewModel.careerPitching?.seasons ?? [],
                selectedYears:   selectedSeasons,
                tint:            selectionTint
            )
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(MultiYearSummarySheet.height)])
            .presentationDragIndicator(.visible)
            // On iPad the fixed detent doesn't apply, and a full form sheet
            // around a short card left most of it empty. Form width, height
            // fitted to the card. A phone ignores this and keeps the detent.
            .presentationSizing(.form.fitted(horizontal: false, vertical: true))
            .presentationBackground(.regularMaterial)
        }
        // Cross-player comparison, seeded with this player on the side
        // currently being viewed (two-way players join the right career).
        .comparePresentation(isPresented: $showingPlayerCompare) {
            PlayerCompareView(
                navigation: boxScoreContext?.navigation,
                liveStore: boxScoreContext?.liveStore,
                startingPlayer: player,
                startingType: showingBatting ? .batter : .pitcher
            )
        }
    }

    /// A star: adds the player to Home's My Players, or takes them off it.
    private var favoriteButton: some View {
        let added = favorites.playerIds.contains(player.player_id)
        return Button {
            if added {
                favorites.remove(player.player_id)
                showFavoriteNote("Removed from My Players")
            } else if favorites.playerIds.count >= FavoritePlayersStore.maxCount {
                showFavoriteNote("My Players is full (\(FavoritePlayersStore.maxCount)). Remove one on Home first.")
            } else {
                favorites.add(player.player_id)
                showFavoriteNote("Added to My Players on Home")
            }
        } label: {
            Image(systemName: added ? "star.fill" : "star")
                .font(.body.weight(.semibold))
        }
        .accessibilityLabel(added ? "Remove from My Players" : "Add to My Players")
        .accessibilityIdentifier("favoritePlayerButton")
    }

    private func showFavoriteNote(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) { favoriteNote = text }
        AccessibilityNotification.Announcement(text).post()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if favoriteNote == text { withAnimation(.easeOut(duration: 0.3)) { favoriteNote = nil } }
        }
    }

    /// Glass bar that floats above the bottom of the screen when 2+
    /// Career-tab rows are selected. "{N} seasons selected" label on
    /// the leading edge, Clear + Totals buttons on the trailing.
    private var totalsBar: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 10) {
                Circle()
                    .fill(selectionTint)
                    .frame(width: 8, height: 8)
                // One line at the accessibility sizes, where two cover the table.
                Text("\(selectedSeasons.count) seasons\(typeSize.isAccessibilitySize ? "" : " selected")")
                    .font(.subheadline.weight(.medium))
                    .accessibilityLabel("\(selectedSeasons.count) seasons selected")
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                Button("Clear") {
                    selectedSeasons.removeAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button {
                    showingTotalsSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Text("Totals")
                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(selectionTint)
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(selectionTint.opacity(0.3), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    /// Bridges the showingBatting state to the right catalog + binding
    /// for whichever career tab is on screen. Single source of truth
    /// for the panel — we don't need separate batting/pitching sheets
    /// since `showingBatting` already decides which career table is
    /// rendered above.
    @ViewBuilder
    private var columnFilterPanel: some View {
        if showingBatting {
            ColumnFilterPanel(
                title: "Batting Columns",
                groups: battingFilterGroups,
                visible: $ui.visibleBattingColumns,
                defaults: Self.defaultBattingColumns,
                onDismiss: { showingColumnFilter = false }
            )
        } else {
            ColumnFilterPanel(
                title: "Pitching Columns",
                groups: pitchingFilterGroups,
                visible: $ui.visiblePitchingColumns,
                defaults: Self.defaultPitchingColumns,
                onDismiss: { showingColumnFilter = false }
            )
        }
    }

    // MARK: - Header

    /// Card-style header — identity + bio, full width. Sits in the same 16pt
    /// page padding as the cards below so the left/right edges align.
    ///
    /// A 90×110 portrait occupied a left column until the imagery removal.
    /// The space is RECLAIMED rather than filled: it returns ~106pt (the frame
    /// plus its 16pt gutter) to the identity column, roughly 42% more width on
    /// a 393pt screen, which is what stops the name shrinking through
    /// `.minimumScaleFactor` on the long ones ("Vladimir Guerrero Jr."). Card
    /// height is unchanged — it was always driven by the bio rows, which ran
    /// taller than the photo did. With one child left, the enclosing HStack
    /// and its 16pt gutter went too.
    private var header: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(player.name)
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    // This one line's own position, not a scroll-position
                    // modifier (those shift the glass cards' edges).
                    .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView(axis: .vertical)).maxY < 0 } action: {
                        nameScrolledAway = $0
                    }

                if let subtitle = headerSubtitle {
                    let line = Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        .multilineTextAlignment(.leading)
                    // "RF · New York Yankees" opens the Yankees' page, for a
                    // player still playing (a retired man's last club isn't
                    // "his team") and only where this stack can push one.
                    if let teamId = currentTeamBDLId, let context = boxScoreContext {
                        Button {
                            TeamLink.open(teamId, path: context.path, rootTeamId: context.rootTeamId)
                        } label: {
                            // The arrow every row that opens something carries.
                            HStack(spacing: 4) {
                                line
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens the team page")
                    } else {
                        line
                    }
                }

                if let detail = headerDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if player.is_hof == true {
                    // Same red HOF capsule used in the search-row and
                    // leaderboard-row badges so the indicator reads
                    // identically across every list surface and the
                    // profile header.
                    Text("HOF")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(
                                Color(red: 0.8, green: 0.1, blue: 0.1).gradient
                            )
                        )
                        .accessibilityLabel("Hall of Fame")
                }

                // Divider separates the identity rows above from the
                // bio rows below. Was its own .ultraThinMaterial card
                // before this turn — folded in here so the header
                // contains all the static player info.
                Divider().padding(.vertical, 4)

                if let dob = formatLongDate(player.birthdate) {
                    // Append the age in parens when computable: current age
                    // for a living player, age at death for a deceased one
                    // (e.g. "August 7, 1991 (34)" / "February 6, 1895 (53)").
                    let value = ageDisplay(birthISO: player.birthdate, deathISO: player.deathdate)
                        .map { "\(dob) (\($0))" } ?? dob
                    HeaderBioRow(label: "Date of Birth", value: value)
                }
                // Deceased only — placed right after birth so the two dates
                // read adjacently. `formatLongDate` returns nil for living
                // players (no deathdate) and passes a year-only "1948"
                // through unchanged.
                if let dod = formatLongDate(player.deathdate) {
                    HeaderBioRow(label: "Date of Death", value: dod)
                }
                if let place = placeOfBirth {
                    HeaderBioRow(label: "Place of Birth", value: place)
                }
                if let h = formatHeight(player.height) {
                    HeaderBioRow(label: "Height", value: h)
                }
                if let w = formatWeight(player.weight) {
                    HeaderBioRow(label: "Weight", value: w)
                }
                if let debut = formatLongDate(player.debut) {
                    HeaderBioRow(label: "MLB Debut", value: debut)
                }
                if viewModel.isRetired,
                   let final = formatLongDate(player.final_game) {
                    HeaderBioRow(label: "Final Game", value: final)
                }

                // Career-trophy badges, wrapping to two rows as
                // needed. Lives below the bio so the right column of
                // the header reads top-down as identity → bio →
                // trophies.
                if viewModel.isOpen, let counts = viewModel.awards?.headline_awards,
                   counts.values.contains(where: { $0 > 0 }) {
                    HeaderAwardsWrap(counts: counts)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }


    /// "RF · New York Yankees" — same logic as the search row, both
    /// surfaces share the resolver in Components/TeamNames.swift.
    private var headerSubtitle: String? {
        let pos  = nonEmpty(player.position)
        let team = nonEmpty(player.teamCode).flatMap(teamFullName(for:))
        switch (pos, team) {
        case let (p?, t?): return "\(p) · \(t)"
        case let (p?, nil): return p
        case let (nil, t?): return t
        default: return nil
        }
    }

    /// His current club's balldontlie id, while he is active.
    private var currentTeamBDLId: Int? {
        guard isActive, let code = nonEmpty(player.teamCode) else { return nil }
        return lahmanToBDLTeamId[code]
    }

    /// "Bats: R · Throws: R · Active"
    private var headerDetail: String? {
        var parts: [String] = []
        if let bats = nonEmpty(player.bats)        { parts.append("Bats: \(bats)") }
        if let arm  = nonEmpty(player.throwingArm) { parts.append("Throws: \(arm)") }
        parts.append(isActive ? "Active" : "Retired")
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Active when the most recent season we hold for him is the current
    /// year, or when we have no season information at all (rookies whose row
    /// hasn't landed yet).
    ///
    /// ⚠️ `latest_season` FIRST, for the reason `PlayerViewModel.isRetired`
    /// gives: `mlb_last_season` only clears when a man appears on BDL's
    /// ACTIVE roster, so it read 2025 for Emmet Sheehan while he was pitching
    /// in 2026 — and this line put the word "Retired" in his header. Same
    /// field, same staleness, a different consumer from the tab selection.
    private var isActive: Bool {
        let currentYear = CurrentSeason.year
        if let latest = player.latest_season { return latest >= currentYear }
        guard let last = player.mlb_last_season else { return true }
        return last >= currentYear
    }

    // MARK: - Selectors

    /// Show the Batting/Pitching toggle when the player has a
    /// meaningful career on BOTH sides of the ball — career PA > 50
    /// AND career IP > 50. The previous `viewModel.isTwoWay` gate used
    /// per-season PA thresholds, which excluded NL-era pitchers like
    /// deGrom (423 career PA but never 250 in a single season) — they
    /// have a real batting career and deserve the toggle. The 50/50
    /// floor still keeps modern AL pitchers with a single interleague
    /// at-bat from tripping the toggle on.
    private var showsRoleSelector: Bool {
        viewModel.hasMeaningfulBatting && viewModel.hasMeaningfulPitching
    }

    /// The role to surface before any explicit user toggle. Priority:
    ///   1. Leaderboard `is_pitcher` hint — if the user tapped a
    ///      pitcher row, default to pitching even before fetches land
    ///      (and even when the role toggle is visible — a tap from
    ///      the pitching board should land on pitching for two-way
    ///      players too).
    ///   2. No hint → use the IP-vs-PA heuristic. Pitching wins for
    ///      pure pitchers (any IP, no PA) and NL-era starters (deGrom:
    ///      1500 IP > 423 PA); batting wins for position players and
    ///      Ohtani / Ruth (PA dominates IP).
    private var defaultRole: Role {
        if player.is_pitcher == true { return .pitching }
        if player.is_pitcher == false { return .batting }
        return viewModel.inferredPitcherRole ? .pitching : .batting
    }

    /// What the picker currently reflects — user choice if they've
    /// touched the toggle, otherwise the default.
    private var effectiveRole: Role {
        selectedRole ?? defaultRole
    }

    /// Two-way binding for the picker that reads `effectiveRole` and
    /// writes through to `selectedRole` on user toggle.
    private var roleBinding: Binding<Role> {
        Binding(
            get: { effectiveRole },
            set: { selectedRole = $0 }
        )
    }

    private var roleSelector: some View {
        Picker("Role", selection: roleBinding) {
            ForEach(Role.allCases) { role in
                Text(role.rawValue).tag(role)
            }
        }
        .pickerStyle(.segmented)
    }

    /// Tabs to expose for this player. Retired players don't get Overview
    /// — there's no current season to discuss. `selectedTab` is
    /// initialized to `.career` for retired players in `init`, and the
    /// `onAppear` below is a safety net in case that invariant ever
    /// drifts (e.g. via state restoration).
    private var availableTabs: [Tab] {
        viewModel.isRetired || twoColumns ? [.career, .gameLogs] : [.overview, .career, .gameLogs]
    }

    private var oneColumn: some View {
        VStack(spacing: 0) {
            header.id("top")
            VStack(spacing: 16) {
                // The tabs wait with the cards: they sit under the awards
                // row and the role picker, and moved as a finger reached them.
                if viewModel.isOpen {
                    if showsRoleSelector {
                        roleSelector
                    }
                    // A finished career leads with its totals; an active
                    // player's are at the foot of Overview, which a
                    // retired one doesn't have.
                    if viewModel.isRetired { retiredCareerCard }
                    tabSelector.id("tabs")
                    tabContent
                } else {
                    loadingCard
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 32)
        }
    }

    /// Two columns: who he is and how he's doing, beside his career.
    private var columns: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 16) {
                header.id("top")
                Group {
                    if viewModel.isOpen {
                        if showsRoleSelector { roleSelector }
                        if viewModel.isRetired {
                            retiredCareerCard
                            allTimeRankings
                        } else {
                            overviewTab
                                .animation(.easeInOut(duration: 0.18), value: effectiveRole)
                        }
                    } else {
                        loadingCard
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(width: cardsColumn)
            .fixedSize(horizontal: false, vertical: true)   // else the row's height squeezes the season card's numbers
            VStack(spacing: 16) {
                if viewModel.isOpen {
                    tabSelector.id("tabs")
                    tabContent
                }
            }
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
            .padding(.trailing, 16)
        }
        .padding(.bottom, 32)
    }

    /// The left column with its side padding.
    private var cardsColumn: CGFloat { SideBySide.cardsWidth(window: width) + 32 }

    /// His places on the all-time lists; nothing for a player on none of them.
    private var allTimeRankings: some View {
        AllTimeRankingsCard(playerId: player.player_id, isPitcher: !showingBatting)
            .id("alltime-\(showingBatting ? "batting" : "pitching")-\(player.player_id)")
    }

    /// A retired player's few cards leave room for his rankings in the left column.
    private var rankingsFollowTable: Bool { !(twoColumns && viewModel.isRetired) }

    private var tabSelector: some View {
        Picker("Section", selection: Binding(get: { shownTab }, set: { selectedTab = $0 })) {
            ForEach(availableTabs) { tab in
                // .frame(maxWidth: .infinity) on each label forces the
                // segmented picker to give every segment the same
                // width — without it, segments size to their label's
                // intrinsic width and "Career" / "Game Logs" end up
                // visibly different sizes.
                Text(tab.rawValue)
                    .frame(maxWidth: .infinity)
                    .tag(tab)
            }
        }
        .pickerStyle(.segmented)
        // Breathing room between the segmented control and the first
        // card below it. Stacks with the parent VStack(spacing: 16)
        // for a total ~24pt gap.
        .padding(.bottom, 8)
        .onAppear {
            if !availableTabs.contains(shownTab) {
                selectedTab = availableTabs.first ?? .career
            }
        }
    }

    // MARK: - Tab routing

    /// Team-color tint used as the per-row selection highlight on the
    /// Career table and the accent on the floating summary card.
    /// Falls back to `.accentColor` for codes that don't map to a
    /// franchise (rare — old defunct clubs etc.).
    private var selectionTint: Color {
        TeamColors.color(for: player.teamCode) ?? .accentColor
    }

    /// Flip a year in/out of `selectedSeasons`. Wired to row taps on
    /// every cell except Year/Age (those still jump to game logs).
    private func toggleSeasonSelection(_ year: Int) {
        if selectedSeasons.contains(year) {
            selectedSeasons.remove(year)
        } else {
            selectedSeasons.insert(year)
        }
    }

    /// Decides which role's content to show. With `showsRoleSelector`
    /// gated on meaningful batting AND pitching, this branch table
    /// only matters for one-sided players plus the loading window
    /// before either fetch lands.
    private var showingBatting: Bool {
        if showsRoleSelector {
            return effectiveRole == .batting
        }
        // Leaderboard hint wins for the loading-window case where
        // career data hasn't resolved yet.
        if player.is_pitcher == true { return false }
        if player.is_pitcher == false { return true }
        // Pure pitcher — pitching only.
        if viewModel.hasMeaningfulPitching && !viewModel.hasMeaningfulBatting {
            return false
        }
        // Pure batter — batting only.
        if viewModel.hasMeaningfulBatting && !viewModel.hasMeaningfulPitching {
            return true
        }
        // Neither side has loaded yet (or neither crosses the 50-PA /
        // 50-IP floor). Fall back to the same IP-vs-PA heuristic the
        // default role uses, so a search-tapped pitcher whose career
        // pitching has resolved shows pitching content right away.
        return !viewModel.inferredPitcherRole
    }

    @ViewBuilder
    private var tabContent: some View {
        Group {
            switch shownTab {
            case .overview: overviewTab
            case .career:   careerTab
            case .gameLogs: gameLogsTab
            }
        }
        // No animation on selectedTab — the body's onChange does an
        // instant scrollTo("top") on tab change, so animating content
        // height here would interpolate against an already-resetting
        // scroll offset. Role toggles stay animated since they change
        // content within the same tab.
        .animation(.easeInOut(duration: 0.18), value: effectiveRole)
    }

    // MARK: - Overview

    @ViewBuilder
    private var overviewTab: some View {
        if showingBatting {
            battingOverview
        } else {
            pitchingOverview
        }
    }

    /// Stacked cards: current-season grid → Recent Games rolling window
    /// → League Rankings → career grid. The two "live" sections only
    /// surface for the current MLB year, and Recent Games + Rankings
    /// are gated on having a resolvable team / league — retired
    /// players don't reach Overview at all (`tabsToShow` strips it).
    /// Hot/cold meter — shown for any rated player (heat_tier present),
    /// including neutral; hidden when unrated or while the side's stats
    /// are still loading. The score/tier are passed in PER SIDE (batting
    /// vs pitching bio) so a two-way player shows a different rating on
    /// each tab. Deliberately no cross-side fallback to the top-level
    /// `player` heat — that would flash the wrong side's rating mid-load.
    ///
    /// ⚠️ ONLY IN THE REGULAR SEASON (`showsHotCold`, loaded by the view
    /// model): hidden in the postseason, the offseason and spring training.
    @ViewBuilder
    private func heatMeter(score: Double?, tier: String?, window: String) -> some View {
        if viewModel.showsHotCold, let tier, let score {
            HeatMeterView(score: score, tier: tier, window: window)
        }
    }

    /// In the Overview postseason window (first postseason game until a month
    /// before the next Opening Day) for a player with postseason history
    /// (`showsPostseasonCareerBox`): "<season> Postseason" once he has appeared
    /// (`showsPostseasonOverviewLine`), then "Postseason Career". They lead
    /// while the postseason is being played; once it is over they stay up,
    /// below the season (`postseasonLeadsOverview`).
    @ViewBuilder
    private var battingOverview: some View {
        VStack(spacing: 20) {
            let heat = heatMeter(
                score: viewModel.currentBatting?.bio?.heat_score,
                tier: viewModel.currentBatting?.bio?.heat_tier,
                window: "Last 15 games"
            )
            if let career = showsPostseasonCareerBox(viewModel.postseason, side: viewModel.postseason?.batting,
                                                     today: Self.overviewToday, phase: viewModel.seasonPhase) {
                let seasonFirst = !postseasonLeadsOverview(viewModel.postseason)
                if seasonFirst { battingCurrentSeasonCard }
                if let line = showsPostseasonOverviewLine(viewModel.postseason, side: viewModel.postseason?.batting,
                                                          today: Self.overviewToday, phase: viewModel.seasonPhase) {
                    battingPostseasonCard(line)
                }
                battingPostseasonCareerCard(career)
                heat
                if !seasonFirst { battingCurrentSeasonCard }
            } else {
                heat
                battingCurrentSeasonCard
            }
            switch viewModel.recentGamesMode {
            case .regular:
                RecentGamesSection(
                    playerId: player.player_id,
                    isPitcher: false,
                    season: Self.overviewSeason
                )
                .id("recent-batting-\(player.player_id)")
            case .postseason:
                RecentPostseasonGamesSection(
                    playerId: player.player_id,
                    isPitcher: false,
                    season: viewModel.postseason?.current.season ?? Self.overviewSeason
                )
                .id("recent-post-batting-\(player.player_id)")
            case .hidden:
                EmptyView()
            }
            battingCareerCard
        }
    }

    @ViewBuilder
    private var pitchingOverview: some View {
        VStack(spacing: 20) {
            let heat = heatMeter(
                score: viewModel.currentPitching?.bio?.heat_score,
                tier: viewModel.currentPitching?.bio?.heat_tier,
                window: "Recent form"
            )
            if let career = showsPostseasonCareerBox(viewModel.postseason, side: viewModel.postseason?.pitching,
                                                     today: Self.overviewToday, phase: viewModel.seasonPhase) {
                let seasonFirst = !postseasonLeadsOverview(viewModel.postseason)
                if seasonFirst { pitchingCurrentSeasonCard }
                if let line = showsPostseasonOverviewLine(viewModel.postseason, side: viewModel.postseason?.pitching,
                                                          today: Self.overviewToday, phase: viewModel.seasonPhase) {
                    pitchingPostseasonCard(line)
                }
                pitchingPostseasonCareerCard(career)
                heat
                if !seasonFirst { pitchingCurrentSeasonCard }
            } else {
                heat
                pitchingCurrentSeasonCard
            }
            switch viewModel.recentGamesMode {
            case .regular:
                RecentGamesSection(
                    playerId: player.player_id,
                    isPitcher: true,
                    season: Self.overviewSeason
                )
                .id("recent-pitching-\(player.player_id)")
            case .postseason:
                RecentPostseasonGamesSection(
                    playerId: player.player_id,
                    isPitcher: true,
                    season: viewModel.postseason?.current.season ?? Self.overviewSeason
                )
                .id("recent-post-pitching-\(player.player_id)")
            case .hidden:
                EmptyView()
            }
            pitchingCareerCard
        }
    }

    /// Current calendar year — the only regular season Overview surfaces.
    /// Pinned to a single source of truth so Recent Games and League
    /// Rankings are guaranteed to ask about the same year.
    private static var overviewSeason: Int {
        CurrentSeason.year
    }

    /// Today's Eastern date, `yyyy-MM-dd` — what the postseason window rules read.
    private static var overviewToday: String {
        HotColdSeason.easternDateString(Date())
    }

    // MARK: - Current postseason (Overview)

    /// "<season> Postseason" — shown by `showsPostseasonOverviewLine`: in the
    /// Overview postseason window, once he has appeared, including after his
    /// team is out. Subtitle: his latest series and where it stands. A tap
    /// opens his game log for that postseason.
    private func battingPostseasonCard(_ line: PostseasonSeasonLine<PostseasonBattingTotals>) -> some View {
        currentSeasonGridCard(
            title: "\(String(line.season)) Postseason",
            subtitle: postseasonSubtitle(line.rounds.last?.roundName, line.rounds.last?.series),
            liveBadge: viewModel.postseason?.isLive(batting: true) == true,
            items: postseasonBattingStatItems(line.totals),
            onOpen: { openPostseasonGameLog(season: line.season) }
        )
        .contentShape(Rectangle())
        .onTapGesture { openPostseasonGameLog(season: line.season) }
    }

    private func pitchingPostseasonCard(_ line: PostseasonSeasonLine<PostseasonPitchingTotals>) -> some View {
        currentSeasonGridCard(
            title: "\(String(line.season)) Postseason",
            subtitle: postseasonSubtitle(line.rounds.last?.roundName, line.rounds.last?.series),
            liveBadge: viewModel.postseason?.isLive(batting: false) == true,
            items: postseasonPitchingStatItems(line.totals,
                                               starter: postseasonPitcherIsStarter(viewModel.postseason?.pitching?.career)),
            onOpen: { openPostseasonGameLog(season: line.season) }
        )
        .contentShape(Rectangle())
        .onTapGesture { openPostseasonGameLog(season: line.season) }
    }

    // MARK: - Postseason career (Overview)

    /// "Postseason Career": the "<season> Postseason" card's stats, in its
    /// order and layout, from the postseason career line — one definition
    /// (`postseasonBattingStatItems` / `postseasonPitchingStatItems`), so the
    /// two boxes can't drift apart. Shown by `showsPostseasonCareerBox`: any
    /// player with postseason history in the Overview postseason window.
    private func battingPostseasonCareerCard(_ side: PostseasonSide<PostseasonBattingTotals>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            currentSeasonGridCard(title: "Postseason Career", subtitle: nil,
                                  liveBadge: viewModel.postseason?.isLive(batting: true) == true,
                                  items: postseasonBattingStatItems(side.career))
            postseasonCoverageNote(firstSeason: viewModel.careerBatting?.seasons?.compactMap(\.year).min())
        }
    }

    private func pitchingPostseasonCareerCard(_ side: PostseasonSide<PostseasonPitchingTotals>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            currentSeasonGridCard(title: "Postseason Career", subtitle: nil,
                                  liveBadge: viewModel.postseason?.isLive(batting: false) == true,
                                  items: postseasonPitchingStatItems(side.career, starter: postseasonPitcherIsStarter(side.career)))
            postseasonCoverageNote(firstSeason: viewModel.careerPitching?.seasons?.compactMap(\.year).min())
        }
    }

    /// The postseason logs start in 1903; a career that began earlier says so.
    @ViewBuilder
    private func postseasonCoverageNote(firstSeason: Int?) -> some View {
        if let firstSeason, firstSeason < 1903 {
            Text("Postseason games from 1903 on.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    /// The Overview's postseason card opens that postseason's game log.
    private func openPostseasonGameLog(season: Int) {
        postseasonGameLogYear = season
        gameLogScope = .postseason
        selectedTab = .gameLogs
    }

    /// "AL Wild Card · Trails 0-1".
    private func postseasonSubtitle(_ round: String?, _ series: PostseasonRoundSeries?) -> String? {
        guard let round, let series else { return nil }
        return "\(round) · \(series.summary)"
    }

    // MARK: - Current season cards (3×3 grids)

    @ViewBuilder
    private var battingCurrentSeasonCard: some View {
        if viewModel.isLoadingCurrentBatting && viewModel.currentBatting == nil {
            loadingCard
        } else if let stats = viewModel.currentBatting {
            // 5×2 grid: WAR leads, then the slash-line rates; counting
            // stats fill the second row. Each cell carries a rank slot
            // for the third line — looked up by stat key from the
            // rank VM. G/PA aren't on the leaderboards list so they
            // render an invisible spacer (.unrankable).
            //
            // `effective` merges today's box-score line on top of the
            // overnight totals when the player has appeared today.
            // Counting stats get the today line added; AVG/OBP/SLG/OPS
            // are recomputed from cumulative numerator + denominator.
            // WAR isn't updated — game WAR isn't shipped in the box
            // score, so it stays overnight.
            let ranks = battingRanksVM.byStat
            let effective = makeEffectiveBatting(
                overnight: stats,
                recent: viewModel.recentBatting,
                usesBDLDirectStats: viewModel.usesBDLDirectBatting
            )
            currentSeasonGridCard(
                title: "\(String(stats.season)) Season",
                subtitle: nil,
                liveBadge: viewModel.hasLiveGame && viewModel.recentBatting != nil,
                items: [
                    .init(label: "WAR", value: formatWAR(effective.WAR), rank: rankableSlot("WAR", ranks)),
                    .init(label: "AVG", value: format3(effective.AVG),    rank: rankableSlot("AVG", ranks)),
                    .init(label: "OBP", value: format3(effective.OBP),   rank: rankableSlot("OBP", ranks)),
                    .init(label: "SLG", value: format3(effective.SLG),   rank: rankableSlot("SLG", ranks)),
                    .init(label: "OPS", value: format3(effective.OPS),   rank: rankableSlot("OPS", ranks)),
                    .init(label: "HR",  value: formatCount(effective.HR),  rank: rankableSlot("HR",  ranks)),
                    .init(label: "RBI", value: formatCount(effective.RBI), rank: rankableSlot("RBI", ranks)),
                    .init(label: "SB",  value: formatCount(effective.SB),  rank: rankableSlot("SB",  ranks)),
                    .init(label: "G",   value: formatCount(effective.G),   rank: .unrankable),
                    .init(label: "PA",  value: formatCount(effective.PA),  rank: .unrankable),
                ],
                showsWARInfo: true,
                ranksLoaded: battingRanksVM.didLoad
            )
        } else if let error = viewModel.error {
            errorCard(error)
        } else {
            noStatsCard("No current season batting stats")
        }
    }

    @ViewBuilder
    private var pitchingCurrentSeasonCard: some View {
        if viewModel.isLoadingCurrentPitching && viewModel.currentPitching == nil {
            loadingCard
        } else if let stats = viewModel.currentPitching {
            // 5×2 grid. Top row is role-agnostic (WAR + the headline
            // rates) so cells line up between starters and relievers.
            // Role differentiation lives on the bottom row: starters
            // surface GS (their workload signal), relievers surface
            // SV (closer volume). BB closes the row — counts are
            // easier to scan than BB/9 with K/9 already on top.
            //
            // The W-L cell displays a record string but its rank is
            // tied to the "W" leaderboard — pitchers are ranked by
            // wins, not by W-L. K/9, G, GS, IP, BB aren't on the
            // leaderboards list and render an invisible spacer.
            let g  = stats.standard?.G  ?? 0
            let gs = stats.standard?.GS ?? 0
            let isStarter = isStarterRole(g: g, gs: gs)
            let ranks = pitchingRanksVM.byStat
            // Same effective-overlay pattern as batting — today's
            // box-score line gets folded into the season totals on
            // the counting stats, with ERA/WHIP/K9 recomputed off
            // the merged numerator/denominator. W-L/SV stay
            // overnight; decisions arrive late and updating them
            // mid-game would lie about an unfinished game.
            let effective = makeEffectivePitching(
                overnight: stats,
                recent: viewModel.recentPitching,
                usesBDLDirectStats: viewModel.usesBDLDirectPitching
            )
            currentSeasonGridCard(
                title: "\(String(stats.season)) Season",
                subtitle: nil,
                liveBadge: viewModel.hasLiveGame && viewModel.recentPitching != nil,
                items: [
                    .init(label: "WAR",  value: formatWAR(effective.WAR),                              rank: rankableSlot("WAR",  ranks)),
                    .init(label: "W-L",  value: formatWL(effective.W, effective.L),                    rank: rankableSlot("W",    ranks)),
                    .init(label: "ERA",  value: format2(effective.ERA),                                rank: rankableSlot("ERA",  ranks)),
                    .init(label: "WHIP", value: format2(effective.WHIP),                               rank: rankableSlot("WHIP", ranks)),
                    .init(label: "K/9",  value: format1(effective.K_per9),                             rank: rankableSlot("SO/9", ranks)),
                    .init(label: "G",    value: formatCount(effective.G),                              rank: .unrankable),
                    isStarter
                        ? StatItem(label: "GS", value: formatCount(effective.GS), rank: .unrankable)
                        : StatItem(label: "SV", value: formatCount(effective.SV), rank: rankableSlot("SV", ranks)),
                    .init(label: "IP",   value: formatIP(effective.IP),                                rank: rankableSlot("IP", ranks)),
                    .init(label: "SO",   value: formatCount(effective.SO),                             rank: rankableSlot("SO", ranks)),
                    .init(label: "BB",   value: formatCount(effective.BB),                             rank: .unrankable),
                ],
                showsWARInfo: true,
                ranksLoaded: pitchingRanksVM.didLoad
            )
        } else if let error = viewModel.error {
            errorCard(error)
        } else {
            noStatsCard("No current season pitching stats")
        }
    }

    // MARK: - Career cards (3×3 grids with derived rates)

    /// The Career card above a retired player's tabs. While it loads it is the
    /// same card with dashes, not the taller spinner card, so the tabs under it
    /// don't move when the numbers land.
    @ViewBuilder
    private var retiredCareerCard: some View {
        if showingBatting ? (viewModel.isLoadingCareerBatting && viewModel.careerBatting == nil)
                          : (viewModel.isLoadingCareerPitching && viewModel.careerPitching == nil) {
            let labels = showingBatting
                ? ["WAR", "AVG", "OBP", "SLG", "OPS", "HR", "RBI", "SB", "G", "PA"]
                : ["WAR", "W-L", "ERA", "WHIP", "K/9", "G", "GS", "IP", "SO", "BB"]
            statsGridCard(title: "Career", subtitle: nil, items: labels.map { ($0, "—") })
        } else if showingBatting {
            battingCareerCard
        } else {
            pitchingCareerCard
        }
    }

    @ViewBuilder
    private var battingCareerCard: some View {
        if viewModel.isLoadingCareerBatting && viewModel.careerBatting == nil {
            loadingCard
        } else if let career = viewModel.careerBatting,
                  let seasons = career.seasons, !seasons.isEmpty {
            // career_totals omits AB, SB, AVG, OBP, SLG — derive from
            // the seasons array. HR / RBI / G / WAR come straight off
            // the totals payload.
            let agg = BattingCareerAgg.compute(seasons: seasons)
            let totals = career.career_totals
            // 5×2 grid mirrors the current-season layout: row 1 rate
            // stats, row 2 counting stats. Career rates derive from the
            // BattingCareerAgg (career_totals omits AVG/OBP/SLG/PA).
            // PA is summed across seasons in the agg; G comes from
            // career_totals which is already a sum.
            statsGridCard(
                title: "Career",
                subtitle: nil,
                items: [
                    ("WAR", formatWAR(totals?.WAR)),
                    ("AVG", format3(agg.avg)),
                    ("OBP", format3(agg.obp)),
                    ("SLG", format3(agg.slg)),
                    ("OPS", format3(agg.ops)),
                    ("HR",  formatCount(totals?.HR)),
                    ("RBI", formatCount(totals?.RBI)),
                    ("SB",  formatCount(agg.sb)),
                    ("G",   formatCount(totals?.G)),
                    ("PA",  formatCount(agg.pa)),
                ]
            )
        }
        // No empty state — career card is suppressed if there's no career
        // data; current-season + bio cards still carry the screen.
    }

    @ViewBuilder
    private var pitchingCareerCard: some View {
        if viewModel.isLoadingCareerPitching && viewModel.careerPitching == nil {
            loadingCard
        } else if let career = viewModel.careerPitching,
                  let seasons = career.seasons, !seasons.isEmpty {
            // career_totals carries IP/SO/W/L/WAR; ERA, WHIP, FIP, K/9,
            // CG, SV come from the seasons-level aggregate (totals
            // doesn't ship them, and ERA is IP-weighted which equals
            // sum(ER)*9/sum(IP) for linear sums).
            let agg = PitchingCareerAgg.compute(seasons: seasons)
            let totals = career.career_totals
            // Career mirrors current-season layout cell-for-cell so
            // users see a direct comparison. Starter / reliever
            // detection runs on career totals (career GS as a share
            // of career G) — closers keep SV in the GS slot on the
            // bottom row; the top row stays role-agnostic.
            let isStarter = isStarterRole(g: agg.g, gs: agg.gs)
            statsGridCard(
                title: "Career",
                subtitle: nil,
                items: [
                    ("WAR",  formatWAR(totals?.WAR)),
                    ("W-L",  formatWL(totals?.W, totals?.L)),
                    ("ERA",  format2(agg.era)),
                    ("WHIP", format2(agg.whip)),
                    ("K/9",  format1(agg.kPer9)),
                    ("G",    formatCount(agg.g)),
                    isStarter
                        ? ("GS", formatCount(agg.totalGS))
                        : ("SV", formatCount(agg.sv)),
                    ("IP",   formatIP(totals?.IP)),
                    ("SO",   formatCount(totals?.SO)),
                    ("BB",   formatCount(agg.bb)),
                ]
            )
        }
    }

    /// "Linden, NJ" for US-born, "Oshu, Japan" for international (state
    /// is skipped per spec when birth_country isn't USA).
    private var placeOfBirth: String? {
        let city = nonEmpty(player.birth_city)
        let state = nonEmpty(player.birth_state)
        let country = nonEmpty(player.birth_country)

        var parts: [String] = []
        if let city { parts.append(city) }
        if country == "USA" {
            if let state { parts.append(state) }
        } else if let country {
            parts.append(country)
        } else if let state {
            parts.append(state)
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    // MARK: - Shared overview helpers

    /// Starter / reliever heuristic — a player is treated as a starter
    /// if at least 40% of their appearances came as starts. Catches
    /// pure closers (GS == 0 → 0%), swingmen who lean starter (50%+),
    /// and Ohtani-shaped two-way pitchers (high GS share). Used by
    /// both the current-season and career pitching cards so the role
    /// columns (W-L/SV, GS/GF) stay consistent between the two.
    private func isStarterRole(g: Int, gs: Int) -> Bool {
        guard g > 0 else { return true }
        return Double(gs) / Double(g) >= 0.4
    }


    /// Career card: title (+ optional subtitle) + 5×2 grid of two-line
    /// stat blocks. No rank lines — career stats don't have a single
    /// season's leaderboard to compare against.
    private func statsGridCard(
        title: String,
        subtitle: String?,
        items: [(String, String)]
    ) -> some View {
        VStack(spacing: 10) {
            gridHeader(title: title, subtitle: subtitle)
            VStack(spacing: 8) {
                if typeSize.isAccessibilitySize {
                    statsLargeGrid(items.map { StatItem(label: $0.0, value: $0.1, rank: .unrankable) }, ranked: false)
                } else {
                    statsLegacyRow(Array(items.prefix(5)))
                    statsLegacyRow(Array(items.dropFirst(5).prefix(5)))
                }
            }
        }
        .modifier(GridCardChrome())
    }

    /// Current-season card: title (+ subtitle) + 5×2 grid of three-line
    /// stat blocks (value / label / rank). Caller passes exactly 10
    /// `StatItem`s in row-major order with each cell's rank slot
    /// pre-decided (`.rank` / `.outside` / `.unrankable`). `liveBadge`
    /// renders a small pulsing LIVE pill next to the title when
    /// today's box-score line has been merged into the displayed
    /// numbers — the only visual indicator that stats are live.
    private func currentSeasonGridCard(
        title: String,
        subtitle: String?,
        liveBadge: Bool = false,
        items: [StatItem],
        showsWARInfo: Bool = false,
        /// Until the ranks arrive a row keeps its line for them, so it doesn't grow.
        ranksLoaded: Bool = true,
        /// What a tap on the card does, for VoiceOver's button on its title.
        onOpen: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 10) {
            gridHeader(title: title, subtitle: subtitle, liveBadge: liveBadge, showsWARInfo: showsWARInfo, onOpen: onOpen)
            VStack(spacing: 8) {
                if typeSize.isAccessibilitySize {
                    statsLargeGrid(items, ranked: true)
                } else {
                    // A row with no rank in it keeps no line for them.
                    ForEach([Array(items.prefix(5)), Array(items.dropFirst(5).prefix(5))], id: \.first?.label) { row in
                        statsRankedRow(row, ranked: RankSlot.keepsLine(row.map(\.rank), loaded: ranksLoaded))
                    }
                }
            }
        }
        .modifier(GridCardChrome())
    }

    private func gridHeader(title: String, subtitle: String?, liveBadge: Bool = false,
                            showsWARInfo: Bool = false, onOpen: (() -> Void)? = nil) -> some View {
        // Side by side; at the accessibility sizes the club goes under the title, rather than the two
        // breaking words ("Dodg-ers") to fit one line.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 8) {
                let name = Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                if let onOpen {
                    name.accessibilityAddTraits(.isButton).accessibilityHint("Opens the game log").accessibilityAction(.default, onOpen)
                } else {
                    name
                }
                // "How we calculate WAR", in the title's line: on its own row it left an empty strip under the grid.
                if showsWARInfo { WARInfoButton() }
                if liveBadge {
                    LiveBadge()
                }
            }
            if !typeSize.isAccessibilitySize { Spacer() }
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The accessibility text sizes: two to a row, so the numbers stay one size.
    private func statsLargeGrid(_ items: [StatItem], ranked: Bool) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .top), GridItem(.flexible(), alignment: .top)], spacing: 12) {
            ForEach(items.indices, id: \.self) { i in
                StatBlock(label: items[i].label, value: items[i].value, rank: ranked ? items[i].rank : nil)
            }
        }
    }

    private func statsLegacyRow(_ items: [(String, String)]) -> some View {
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                StatBlock(label: items[i].0, value: items[i].1)
            }
        }
    }

    private func statsRankedRow(_ items: [StatItem], ranked: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                StatBlock(label: items[i].label, value: items[i].value, rank: ranked ? items[i].rank : nil)
            }
        }
    }

    /// Looks up the rank slot for a stat key: if the rank VM has an
    /// entry, wrap it in `.rank(...)`; otherwise the stat is rankable
    /// but the player isn't in the top 25 anywhere → `.outside`. Used
    /// by the current-season grid for cells whose stat does appear on
    /// the leaderboards list.
    private func rankableSlot(_ stat: String, _ ranks: [String: BestRank]) -> RankSlot {
        if let r = ranks[stat] { return .rank(r) }
        return .outside
    }

    private func noStatsCard(_ title: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.bar")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text("This player has no recorded stats here.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
    }

    private func errorCard(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(.orange)
            Text("Couldn't load stats").font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Try Again") { Task { await viewModel.loadData() } }
                .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
    }

    private var loadingCard: some View {
        ProgressView()
            .controlSize(.large)
            .frame(maxWidth: .infinity, minHeight: 180)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
    }

    // MARK: - Career

    @ViewBuilder
    private var careerTab: some View {
        let hasPostseason = showingBatting
            ? viewModel.postseason?.batting != nil
            : viewModel.postseason?.pitching != nil
        VStack(alignment: .leading, spacing: 10) {
            if hasPostseason {
                careerScopePicker
            }
            if hasPostseason && careerScope == .postseason {
                postseasonCareer
            } else if showingBatting {
                battingCareer
            } else {
                pitchingCareer
            }
        }
        .sheet(item: $postseasonSheet) { item in
            PostseasonSeasonSheet(item: item)
        }
    }

    /// Regular Season | Postseason. Hidden entirely for a player with no
    /// postseason on this side — no empty state to explain.
    private var careerScopePicker: some View {
        Picker("Career", selection: $ui.careerScope) {
            ForEach(CareerScope.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    private var playerBirth: PostseasonBirth {
        PostseasonBirth(year: player.birth_year, month: player.birth_month, day: player.birth_day)
    }

    @ViewBuilder
    private var postseasonCareer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showingBatting, let side = viewModel.postseason?.batting {
                PostseasonBattingTable(side: side, birth: playerBirth) { postseasonSheet = .batting($0) }
            } else if let side = viewModel.postseason?.pitching {
                PostseasonPitchingTable(side: side, birth: playerBirth) { postseasonSheet = .pitching($0) }
            }
            // The logs' coverage, said once, where the numbers are.
            Text("Postseason games from 1903 on. Tap a season for its series.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    @ViewBuilder
    private var battingCareer: some View {
        if viewModel.isLoadingCareerBatting && viewModel.careerBatting == nil {
            loadingCard
        } else if let career = viewModel.careerBatting,
                  let seasons = career.seasons, !seasons.isEmpty {
            // The column-filter UI is rendered as a custom overlay on
            // the profile body (see `columnFilterOverlay` below) — we
            // own its chrome so the glass renders correctly. The old
            // .sheet path is intentionally gone.
            VStack(alignment: .leading, spacing: 10) {
                careerToolbar
                leaderLegend(seasons: seasons.count)
                if typeSize.isAccessibilitySize {
                    largeBattingCareer(seasons: seasons, totals: career.career_totals)
                } else {
                    battingCareerTable(seasons: seasons, totals: career.career_totals)
                }
                // All-time MLB-wide career rankings card. Self-
                // collapses when this player doesn't crack the top
                // 100 in any tracked stat, so most names render
                // nothing — only the all-time-great careers get a
                // visible card down here.
                if rankingsFollowTable { allTimeRankings }
            }
        } else {
            noStatsCard("No batting career stats")
        }
    }

    @ViewBuilder
    private var pitchingCareer: some View {
        if viewModel.isLoadingCareerPitching && viewModel.careerPitching == nil {
            loadingCard
        } else if let career = viewModel.careerPitching,
                  let seasons = career.seasons, !seasons.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                careerToolbar
                leaderLegend(seasons: seasons.count)
                if typeSize.isAccessibilitySize {
                    largePitchingCareer(seasons: seasons, totals: career.career_totals)
                } else {
                    pitchingCareerTable(seasons: seasons, totals: career.career_totals)
                }
                if rankingsFollowTable { allTimeRankings }
            }
        } else {
            noStatsCard("No pitching career stats")
        }
    }

    /// "Standard" preset label + filter button row above each career
    /// table. Tapping the slider button opens the column-filter sheet
    /// scoped to whichever role's table is showing.
    @ViewBuilder
    private var careerToolbar: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    comparePlayersButton
                    Spacer(minLength: 0)
                    columnsButton
                }
                sortMenu
            }
            .padding(.horizontal, 4)
        } else {
            HStack(spacing: 8) {
                Text("Standard")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                comparePlayersButton
                columnsButton
            }
            .padding(.horizontal, 4)
        }
    }

    /// The large-text table has no headings to tap, so its order is picked here.
    private var sortMenu: some View {
        let sort = showingBatting ? $ui.battingSort : $ui.pitchingSort
        let stats = showingBatting
            ? battingStats(visible: visibleBattingColumns) : pitchingStats(visible: visiblePitchingColumns)
        return Menu {
            Picker("Sort by", selection: Binding(get: { sort.wrappedValue.key },
                                                 set: { sort.wrappedValue = CareerSort(key: $0, direction: .descending) })) {
                ForEach(["Year", "Team"] + stats, id: \.self) { Text($0).tag($0) }
            }
            Picker("Order", selection: Binding(get: { sort.wrappedValue.direction },
                                               set: { sort.wrappedValue.direction = $0 })) {
                Text("High to low").tag(CareerSort.Direction.descending)
                Text("Low to high").tag(CareerSort.Direction.ascending)
            }
        } label: {
            Text("Sort: \(sort.wrappedValue.key) \(Image(systemName: sort.wrappedValue.direction == .descending ? "chevron.down" : "chevron.up"))")
                .font(.caption.weight(.semibold))
        }
    }

    private var columnsButton: some View {
            Button {
                showingColumnFilter = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.body)
                    // `Color`: in a button the bare style is a tint of the button's own colour, 2.2:1 here.
                    .foregroundStyle(Color.secondary)
            }
            .accessibilityLabel("Choose columns")
    }

    /// Capsule entry point to the cross-player comparison, seeded with
    /// this player on the currently-viewed side (batting vs pitching).
    /// Team-tinted to match the page; distinct from the same-player
    /// multi-season Totals bar that floats at the bottom of the page.
    private var comparePlayersButton: some View {
        Button {
            showingPlayerCompare = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "person.2.fill")
                    .font(.caption2)
                Text("Compare")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(selectionTint.readableTeamText(dark: colorScheme == .dark))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(selectionTint.opacity(0.15)))
            .overlay(Capsule().strokeBorder(selectionTint.opacity(0.4), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Compare with other players")
    }

    /// Compact one-line legend explaining the leader cells. Each sample
    /// renders in its exact cell color — blue for league, gold for majors
    /// — so the legend doubles as a visual cheat sheet.
    private func leaderLegend(seasons: Int) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            Text("League leader")
                .font(.caption.weight(.semibold))
                .foregroundStyle(LeaderTint.leagueBlue)
            Text("Majors leader")
                .font(.caption.weight(.semibold))
                .foregroundStyle(LeaderTint.gold)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            // Nothing else says a season's numbers can be tapped.
            if seasons > 1 {
                Text("Tap numbers to total seasons")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)      // each row has the action by name
            }
        }
        .padding(.horizontal, 4)
    }

    private func tradedKey(_ role: String, _ year: Int) -> String { "\(role)-\(year)" }

    private func isTradedExpanded(_ role: String, _ year: Int) -> Bool {
        expandedTraded.contains(tradedKey(role, year))
    }

    /// Both panes read the same set, so the frozen and scrolling halves of a
    /// club row appear and disappear together.
    private func toggleTraded(_ role: String, _ year: Int) {
        let key = tradedKey(role, year)
        withAnimation(.easeInOut(duration: 0.2)) {
            if expandedTraded.contains(key) { expandedTraded.remove(key) } else { expandedTraded.insert(key) }
        }
    }

    /// How far under the page's top edge the career table's headings stop: clear
    /// of the player's name where that floats over the table.
    private var headingsTop: CGFloat { nameFloats && !twoColumns ? 52 : 0 }

    private func spokenSeason(year: Int?, team: String?, league: String?, leaders: [String: String]?, allTeams: Bool,
                              cells: [StatCell]) -> SpokenSeason {
        let club = allTeams ? TradedLayout.allTeamsLabel : SpokenStats.club(
            (team?.count ?? 0) <= 3 ? team : displayTeamCode(team, season: year, league: league))
        let age = formatAge(seasonYear: year, birthYear: player.birth_year, birthMonth: player.birth_month, birthDay: player.birth_day)
        let awards = CareerAwardChipsCell(year: year, league: league, awardYear: year.flatMap { viewModel.awardsByYear[$0] },
                                          onAwardTap: { _ in }).spoken
        return SpokenSeason(
            label: [formatYear(year), club, age == "—" ? nil : "age \(age)"].compactMap { $0 }.joined(separator: ", "),
            value: ([SpokenStats.line(cells, leaders: leaders)] + awards.map(\.words)).joined(separator: ", "),
            isSelected: year.map(selectedSeasons.contains) ?? false,
            onOpen: { year.map(jumpToGameLogs(year:)) },
            onSelect: { year.map(toggleSeasonSelection) },
            votes: awards.compactMap { a in a.vote.map { v in ("\(v.spoken) voting", { presentingVoting = v }) } })
    }

    // MARK: The career tables at the accessibility text sizes

    private func largeSeasonRow(_ index: Int, year: Int?, team: String?, league: String?, allTeams: Bool,
                                leaders: [String: String]?, cells: [(stat: String, value: String)]) -> LargeTextStatTable.Row {
        let age = formatAge(seasonYear: year, birthYear: player.birth_year, birthMonth: player.birth_month,
                            birthDay: player.birth_day)
        let selected = year.map(selectedSeasons.contains) ?? false
        var tints: [Int: Color] = [:]
        for (i, c) in cells.enumerated() {
            switch leaders?[c.stat] {
            case "majors": tints[i] = LeaderTint.gold
            case "league": tints[i] = LeaderTint.leagueBlue
            default: break
            }
        }
        let awards = year.flatMap { viewModel.awardsByYear[$0] }
        let chips = CareerAwardChipsCell(year: year, league: league, awardYear: awards,
                                         onAwardTap: { presentingVoting = $0 }, large: true)
        return .init(
            // Spaced out so a traded season's clubs fit between two seasons.
            id: index * 20,
            name: "\(formatYear(year)) · " + (allTeams ? TradedLayout.allTeamsLabel : displayTeamCode(team, season: year, league: league)),
            detail: "Age \(age)", cells: cells, highlight: selected ? selectionTint : nil,
            onTap: year.map { y in { jumpToGameLogs(year: y) } },
            tints: tints, bold: false,
            numbersAction: year.map { y in (selected ? "Unselect season" : "Select season to total", { toggleSeasonSelection(y) }) },
            trailing: chips.isEmpty ? nil : AnyView(chips))
    }

    /// A traded season's clubs, always listed: there is no column to fold them into.
    private func largeClubRows(_ index: Int, year: Int?, clubs: [ClubLine]?,
                               cells: (ClubLine) -> [(stat: String, value: String)]) -> [LargeTextStatTable.Row] {
        (clubs ?? []).enumerated().map { n, club in
            .init(id: index * 20 + n + 1, name: displayTeamCode(club.team, season: year), detail: formatYear(year),
                  cells: cells(club), indented: true, bold: false)
        }
    }

    private func largeCareerCard(_ rows: [LargeTextStatTable.Row]) -> some View {
        LargeTextStatTable(rows: rows)
            .padding(14)
            .frame(maxWidth: .infinity)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func largeBattingCareer(seasons: [CareerSeason], totals: CareerTotals?) -> some View {
        let traded = viewModel.seasonTeams?.battingByYear ?? [:]
        let rows = sortBatting(seasons, by: battingSort).enumerated().flatMap { i, s in
            let clubs = s.year.flatMap { traded[$0]?.teams }
            return [largeSeasonRow(i, year: s.year, team: s.team, league: s.league, allTeams: clubs != nil,
                                   leaders: s.leaders, cells: battingCells(s, visible: visibleBattingColumns))]
                + largeClubRows(i, year: s.year, clubs: clubs) { battingCells($0, visible: visibleBattingColumns) }
        }
        return largeCareerCard(rows + [.init(id: -1, name: "Career", detail: nil,
            cells: battingCells(BattingCareerAgg.compute(seasons: seasons), totals, visible: visibleBattingColumns))])
    }

    private func largePitchingCareer(seasons: [PitcherCareerSeason], totals: PitcherCareerTotals?) -> some View {
        let traded = viewModel.seasonTeams?.pitchingByYear ?? [:]
        let rows = sortPitching(seasons, by: pitchingSort).enumerated().flatMap { i, s in
            let clubs = s.year.flatMap { traded[$0]?.teams }
            return [largeSeasonRow(i, year: s.year, team: s.team, league: s.league, allTeams: clubs != nil,
                                   leaders: s.leaders, cells: pitchingCells(s, visible: visiblePitchingColumns))]
                + largeClubRows(i, year: s.year, clubs: clubs) { pitchingCells($0, visible: visiblePitchingColumns) }
        }
        return largeCareerCard(rows + [.init(id: -1, name: "Career", detail: nil,
            cells: pitchingCells(PitchingCareerAgg.compute(seasons: seasons), totals, visible: visiblePitchingColumns))])
    }

    private func battingCareerTable(seasons: [CareerSeason], totals: CareerTotals?) -> some View {
        let sorted = sortBatting(seasons, by: battingSort)
        let agg = BattingCareerAgg.compute(seasons: seasons)
        // Traded seasons (`/season-teams`): the season row reads "All teams" and
        // its clubs follow. The Team column widens to fit the label only for a
        // player who has one.
        let traded = viewModel.seasonTeams?.battingByYear ?? [:]
        let hasTraded = seasons.contains { $0.year.map { traded[$0] != nil } ?? false }
        let teamWidth = TradedLayout.teamWidth(base: BattingCareerColumn.team, traded: hasTraded)
        let paneWidth = careerFrozenPaneWidth - BattingCareerColumn.team + teamWidth
        return HStack(spacing: 0) {
            // Frozen section — Year, Age, Team. Stays put while the
            // stat columns to the right scroll horizontally. Subtle
            // shadow on the right edge separates it from the scroller.
            VStack(spacing: 0) {
                BattingCareerFrozenHeader(sort: $ui.battingSort, teamWidth: teamWidth)
                    .modifier(PinnedColumnHeadings(top: headingsTop))
                Divider()
                ForEach(Array(sorted.enumerated()), id: \.offset) { index, season in
                    let isSelected = season.year.map(selectedSeasons.contains) ?? false
                    BattingCareerFrozenSeasonRow(
                        season: season,
                        birthYear:  player.birth_year,
                        birthMonth: player.birth_month,
                        birthDay:   player.birth_day,
                        alternate:  !index.isMultiple(of: 2),
                        isSelected: isSelected,
                        tint:       selectionTint,
                        onTapYearCell:  { season.year.map(jumpToGameLogs(year:)) },
                        onSelectToggle: { season.year.map(toggleSeasonSelection) },
                        teamWidth: teamWidth,
                        allTeams: season.year.map { traded[$0] != nil } ?? false,
                        expanded: season.year.map { isTradedExpanded("batting", $0) } ?? false,
                        clubCount: season.year.flatMap { traded[$0]?.teams.count } ?? 0,
                        onToggleExpand: { season.year.map { toggleTraded("batting", $0) } },
                        spoken: spokenSeason(year: season.year, team: season.team, league: season.league, leaders: season.leaders,
                                             allTeams: season.year.map { traded[$0] != nil } ?? false,
                                             cells: battingCells(season, visible: visibleBattingColumns))
                    )
                    if let y = season.year, isTradedExpanded("batting", y), let t = traded[y] {
                        ForEach(Array(t.teams.enumerated()), id: \.offset) { _, club in
                            Divider().opacity(0.2)
                            CareerFrozenClubRow(team: club.team, year: y, teamWidth: teamWidth, cells: battingCells(club, visible: visibleBattingColumns))
                        }
                    }
                    if index != sorted.indices.last {
                        Divider().opacity(0.4)
                    }
                }
                Divider()
                BattingCareerFrozenTotalsRow(teamWidth: teamWidth)
                    .spokenRow("Career", SpokenStats.line(battingCells(agg, totals, visible: visibleBattingColumns)))
            }
            .frame(width: paneWidth)
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            // Scrollable section — WAR + filtered optional columns.
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(spacing: 0) {
                    BattingCareerScrollableHeader(visible: visibleBattingColumns, sort: $ui.battingSort)
                        .modifier(PinnedColumnHeadings(top: headingsTop))
                    Divider()
                    ForEach(Array(sorted.enumerated()), id: \.offset) { index, season in
                        let isSelected = season.year.map(selectedSeasons.contains) ?? false
                        BattingCareerScrollableSeasonRow(
                            season: season,
                            alternate: !index.isMultiple(of: 2),
                            visible: visibleBattingColumns,
                            awardYear: season.year.flatMap { viewModel.awardsByYear[$0] },
                            isSelected: isSelected,
                            tint:       selectionTint,
                            onSelectToggle: { season.year.map(toggleSeasonSelection) },
                            onAwardTap: { presentingVoting = $0 }
                        )
                        .accessibilityHidden(true)      // read with its year
                        if let y = season.year, isTradedExpanded("batting", y), let t = traded[y] {
                            ForEach(Array(t.teams.enumerated()), id: \.offset) { _, club in
                                Divider().opacity(0.2)
                                BattingCareerScrollableClubRow(club: club, visible: visibleBattingColumns)
                                    .accessibilityHidden(true)
                            }
                        }
                        if index != sorted.indices.last {
                            Divider().opacity(0.4)
                        }
                    }
                    Divider()
                    BattingCareerScrollableTotalsRow(
                        agg: agg,
                        totals: totals,
                        visible: visibleBattingColumns
                    )
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func pitchingCareerTable(seasons: [PitcherCareerSeason], totals: PitcherCareerTotals?) -> some View {
        let sorted = sortPitching(seasons, by: pitchingSort)
        let agg = PitchingCareerAgg.compute(seasons: seasons)
        // Traded seasons (`/season-teams`): the season row reads "All teams" and
        // its clubs follow. The Team column widens to fit the label only for a
        // player who has one.
        let traded = viewModel.seasonTeams?.pitchingByYear ?? [:]
        let hasTraded = seasons.contains { $0.year.map { traded[$0] != nil } ?? false }
        let teamWidth = TradedLayout.teamWidth(base: PitchingCareerColumn.team, traded: hasTraded)
        let paneWidth = careerFrozenPaneWidth - PitchingCareerColumn.team + teamWidth
        return HStack(spacing: 0) {
            // Frozen section — Year, Age, Team. Matches the batting
            // table's split-pane structure: stays put while WAR/W/L/…
            // scroll horizontally to the right.
            VStack(spacing: 0) {
                PitchingCareerFrozenHeader(sort: $ui.pitchingSort, teamWidth: teamWidth)
                    .modifier(PinnedColumnHeadings(top: headingsTop))
                Divider()
                ForEach(Array(sorted.enumerated()), id: \.offset) { index, season in
                    let isSelected = season.year.map(selectedSeasons.contains) ?? false
                    PitchingCareerFrozenSeasonRow(
                        season: season,
                        birthYear:  player.birth_year,
                        birthMonth: player.birth_month,
                        birthDay:   player.birth_day,
                        alternate:  !index.isMultiple(of: 2),
                        isSelected: isSelected,
                        tint:       selectionTint,
                        onTapYearCell:  { season.year.map(jumpToGameLogs(year:)) },
                        onSelectToggle: { season.year.map(toggleSeasonSelection) },
                        teamWidth: teamWidth,
                        allTeams: season.year.map { traded[$0] != nil } ?? false,
                        expanded: season.year.map { isTradedExpanded("pitching", $0) } ?? false,
                        clubCount: season.year.flatMap { traded[$0]?.teams.count } ?? 0,
                        onToggleExpand: { season.year.map { toggleTraded("pitching", $0) } },
                        spoken: spokenSeason(year: season.year, team: season.team, league: season.league, leaders: season.leaders,
                                             allTeams: season.year.map { traded[$0] != nil } ?? false,
                                             cells: pitchingCells(season, visible: visiblePitchingColumns))
                    )
                    if let y = season.year, isTradedExpanded("pitching", y), let t = traded[y] {
                        ForEach(Array(t.teams.enumerated()), id: \.offset) { _, club in
                            Divider().opacity(0.2)
                            CareerFrozenClubRow(team: club.team, year: y, teamWidth: teamWidth, cells: pitchingCells(club, visible: visiblePitchingColumns))
                        }
                    }
                    if index != sorted.indices.last {
                        Divider().opacity(0.4)
                    }
                }
                Divider()
                PitchingCareerFrozenTotalsRow(teamWidth: teamWidth)
                    .spokenRow("Career", SpokenStats.line(pitchingCells(agg, totals, visible: visiblePitchingColumns)))
            }
            .frame(width: paneWidth)
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            // Scrollable section — WAR + filtered optional columns.
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(spacing: 0) {
                    PitchingCareerScrollableHeader(visible: visiblePitchingColumns, sort: $ui.pitchingSort)
                        .modifier(PinnedColumnHeadings(top: headingsTop))
                    Divider()
                    ForEach(Array(sorted.enumerated()), id: \.offset) { index, season in
                        let isSelected = season.year.map(selectedSeasons.contains) ?? false
                        PitchingCareerScrollableSeasonRow(
                            season: season,
                            alternate: !index.isMultiple(of: 2),
                            visible: visiblePitchingColumns,
                            awardYear: season.year.flatMap { viewModel.awardsByYear[$0] },
                            isSelected: isSelected,
                            tint:       selectionTint,
                            onSelectToggle: { season.year.map(toggleSeasonSelection) },
                            onAwardTap: { presentingVoting = $0 }
                        )
                        .accessibilityHidden(true)      // read with its year
                        if let y = season.year, isTradedExpanded("pitching", y), let t = traded[y] {
                            ForEach(Array(t.teams.enumerated()), id: \.offset) { _, club in
                                Divider().opacity(0.2)
                                PitchingCareerScrollableClubRow(club: club, visible: visiblePitchingColumns)
                                    .accessibilityHidden(true)
                            }
                        }
                        if index != sorted.indices.last {
                            Divider().opacity(0.4)
                        }
                    }
                    Divider()
                    PitchingCareerScrollableTotalsRow(
                        agg: agg,
                        totals: totals,
                        visible: visiblePitchingColumns
                    )
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    /// Resolve a game-log row to a `Game` and push its box score.
    ///
    /// The row is only tappable when `boxScorePath` is non-nil AND the season
    /// can be served, so the two structural failures — no destination
    /// registered, an era with no slate — are decided BEFORE the tap. What
    /// remains is transient, which is why the error leaves the tap available
    /// rather than disabling the row.
    private func openBoxScore(for log: GameLog) {
        guard let ctx = boxScoreContext,
              let gameId = log.game_id,
              let date = log.game_date,
              let season = log.season,
              GameLogResolver.canResolve(season: season),
              pendingGameLogId == nil          // one at a time
        else { return }
        pendingGameLogId = gameId
        gameLogTapError = nil
        Task { @MainActor in
            defer { pendingGameLogId = nil }
            do {
                let game = try await GameLogResolver.resolve(
                    gameId: gameId, dateString: date, season: season)
                ctx.path.wrappedValue.append(game)
            } catch {
                gameLogTapError = error is GameLogResolver.Failure
                    ? "This game isn't in that day's list of games."
                    : "Check your connection and try again."
            }
        }
    }

    // MARK: - Game Logs

    /// `.id(showingBatting)` so flipping the role toggle recreates the
    /// inner GameLogsView (and its @StateObject VM) with the new role,
    /// rather than leaving stale data on screen until the next refresh.
    private var gameLogsTab: some View {
        // Binding passthrough so a Career-row tap can preload a year.
        // .id(showingBatting) still recreates the VM on role flip; the
        // new GameLogsViewModel's initialSeason: argument honors
        // gameLogYear so the chosen year survives the role swap too.
        GameLogsView(
            player: player,
            isPitcher: !showingBatting,
            officialPitching: showingBatting ? [] : viewModel.careerPitching?.seasons ?? [],
            onTapGame: boxScoreContext == nil ? nil : { openBoxScore(for: $0) },
            pendingGameId: pendingGameLogId,
            year: $ui.gameLogYear,
            scope: $ui.gameLogScope,
            postseasonSeasons: postseasonSeasonsShown,
            postseasonRecord: viewModel.postseason,
            postseasonYear: $ui.postseasonGameLogYear
        )
        .id(showingBatting)
    }

    /// The postseasons the side being shown has games in, newest first.
    private var postseasonSeasonsShown: [Int] {
        if showingBatting {
            return viewModel.postseason?.batting?.seasons.map(\.season) ?? []
        }
        return viewModel.postseason?.pitching?.seasons.map(\.season) ?? []
    }

    /// Programmatically jump the Game Logs tab to a specific season.
    /// Sets the shared year first so GameLogsViewModel picks up the
    /// right initial season when the tab activates, then switches the
    /// segmented control.
    private func jumpToGameLogs(year: Int) {
        gameLogYear = year
        selectedTab = .gameLogs
    }
}

/// A career season as VoiceOver reads it: one stop on its year, with the taps the
/// rest of the row takes as named actions.
private struct SpokenSeason {
    let label: String
    let value: String
    let isSelected: Bool
    let onOpen: () -> Void
    let onSelect: () -> Void
    let votes: [(name: String, open: () -> Void)]
}

private struct SpokenSeasonRow: ViewModifier {
    let spoken: SpokenSeason

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .spokenLabel(spoken.label, spoken.value)
            .accessibilityHint("Opens the game log")
            .accessibilityAddTraits(spoken.isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityActions {
                Button(spoken.isSelected ? "Unselect season" : "Select season to total", action: spoken.onSelect)
                ForEach(spoken.votes.indices, id: \.self) { i in
                    Button(spoken.votes[i].name, action: spoken.votes[i].open)
                }
            }
            .accessibilityAction(.default, spoken.onOpen)
    }
}

/// Keeps a career table's column headings at the top of the page while its rows
/// scroll under them. Drawn from the row's own position, which moves nothing in
/// the layout and isn't a scroll-position modifier (those shift the glass
/// cards' edges). The table's own clip takes the headings away with its last row.
private struct PinnedColumnHeadings: ViewModifier {
    let top: CGFloat

    func body(content: Content) -> some View {
        content
            .background {
                // Only while pinned: at rest the headings sit on the card itself.
                VStack(spacing: 0) {
                    Color(.secondarySystemGroupedBackground)
                    Divider()
                }
                // Up behind the floating name too, or rows show in the strip above the headings.
                .padding(.top, -top)
                .visualEffect { [top] view, proxy in
                    // This frame already carries the shift below, so pinned reads as `top`, never less.
                    view.opacity(proxy.frame(in: .scrollView(axis: .vertical)).minY < top + 1 ? 1 : 0)
                }
            }
            .visualEffect { [top] view, proxy in
                view.offset(y: max(0, top - proxy.frame(in: .scrollView(axis: .vertical)).minY))
            }
            .zIndex(1)
    }
}

// MARK: - Stat block

/// Shared chrome for both the legacy career grid and the current-
/// season grid: padding, glass effect, soft drop shadow. Extracted
/// so the two grid variants share the same outer look without
/// duplicating four modifier lines.
private struct GridCardChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3)
    }
}

/// Best rank to display in the third line of a current-season stat
/// cell. The VM picks MLB over league when both exist — a player who
/// leads MLB also leads their league by definition, but the MLB
/// framing is the more impressive number.
enum BestRank: Hashable {
    case league(Int, String)   // (rank, "AL" / "NL")
    case mlb(Int)              // 1st MLB, 5th MLB, …
}

/// Optional third-line slot beneath a stat cell. Three states:
///   • `.rank(BestRank)` — player is in the top 25 (league or MLB);
///     renders as "5th AL" / "1st MLB" in tier color.
///   • `.outside`        — the stat is rankable but the player isn't
///     in the top 25 anywhere; renders an em-dash in tertiary.
///   • `.unrankable`     — the stat itself isn't meaningfully ranked
///     (G, PA, GS, IP, K/9, BB); renders an invisible spacer so the
///     row stays the same height as cells that do have a rank line.
enum RankSlot: Hashable {
    case rank(BestRank)
    case outside
    case unrankable

    var isShown: Bool { if case .rank = self { return true } else { return false } }

    /// Whether a row of stats keeps a line for ranks: when it shows one, or may once they load.
    static func keepsLine(_ ranks: [RankSlot], loaded: Bool) -> Bool {
        ranks.contains { $0.isShown || (!loaded && $0 != .unrankable) }
    }
}

/// One cell on the current-season grid: value + label + rank slot.
/// Career cards use the legacy two-line `StatBlock(label:value:)`
/// initializer and don't need this shape.
struct StatItem {
    let label: String
    let value: String
    let rank: RankSlot
}

private struct StatBlock: View {
    let label: String
    let value: String
    /// Optional rank slot — nil renders the legacy two-line cell used
    /// by career cards; non-nil renders the three-line current-season
    /// cell with a rank label beneath the stat label.
    let rank: RankSlot?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The fixed small type under the number; it grows only at the accessibility sizes.
    private func small(_ size: CGFloat, _ weight: Font.Weight) -> Font {
        typeSize.isAccessibilitySize ? .caption2.weight(weight) : .system(size: size, weight: weight)
    }

    init(label: String, value: String, rank: RankSlot? = nil) {
        self.label = label
        self.value = value
        self.rank = rank
    }

    var body: some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                // Five to a row: at the largest text sizes ".192" needs about half its size to fit whole.
                .minimumScaleFactor(0.4)
                .padding(.horizontal, 4)      // or "135" and "618" read as one number there
            Text(label)
                .font(small(9, .bold))
                .foregroundStyle(.secondary)
                .tracking(0.6)
            // The large grid has no row of numbers to keep level, so it holds no empty line.
            if let rank, !typeSize.isAccessibilitySize || rank.isShown {
                rankLine(rank)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        // The number and its name together; read down the card they were ten numbers, then ten names.
        .spokenRow([SpokenStats.phrase(label, value) ?? "\(SpokenStats.name(label)), not available", spokenRank]
            .compactMap { $0 }.joined(separator: ", "), "")
    }

    private var spokenRank: String? {
        switch rank {
        case .rank(.league(let r, let lg)): return "\(SeasonStatsFormat.ordinal(r)) in the \(lg)"
        case .rank(.mlb(let r)):            return "\(SeasonStatsFormat.ordinal(r)) in the majors"
        default: return nil
        }
    }

    @ViewBuilder
    private func rankLine(_ slot: RankSlot) -> some View {
        switch slot {
        case .rank(.league(let r, let lg)):
            // "3 · AL" — plain integer + middle dot + scope. Tighter
            // than "3rd AL" and reads cleanly at .caption2 size; the
            // tier color carries the impressiveness signal.
            Text("\(r) · \(lg)")
                .font(small(10, .semibold))
                .foregroundStyle(rankTierColor(r))
                .monospacedDigit()
        case .rank(.mlb(let r)):
            Text("\(r) · MLB")
                .font(small(10, .semibold))
                .foregroundStyle(rankTierColor(r))
                .monospacedDigit()
        case .outside:
            // Rankable but outside top-25 — same invisible-spacer
            // treatment as `.unrankable` so the cell only shows a
            // third line when there's an actual rank to display.
            Text("—")
                .font(small(10, .semibold))
                .hidden()
        case .unrankable:
            // Invisible placeholder so non-rankable cells (G, PA,
            // GS, IP, K/9, BB) match the height of cells that do
            // show a rank line. `.hidden()` removes the view from
            // the render tree while reserving the same layout space
            // — using `.foregroundStyle(.clear)` on a Text isn't a
            // safe bet because `.clear` can resolve to a different
            // ShapeStyle conformer (`HierarchicalShapeStyle` etc.)
            // and leave the text visible in the system foreground.
            Text("—")
                .font(small(10, .semibold))
                .hidden()
        }
    }

    /// Rank-tier color scale. Applied to whichever scope the row is
    /// rendering (league or MLB) — the user reads the rank *number*
    /// for impressiveness, and the scope is conveyed by the suffix
    /// ("MLB" vs "AL"/"NL") rather than a separate hue.
    ///
    ///   1     → gold        (same shade as career league-leader)
    ///   2–5   → amber-orange (deep-bench top-of-leaderboard)
    ///   6–10  → blue         (clearly above average)
    ///   11–25 → secondary    (in the conversation, no tier signal)
    private static let gold  = tier(light: (0.53, 0.38, 0.00), dark: (0.85, 0.65, 0.13))
    private static let amber = tier(light: (0.64, 0.355, 0.00), dark: (0.90, 0.55, 0.10))

    /// Bright gold reads on the dark card but is 2.2:1 on the light one, so light
    /// mode takes a deeper shade of the same hue (over 4.5:1).
    private static func tier(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    private func rankTierColor(_ rank: Int) -> Color {
        switch rank {
        case 1:       return Self.gold
        case 2...5:   return Self.amber
        case 6...10:  return Color(.systemBlue)
        default:      return Color(.secondaryLabel)
        }
    }
}

// MARK: - Batting career table

// Frozen-pane total width — pinned on the VStack so the outer HStack
// doesn't hand it any extra space. Both batting and pitching career
// tables use the same Year/Age/Team layout, so this constant is shared.
//
//   leadingPad 12
// + year 32   + (2+2 cell padding)
// + age 24    + (2+2)
// + gap 4
// + team 30   + (2+2)
// = 114pt
//
private let careerFrozenPaneWidth: CGFloat = 114
/// Width of the per-season awards-chiplets cell — lives at the far right of
/// the scrollable section (after IBB on batting, after the optional pitching
/// columns), so widening it costs horizontal scroll and nothing else: no stat
/// column narrows, the table simply ends 65pt later.
///
/// Sized for the widest chip row that can be CONSTRUCTED, not the widest that
/// has occurred. Measured at the real chip font (`.system(size: 10, weight:
/// .semibold)`, monospaced digits) with " · " separators and the row's 8pt
/// horizontal padding:
///
///   AS · GG · SS · MVP-1 · ROY-1            153.4pt   (Ichiro 2001, real)
///   AS · SS · MVP-5 · CY-1 · ROY-1          163.2pt   (Valenzuela 1981, real — the widest ever)
///   AS · GG · SS · MVP-10 · CY-10 · ROY-10  207.6pt   (six chips, two-digit — constructible)
///
/// 150 fitted four chips and clipped at five: the previous value was set when
/// ROY rendered only for winners, so five-chip seasons did not exist. Adding
/// ROY vote finishes created the first two — and they are Ichiro and
/// Valenzuela, two of the most-viewed rows in the app.
///
/// Six has never happened (it needs a rookie pitcher who also wins a Gold
/// Glove) but it is reachable, and the point of sizing to the constructible
/// maximum is that the next award added to `chipItems` does not silently clip
/// the way this one did.
private let careerAwardsCellWidth: CGFloat = 215

// Column widths for the full Baseball Reference batting layout —
// 28 columns totaling ~902pt. Wider than the screen, so the table
// wraps in a horizontal ScrollView and the user swipes to see the
// trailing stats. Per-season counting stats stay under 1000, so the
// narrow widths (28-32pt) accommodate them comfortably; career totals
// (4,000+ hits, 1,500+ games) commafy via formatCount and use
// minimumScaleFactor in the totals row to shrink to fit.
private enum BattingCareerColumn {
    // Frozen pane (Year + Age + gap + Team) — pinned width:
    //   leadingPad 12 + year 32 + (2+2) + age 24 + (2+2) + gap 4
    //                 + team 30 + (2+2)                  = 114pt
    // Each cell adds 2pt left + 2pt right padding around its frame
    // width, hence the +4 per cell. See careerFrozenPaneWidth below.
    //
    // Year fits "Career" totals text at 9.5pt-semibold (~30pt) and
    // "2024" at 11pt monospaced. Age fits the "Age" header at
    // 11pt-semibold (~22pt). Team fits the "Team" header (~26pt) and
    // 3-letter codes like "LAD"/"CWS" at 11pt regular.
    static let year:    CGFloat = 32
    static let age:     CGFloat = 24
    /// Visual gap between the right-aligned Age cell and the
    /// left-aligned Team cell so values don't run together.
    static let ageTeamGap: CGFloat = 4
    static let team:    CGFloat = 30
    static let war:     CGFloat = 40
    /// oWAR / dWAR (approved 2026-11-18): a hitter's WAR in its two parts, right after WAR.
    static let owar:    CGFloat = 40
    static let dwar:    CGFloat = 40
    static let g:       CGFloat = 32
    static let pa:      CGFloat = 40
    static let ab:      CGFloat = 40
    static let r:       CGFloat = 32
    static let h:       CGFloat = 32
    static let doubles: CGFloat = 30
    static let triples: CGFloat = 28
    static let hr:      CGFloat = 30
    static let rbi:     CGFloat = 36
    static let sb:      CGFloat = 30
    static let cs:      CGFloat = 28
    static let bb:      CGFloat = 34
    static let so:      CGFloat = 36
    static let ba:      CGFloat = 38
    static let obp:     CGFloat = 38
    static let slg:     CGFloat = 38
    static let ops:     CGFloat = 44
    static let opsPlus: CGFloat = 38
    static let woba:    CGFloat = 44
    static let kPct:    CGFloat = 44
    static let bbPct:   CGFloat = 44
    static let tb:      CGFloat = 36
    static let gidp:    CGFloat = 34
    static let hbp:     CGFloat = 30
    static let sh:      CGFloat = 28
    static let sf:      CGFloat = 28
    static let ibb:     CGFloat = 32
}

// Full team name or city → display code, for the career table's team column.
// Lahman and Baseball-Reference codes ("LAN", "CL4") are not here: they go
// through the app's one code list, `teamAbbreviation(for:season:)`.
private let teamNameToDisplay: [String: String] = [
    // Full team names — happen for current-year rows when the nightly
    // update lands them via the bref override path with the long name
    // instead of the abbreviation.
    "Los Angeles Angels":   "LAA",
    "Los Angeles Dodgers":  "LAD",
    "New York Yankees":     "NYY",
    "New York Mets":        "NYM",
    "Chicago Cubs":         "CHC",
    "Chicago White Sox":    "CHW",
    "San Francisco Giants": "SF",
    "San Diego Padres":     "SD",
    "Tampa Bay Rays":       "TB",
    "Kansas City Royals":   "KC",
    "Washington Nationals": "WSH",
    "Arizona Diamondbacks": "ARI",
    "Colorado Rockies":     "COL",
    "Miami Marlins":        "MIA",
    "Atlanta Braves":       "ATL",
    "Houston Astros":       "HOU",
    "Seattle Mariners":     "SEA",
    "Texas Rangers":        "TEX",
    "Toronto Blue Jays":    "TOR",
    "Minnesota Twins":      "MIN",
    "Cleveland Guardians":  "CLE",
    "Detroit Tigers":       "DET",
    "Baltimore Orioles":    "BAL",
    "Boston Red Sox":       "BOS",
    "Oakland Athletics":    "OAK",
    "Athletics":            "ATH",
    "Philadelphia Phillies":"PHI",
    "Milwaukee Brewers":    "MIL",
    "Cincinnati Reds":      "CIN",
    "St. Louis Cardinals":  "STL",
    "Pittsburgh Pirates":   "PIT",
    // City-only values — emitted by the nightly bwar path when bref
    // data isn't available (`_TEAM_DISPLAY` ships just the city).
    // Single-team cities map directly. Two-team cities ("Los Angeles",
    // "New York", "Chicago") are intentionally NOT in this dict;
    // displayTeamCode handles them via the league switch instead.
    "Texas":         "TEX",
    "Houston":       "HOU",
    "Seattle":       "SEA",
    "Boston":        "BOS",
    "Detroit":       "DET",
    "Minnesota":     "MIN",
    "Cleveland":     "CLE",
    "Baltimore":     "BAL",
    "Oakland":       "OAK",
    "Toronto":       "TOR",
    "Tampa Bay":     "TB",
    "Kansas City":   "KC",
    "Atlanta":       "ATL",
    "Philadelphia":  "PHI",
    "Milwaukee":     "MIL",
    "Cincinnati":    "CIN",
    "Pittsburgh":    "PIT",
    "Colorado":      "COL",
    "Arizona":       "ARI",
    "Miami":         "MIA",
    "Washington":    "WSH",
    "San Francisco": "SF",
    "San Diego":     "SD",
    "St. Louis":     "STL",
]

/// Resolve any of the team-column shapes (Lahman code, bref code,
/// full team name, city-only value) to a 2–3 char display code.
///
/// Order of resolution:
///   1. Empty/nil → "—"
///   2. Already short (≤3 chars) → `teamAbbreviation(for:season:)`.
///   3. Exact match against the full-name dict → mapped code.
///   4. League-aware disambiguation for ambiguous two-team cities
///      ("Los Angeles", "New York", "Chicago") — picks LAA vs LAD
///      etc. based on the league field on the season.
///   5. Substring match — `raw.contains(key) || key.contains(raw)`.
///      Catches the ambiguous-city case when no league info is
///      available; first iteration wins (dict-order dependent).
///   6. Last resort: first 3 chars uppercased.
private func displayTeamCode(_ raw: String?, season: Int?, league: String? = nil) -> String {
    guard let raw = raw, !raw.isEmpty else { return "—" }

    if raw.count <= 3 {
        return teamAbbreviation(for: raw, season: season)
    }

    if let code = teamNameToDisplay[raw] { return code }

    // Two-team cities — disambiguate via the league field before
    // falling through to the (non-deterministic) substring match.
    switch (raw, league) {
    case ("Los Angeles", "AL"): return "LAA"
    case ("Los Angeles", "NL"): return "LAD"
    case ("New York",    "AL"): return "NYY"
    case ("New York",    "NL"): return "NYM"
    case ("Chicago",     "AL"): return "CHW"
    case ("Chicago",     "NL"): return "CHC"
    default: break
    }

    for (key, value) in teamNameToDisplay {
        if raw.contains(key) || key.contains(raw) {
            return value
        }
    }

    return String(raw.prefix(3)).uppercased()
}

// MARK: - Frozen section (Year, Age, Team)

private struct BattingCareerFrozenHeader: View {
    @Binding var sort: CareerSort
    /// Widened to fit "All teams" when the player has a traded season (TradedLayout).
    var teamWidth: CGFloat = BattingCareerColumn.team
    var body: some View {
        HStack(spacing: 0) {
            CareerHeaderCell(label: "Year", width: BattingCareerColumn.year,
                             alignment: .leading,  sort: $sort)
            CareerHeaderCell(label: "Age",  width: BattingCareerColumn.age,
                             alignment: .trailing, sort: $sort)
            // Explicit Color.clear gap so right-aligned Age and
            // left-aligned Team don't touch ("34LAA" → "34   LAA").
            Color.clear.frame(width: BattingCareerColumn.ageTeamGap)
            CareerHeaderCell(label: "Team", width: teamWidth,
                             alignment: .leading,  sort: $sort)
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.leading, 12)
        .frame(height: 28)
    }
}

// MARK: - Awards chiclet cell (shared by batting + pitching rows)

/// Routing destination for an MVP / Cy Young / ROY chiclet tap.
/// Identifiable so a parent's `.sheet(item:)` can drive presentation
/// off this struct directly.
struct AwardVotingDestination: Identifiable, Hashable {
    let award: String   // "MVP" / "CY Young" / "ROY"
    let year: Int
    let league: String  // "AL" / "NL" / "ML"
    var id: String { "\(award)-\(year)-\(league)" }
    /// The award in words, for VoiceOver.
    var spoken: String { award == "ROY" ? "Rookie of the Year" : award }
}

/// Per-season awards cell — text-only chips separated by " · ", with
/// a leading 0.5pt rule that visually splits the awards column from
/// the IBB / SO-BB cell to its left. MVP / CY / ROY chips are
/// underlined to signal they're tappable; everything else is inert
/// text. AS and SS are grey (no ranking concept); GG is gold;
/// MVP-N / CY-N use the tiered gold→accent→primary ramp.
private struct CareerAwardChipsCell: View {
    let year: Int?
    let league: String?
    let awardYear: PlayerAwardYear?
    let onAwardTap: (AwardVotingDestination) -> Void
    /// The large-text table's cell: its own label, type that grows, its own width.
    var large = false

    var isEmpty: Bool { chipItems.isEmpty }

    /// Each chip in words, "3rd in MVP voting", and the ballot it opens.
    var spoken: [(words: String, vote: AwardVotingDestination?)] {
        chipItems.map { item in
            let words: String
            switch item.text {
            case "AS": words = "All-Star"
            case "GG": words = "Gold Glove"
            case "SS": words = "Silver Slugger"
            default:
                let rank = item.text.split(separator: "-").last.flatMap { Int($0) }
                words = "\(rank.map(SeasonStatsFormat.ordinal) ?? "") in \(item.destination?.spoken ?? item.text) voting"
            }
            return (words, item.destination)
        }
    }
    private var separatorFont: Font { large ? .caption : .system(size: 10) }
    private var chipFont: Font { large ? .caption.weight(.semibold) : .system(size: 10, weight: .semibold) }

    /// One chip's content + style. Tappable chips carry a non-nil
    /// destination; inert chips leave it nil.
    private struct ChipItem {
        let text: String
        let color: Color
        let destination: AwardVotingDestination?
    }

    var body: some View {
        if large {
            VStack(alignment: .leading, spacing: 0) {
                Text("AWARDS").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                chipsRow
            }
            .fixedSize()
        } else {
            tableCell
        }
    }

    private var tableCell: some View {
        HStack(spacing: 0) {
            // Leading vertical rule — separates the awards column
            // from the trailing stat cell on its left so the eye
            // catches the "different content" boundary.
            Rectangle()
                .fill(Color(.separator))
                .frame(width: 0.5)
                .padding(.vertical, 4)
            chipsRow
        }
        .frame(width: careerAwardsCellWidth, alignment: .leading)
    }

    private var chipsRow: some View {
        HStack(spacing: 0) {
            let items = chipItems
            ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                if idx > 0 {
                    Text(" · ")
                        .font(separatorFont)
                        .foregroundStyle(.tertiary)
                }
                chipView(item)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }

    private var chipItems: [ChipItem] {
        guard let chips else { return [] }
        var out: [ChipItem] = []
        // AS is binary (you were an All-Star or not) — `.secondary`
        // grey reads as "factual marker," matching the SS tone.
        if chips.allstar {
            out.append(ChipItem(text: "AS", color: .secondary, destination: nil))
        }
        if chips.goldGlove {
            // GG is a winners-only honor but it's a single-tier marker
            // (no ranking concept), so it sits in the same `.secondary`
            // tone as AS and SS. The gold-tier color is reserved for
            // rank-1 voting finishes (MVP-1 / CY-1), which keep the
            // gold-tier reading distinct.
            out.append(ChipItem(text: "GG", color: .secondary, destination: nil))
        }
        if chips.silverSlugger {
            out.append(ChipItem(text: "SS", color: .secondary, destination: nil))
        }
        if let rank = chips.mvpRank, let dest = destination("MVP") {
            out.append(ChipItem(text: "MVP-\(rank)",
                                color: rankColor(rank),
                                destination: dest))
        }
        if let rank = chips.cyRank, let dest = destination("CY Young") {
            out.append(ChipItem(text: "CY-\(rank)",
                                color: rankColor(rank),
                                destination: dest))
        }
        // ROY draws exactly like MVP and CY: the rank, gold at first place.
        // The ranked branch comes FIRST and the two are mutually exclusive — a
        // winner also carries a rank-1 row in `votes`, so an unguarded pair
        // would draw both "ROY-1" and the fallback on the same season.
        if let rank = chips.royRank, let dest = destination("ROY") {
            out.append(ChipItem(text: "ROY-\(rank)",
                                color: rankColor(rank),
                                destination: dest))
        } else if chips.royWinner, let dest = destination("ROY") {
            // A win recorded before its ballot rows land — an award announced
            // ahead of the share file being republished. No such rows exist
            // today (checked: zero winners lack a ballot), so this is purely a
            // guard against a data-timing gap showing nothing where a trophy
            // belongs. A winner is rank 1 by definition, hence the same text.
            out.append(ChipItem(text: "ROY-1",
                                color: rankColor(1),
                                destination: dest))
        }
        return out
    }

    @ViewBuilder
    private func chipView(_ item: ChipItem) -> some View {
        if let dest = item.destination {
            // Tappable — underline signals interactivity (the chip
            // routes to AwardVotingView for that ballot).
            Button {
                onAwardTap(dest)
            } label: {
                Text(item.text)
                    .font(chipFont)
                    .monospacedDigit()
                    .foregroundStyle(item.color)
                    .underline()
                    // The row is height-constrained (28pt), so a chip that
                    // wraps loses its second line WITHOUT any visual sign —
                    // "ROY-1" renders as "ROY-" and the rank silently vanishes.
                    // Holding one line converts that into an ellipsis, which is
                    // at least legible as truncation. Belt-and-braces: the cell
                    // is sized so this should never fire.
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
        } else {
            Text(item.text)
                .font(chipFont)
                .monospacedDigit()
                .foregroundStyle(item.color)
        }
    }

    private func destination(_ award: String) -> AwardVotingDestination? {
        guard let y = year, let lg = nonEmptyLeague else { return nil }
        return AwardVotingDestination(award: award, year: y, league: lg)
    }

    private var nonEmptyLeague: String? {
        guard let lg = league, !lg.isEmpty else { return "ML" }
        return lg
    }

    private var chips: AwardChips? { AwardChips(awardYear) }

    /// Gold = rank 1, accent = top-3, primary = top-10.
    private func rankColor(_ rank: Int) -> Color {
        if rank == 1 { return goldenColor }
        if rank <= 3 { return .accentColor }
        return .primary
    }

    private var goldenColor: Color {
        Color(red: 0.85, green: 0.65, blue: 0.13)
    }
}

/// Career-trophy badges below the bio rows. Uses a custom flow
/// layout that wraps badges to a second row when they exceed the
/// container width — same visual rhythm as a wrapping tag cloud,
/// no horizontal scrolling. Translucent (no pill backgrounds) so
/// the team-color header gradient carries through.
private struct HeaderAwardsWrap: View {
    let counts: [String: Int]
    @ScaledMetric(relativeTo: .caption2) private var lineHeight: CGFloat = 16

    /// Icon choices map to SF Symbols available in the current SDK.
    /// MVP gets `medal.fill` (distinct from CY's trophy). GG uses
    /// `figure.baseball` to evoke the defensive player silhouette
    /// without inventing a non-existent `baseball.glove`. SS uses
    /// `baseball.diamond.bases` — SF Symbols ships this since iOS
    /// 17 and reads as the field a slugger rounds; renders as the
    /// missing-symbol placeholder if the SDK is ever older, never a
    /// compile error.
    private static let displayOrder: [(key: String, label: String, sf: String)] = [
        ("MVP",              "MVP",    "medal.fill"),
        ("CY Young",         "CY",     "baseball.fill"),
        ("ROY",              "ROY",    "rosette"),
        ("All-Star",         "AS",     "star.fill"),
        ("Gold Glove",       "GG",     "hand.raised.fill"),
        ("Silver Slugger",   "SS",     "figure.baseball"),
        ("World Series MVP", "WS MVP", "crown.fill"),
    ]

    var body: some View {
        FlowLayout(spacing: 10, lineSpacing: 4) {
            ForEach(visibleEntries, id: \.key) { entry in
                badge(label: entry.label,
                      sfSymbol: entry.sf,
                      count: counts[entry.key] ?? 0)
            }
        }
    }

    private var visibleEntries: [(key: String, label: String, sf: String)] {
        Self.displayOrder.filter { (counts[$0.key] ?? 0) > 0 }
    }

    /// Translucent badge — icon + "Nx LABEL" in secondary tone.
    private func badge(label: String, sfSymbol: String, count: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: sfSymbol)
                .font(.caption2.weight(.semibold))
            Text("\(count)× \(label)")
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        // One line height for every badge, so rows are even; it grows with the text (a
        // fixed 16 pt printed the rows over each other at the largest sizes).
        .frame(height: lineHeight)
    }
}

/// Simple `Layout`-protocol flow / wrap layout. Lays subviews left-
/// to-right with `spacing` between siblings on a line, breaking to
/// the next line (separated by `lineSpacing`) when the next subview
/// wouldn't fit in the proposed width. Used by the header awards
/// row — wraps trophies to a second line on narrow widths instead
/// of horizontally scrolling.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let lines = lines(of: subviews, maxWidth: maxWidth)
        let height = lines.map { $0.height }.reduce(0, +)
                   + lineSpacing * CGFloat(max(0, lines.count - 1))
        let width = lines.map { $0.width }.max() ?? 0
        return CGSize(width: min(width, maxWidth), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var y = bounds.minY
        for line in lines(of: subviews, maxWidth: maxWidth) {
            var x = bounds.minX
            for entry in line.entries {
                entry.subview.place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: entry.size.width,
                                               height: entry.size.height)
                )
                x += entry.size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }

    /// Walk the subview list, breaking into lines whenever the next
    /// item wouldn't fit. Caches each subview's measured size so
    /// `placeSubviews` doesn't re-measure.
    private func lines(of subviews: Subviews, maxWidth: CGFloat) -> [Line] {
        var lines: [Line] = []
        var current = Line()
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            let extra = current.entries.isEmpty ? 0 : spacing
            if current.width + extra + size.width > maxWidth && !current.entries.isEmpty {
                lines.append(current)
                current = Line()
            }
            let leadingGap = current.entries.isEmpty ? 0 : spacing
            current.entries.append(.init(subview: sub, size: size))
            current.width += leadingGap + size.width
            current.height = max(current.height, size.height)
        }
        if !current.entries.isEmpty { lines.append(current) }
        return lines
    }

    private struct Line {
        struct Entry { let subview: LayoutSubview; let size: CGSize }
        var entries: [Entry] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }
}

/// Derived per-year award chiclet state. Builds from the raw
/// `PlayerAwardYear` block — checking the `awards` array for the
/// non-voted trophies (Gold Glove, Silver Slugger, ROY winner) and
/// the `votes` array for MVP/CY top-10 finishes. `isEmpty` lets the
/// row skip rendering when a player had no awards in a given year.
struct AwardChips {
    let allstar: Bool
    let goldGlove: Bool
    let silverSlugger: Bool
    let royWinner: Bool
    let mvpRank: Int?
    let cyRank: Int?
    /// A ROY finish that was NOT a win. Winners keep `royWinner` and render as
    /// "ROY"; this carries 2nd through 10th so a runner-up is not invisible.
    let royRank: Int?

    init(_ y: PlayerAwardYear?) {
        guard let y else {
            self.allstar = false
            self.goldGlove = false
            self.silverSlugger = false
            self.royWinner = false
            self.mvpRank = nil
            self.cyRank = nil
            self.royRank = nil
            return
        }
        self.allstar       = y.allstar
        self.goldGlove     = y.awards.contains { $0.award_name == "Gold Glove" }
        self.silverSlugger = y.awards.contains { $0.award_name == "Silver Slugger" }
        self.royWinner     = y.awards.contains { $0.award_name == "Rookie of the Year" }
        // Only surface top-10 finishes — beyond that the single-row
        // "27th in MVP voting" chiclet is more noise than signal in the tight
        // career-table cell.
        //
        // All three awards read `votes` (the ballot), NOT `awards` (winners).
        // ROY did not, which is why a runner-up showed nothing at all: the
        // payload carried the finish, the row simply never looked at it. That
        // hid 821 player-seasons — Puig's 2013 NL ROY-2 among them, and 300
        // top-three finishes in all. `royWinner` above still reads the winners
        // table, but only as a fallback for a win whose ballot rows have not
        // landed yet — see `chipItems`, which prefers the ranked form so a
        // winner draws "ROY-1" in the same gold as "MVP-1" and "CY-1".
        //
        // The cap does different work per award: MVP has 5,454 non-winning
        // finishes of which only 1,915 are top-10, so it prunes hard. ROY's
        // ballot is short — 809 of its 821 are already top-10 — so it prunes
        // almost nothing there. Kept uniform anyway; a rule that varies by
        // award is harder to explain than the handful of rows it saves.
        let mvpVote = y.votes.first { $0.award_id == "MVP" }
        self.mvpRank = mvpVote.flatMap { $0.rank }.flatMap { $0 <= 10 ? $0 : nil }
        let cyVote  = y.votes.first { $0.award_id == "CY Young" }
        self.cyRank  = cyVote.flatMap { $0.rank }.flatMap { $0 <= 10 ? $0 : nil }
        let royVote = y.votes.first { $0.award_id == "ROY" }
        self.royRank = royVote.flatMap { $0.rank }.flatMap { $0 <= 10 ? $0 : nil }
    }

    var isEmpty: Bool {
        !allstar && !goldGlove && !silverSlugger && !royWinner
            && mvpRank == nil && cyRank == nil && royRank == nil
    }
}

private struct BattingCareerFrozenSeasonRow: View {
    let season: CareerSeason
    let birthYear:  Int?
    let birthMonth: Int?
    let birthDay:   Int?
    let alternate:  Bool
    /// Reflects whether this year is in the parent's `selectedSeasons`.
    /// Drives the team-color row tint; doesn't change tap behavior.
    let isSelected: Bool
    /// Team-color selection wash applied at 15% opacity when
    /// `isSelected`. Same source as the page-level header tint.
    let tint: Color
    /// Year + Age cluster tap. Parent jumps the Game Logs tab to
    /// this season's year.
    let onTapYearCell: () -> Void
    /// Team cell tap (and every non-Year/Age cell across the row).
    /// Toggles this year in the parent's selection set.
    let onSelectToggle: () -> Void
    /// Widened to fit "All teams" when the player has a traded season (TradedLayout).
    var teamWidth: CGFloat = BattingCareerColumn.team
    /// A traded season: the row is the season total, labelled "All teams",
    /// and its Team cell expands and collapses its club rows.
    var allTeams: Bool = false
    var expanded: Bool = false
    var clubCount: Int = 0
    var onToggleExpand: () -> Void = {}
    let spoken: SpokenSeason

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(formatYear(season.year))
                    .frame(width: BattingCareerColumn.year, alignment: .leading)
                    .padding(.horizontal, 2)
                Text(formatAge(seasonYear: season.year,
                               birthYear: birthYear,
                               birthMonth: birthMonth,
                               birthDay: birthDay))
                    .frame(width: BattingCareerColumn.age, alignment: .trailing)
                    .monospacedDigit()
                    .padding(.horizontal, 2)
            }
            .contentShape(Rectangle())
            .onTapGesture { onTapYearCell() }
            .modifier(SpokenSeasonRow(spoken: spoken))

            Color.clear.frame(width: BattingCareerColumn.ageTeamGap)
            // Lahman → modern code lookup with league disambiguation
            // for two-team cities ("Los Angeles" + AL → "LAA" vs +NL
            // → "LAD"). Anything outside the dict (already-modern
            // codes, ancient teams) passes through.
            if allTeams {
                TradedDisclosure(expanded: expanded, clubCount: clubCount, onToggle: onToggleExpand)
                    .frame(width: teamWidth, alignment: .leading)
                    .padding(.horizontal, 2)
            } else {
                Text(displayTeamCode(season.team, season: season.year, league: season.league))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: teamWidth, alignment: .leading)
                    .padding(.horizontal, 2)
                    .contentShape(Rectangle())
                    .onTapGesture { onSelectToggle() }
                    .accessibilityHidden(true)      // read with the year
            }
        }
        .font(.system(size: 11))
        .padding(.leading, 12)
        .frame(maxWidth: .infinity, alignment: .leading)     // the highlight reaches the numbers' side
        .frame(height: 28)
        .background(careerRowBackground(
            isSelected: isSelected, tint: tint, alternate: alternate
        ))
        .animation(.easeInOut(duration: 0.15), value: isSelected)
    }
}

private struct BattingCareerFrozenTotalsRow: View {
    /// Widened to fit "All teams" when the player has a traded season (TradedLayout).
    var teamWidth: CGFloat = BattingCareerColumn.team
    var body: some View {
        HStack(spacing: 0) {
            Text("Career").frame(width: BattingCareerColumn.year, alignment: .leading)
                .padding(.horizontal, 2)
            Color.clear.frame(width: BattingCareerColumn.age)
                .padding(.horizontal, 2)
            Color.clear.frame(width: BattingCareerColumn.ageTeamGap)
            Color.clear.frame(width: teamWidth)
                .padding(.horizontal, 2)
        }
        .font(.system(size: 9.5, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.leading, 12)
        .frame(height: 28)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Scrollable section (WAR through IBB)

private struct BattingCareerScrollableHeader: View {
    let visible: Set<String>
    @Binding var sort: CareerSort
    var body: some View {
        HStack(spacing: 0) {
            // Core — always shown.
            CareerHeaderCell(label: "WAR", width: BattingCareerColumn.war, alignment: .trailing, sort: $sort)
            CareerHeaderCell(label: "oWAR", width: BattingCareerColumn.owar, alignment: .trailing, sort: $sort)
            CareerHeaderCell(label: "dWAR", width: BattingCareerColumn.dwar, alignment: .trailing, sort: $sort)
            CareerHeaderCell(label: "G",   width: BattingCareerColumn.g,   alignment: .trailing, sort: $sort)
            CareerHeaderCell(label: "PA",  width: BattingCareerColumn.pa,  alignment: .trailing, sort: $sort)
            CareerHeaderCell(label: "AB",  width: BattingCareerColumn.ab,  alignment: .trailing, sort: $sort)
            // Optional — render only when visible.
            if visible.contains("R")    { CareerHeaderCell(label: "R",    width: BattingCareerColumn.r,       alignment: .trailing, sort: $sort) }
            if visible.contains("H")    { CareerHeaderCell(label: "H",    width: BattingCareerColumn.h,       alignment: .trailing, sort: $sort) }
            if visible.contains("2B")   { CareerHeaderCell(label: "2B",   width: BattingCareerColumn.doubles, alignment: .trailing, sort: $sort) }
            if visible.contains("3B")   { CareerHeaderCell(label: "3B",   width: BattingCareerColumn.triples, alignment: .trailing, sort: $sort) }
            if visible.contains("HR")   { CareerHeaderCell(label: "HR",   width: BattingCareerColumn.hr,      alignment: .trailing, sort: $sort) }
            if visible.contains("RBI")  { CareerHeaderCell(label: "RBI",  width: BattingCareerColumn.rbi,     alignment: .trailing, sort: $sort) }
            if visible.contains("SB")   { CareerHeaderCell(label: "SB",   width: BattingCareerColumn.sb,      alignment: .trailing, sort: $sort) }
            if visible.contains("CS")   { CareerHeaderCell(label: "CS",   width: BattingCareerColumn.cs,      alignment: .trailing, sort: $sort) }
            if visible.contains("BB")   { CareerHeaderCell(label: "BB",   width: BattingCareerColumn.bb,      alignment: .trailing, sort: $sort) }
            if visible.contains("SO")   { CareerHeaderCell(label: "SO",   width: BattingCareerColumn.so,      alignment: .trailing, sort: $sort) }
            if visible.contains("AVG")  { CareerHeaderCell(label: "AVG",  width: BattingCareerColumn.ba,    alignment: .trailing, sort: $sort) }
            if visible.contains("OBP")  { CareerHeaderCell(label: "OBP",  width: BattingCareerColumn.obp,     alignment: .trailing, sort: $sort) }
            if visible.contains("SLG")  { CareerHeaderCell(label: "SLG",  width: BattingCareerColumn.slg,     alignment: .trailing, sort: $sort) }
            if visible.contains("OPS")  { CareerHeaderCell(label: "OPS",  width: BattingCareerColumn.ops,     alignment: .trailing, sort: $sort) }
            if visible.contains("OPS+") { CareerHeaderCell(label: "OPS+", width: BattingCareerColumn.opsPlus, alignment: .trailing, sort: $sort) }
            if visible.contains("wOBA") { CareerHeaderCell(label: "wOBA", width: BattingCareerColumn.woba, alignment: .trailing, sort: $sort) }
            if visible.contains("K%")   { CareerHeaderCell(label: "K%",   width: BattingCareerColumn.kPct, alignment: .trailing, sort: $sort) }
            if visible.contains("BB%")  { CareerHeaderCell(label: "BB%",  width: BattingCareerColumn.bbPct, alignment: .trailing, sort: $sort) }
            if visible.contains("TB")   { CareerHeaderCell(label: "TB",   width: BattingCareerColumn.tb,      alignment: .trailing, sort: $sort) }
            if visible.contains("GIDP") { CareerHeaderCell(label: "GIDP", width: BattingCareerColumn.gidp,    alignment: .trailing, sort: $sort) }
            if visible.contains("HBP")  { CareerHeaderCell(label: "HBP",  width: BattingCareerColumn.hbp,     alignment: .trailing, sort: $sort) }
            if visible.contains("SH")   { CareerHeaderCell(label: "SH",   width: BattingCareerColumn.sh,      alignment: .trailing, sort: $sort) }
            if visible.contains("SF")   { CareerHeaderCell(label: "SF",   width: BattingCareerColumn.sf,      alignment: .trailing, sort: $sort) }
            if visible.contains("IBB")  { CareerHeaderCell(label: "IBB",  width: BattingCareerColumn.ibb,     alignment: .trailing, sort: $sort) }
            // Awards column lives at the far right of the
            // scrollable section. Non-sortable, so plain text
            // rather than a CareerHeaderCell.
            Text("Awards")
                .accessibilityHidden(true)
                .frame(width: careerAwardsCellWidth, alignment: .leading)
                .padding(.horizontal, 2)
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.trailing, 12)
        .frame(height: 28)
    }
}

private struct BattingCareerScrollableSeasonRow: View {
    let season: CareerSeason
    let alternate: Bool
    let visible: Set<String>
    let awardYear: PlayerAwardYear?
    /// Reflects whether this year is in the parent's `selectedSeasons`.
    let isSelected: Bool
    /// Team-color selection wash (15% opacity when `isSelected`).
    let tint: Color
    /// Toggle this season's selection. Fires from a tap anywhere on
    /// the scrollable half of the row (award-chip taps win on their
    /// own subview so they don't accidentally flip selection).
    let onSelectToggle: () -> Void
    /// Invoked when the user taps an MVP / CY / ROY chip in the
    /// awards cell. Parent presents AwardVotingView.
    let onAwardTap: (AwardVotingDestination) -> Void

    var body: some View {
        let l = season.leaders
        HStack(spacing: 0) {
            // Core
            leaderCell(formatWAR(season.WAR),    label: "WAR", leaders: l, width: BattingCareerColumn.war)
            Text(formatWAR(season.oWAR)).frame(width: BattingCareerColumn.owar, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatWAR(season.dWAR)).frame(width: BattingCareerColumn.dwar, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatCount(season.G)) .frame(width: BattingCareerColumn.g,  alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatCount(season.PA)).frame(width: BattingCareerColumn.pa, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatCount(season.AB)).frame(width: BattingCareerColumn.ab, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            // Optional. Every stat in _LEADER_BATTING_STATS uses
            // leaderCell — including TB, which is now stored on
            // player_seasons (with an init_db backfill for historical
            // rows). seasonTB() falls back to on-device derivation
            // for any pre-backfill rows.
            if visible.contains("R")    { leaderCell(formatCount(season.R),       label: "R",    leaders: l, width: BattingCareerColumn.r) }
            if visible.contains("H")    { leaderCell(formatCount(season.H),       label: "H",    leaders: l, width: BattingCareerColumn.h) }
            if visible.contains("2B")   { leaderCell(formatCount(season.doubles), label: "2B",   leaders: l, width: BattingCareerColumn.doubles) }
            if visible.contains("3B")   { leaderCell(formatCount(season.triples), label: "3B",   leaders: l, width: BattingCareerColumn.triples) }
            if visible.contains("HR")   { leaderCell(formatCount(season.HR),      label: "HR",   leaders: l, width: BattingCareerColumn.hr) }
            if visible.contains("RBI")  { leaderCell(formatCount(season.RBI),     label: "RBI",  leaders: l, width: BattingCareerColumn.rbi) }
            if visible.contains("SB")   { leaderCell(formatCount(season.SB),      label: "SB",   leaders: l, width: BattingCareerColumn.sb) }
            if visible.contains("CS")   { leaderCell(formatCount(season.CS),      label: "CS",   leaders: l, width: BattingCareerColumn.cs) }
            if visible.contains("BB")   { leaderCell(formatCount(season.BB),      label: "BB",   leaders: l, width: BattingCareerColumn.bb) }
            if visible.contains("SO")   { leaderCell(formatCount(season.SO),      label: "SO",   leaders: l, width: BattingCareerColumn.so) }
            if visible.contains("AVG")  { leaderCell(format3(season.BA),          label: "AVG",  leaders: l, width: BattingCareerColumn.ba) }
            if visible.contains("OBP")  { leaderCell(format3(season.OBP),         label: "OBP",  leaders: l, width: BattingCareerColumn.obp) }
            if visible.contains("SLG")  { leaderCell(format3(season.SLG),         label: "SLG",  leaders: l, width: BattingCareerColumn.slg) }
            if visible.contains("OPS")  { leaderCell(format3(season.OPS),         label: "OPS",  leaders: l, width: BattingCareerColumn.ops) }
            if visible.contains("OPS+") { leaderCell(formatRoundedInt(season.OPS_plus), label: "OPS+", leaders: l, width: BattingCareerColumn.opsPlus) }
            if visible.contains("wOBA") { leaderCell(format3(season.wOBA),  label: "wOBA", leaders: l, width: BattingCareerColumn.woba) }
            if visible.contains("K%")   { leaderCell(formatPct(season.K_pct), label: "K%",  leaders: l, width: BattingCareerColumn.kPct) }
            if visible.contains("BB%")  { leaderCell(formatPct(season.BB_pct), label: "BB%", leaders: l, width: BattingCareerColumn.bbPct) }
            if visible.contains("TB")   { leaderCell(formatCount(seasonTB(season)), label: "TB", leaders: l, width: BattingCareerColumn.tb) }
            if visible.contains("GIDP") { leaderCell(formatCount(season.GIDP),    label: "GIDP", leaders: l, width: BattingCareerColumn.gidp) }
            if visible.contains("HBP")  { leaderCell(formatCount(season.HBP),     label: "HBP",  leaders: l, width: BattingCareerColumn.hbp) }
            if visible.contains("SH")   { leaderCell(formatCount(season.SH),      label: "SH",   leaders: l, width: BattingCareerColumn.sh) }
            if visible.contains("SF")   { leaderCell(formatCount(season.SF),      label: "SF",   leaders: l, width: BattingCareerColumn.sf) }
            if visible.contains("IBB")  { leaderCell(formatCount(season.IBB),     label: "IBB",  leaders: l, width: BattingCareerColumn.ibb) }
            CareerAwardChipsCell(
                year: season.year,
                league: season.league,
                awardYear: awardYear,
                onAwardTap: onAwardTap
            )
        }
        .font(.system(size: 11))
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity)     // the highlight fills the table's width; the numbers stay put
        .frame(height: 28)
        .background(careerRowBackground(
            isSelected: isSelected, tint: tint, alternate: alternate
        ))
        .contentShape(Rectangle())
        .onTapGesture { onSelectToggle() }
        .animation(.easeInOut(duration: 0.15), value: isSelected)
    }
}

private struct BattingCareerScrollableTotalsRow: View {
    let agg: BattingCareerAgg
    /// Backend-computed `career_totals`. OPS+ comes from here
    /// rather than the local agg so the iOS number matches what
    /// `/players/{id}/stats/career` ships (and what bref publishes).
    let totals: CareerTotals?
    let visible: Set<String>

    var body: some View {
        HStack(spacing: 0) {
            // Core
            Text(formatWAR(agg.war))
                .frame(width: BattingCareerColumn.war, alignment: .trailing)
                .monospacedDigit()
                .padding(.horizontal, 2)
            Text(formatWAR(agg.owar)).frame(width: BattingCareerColumn.owar, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatWAR(agg.dwar)).frame(width: BattingCareerColumn.dwar, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatCount(agg.g)) .frame(width: BattingCareerColumn.g,  alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatCount(agg.pa)).frame(width: BattingCareerColumn.pa, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            Text(formatCount(agg.ab)).frame(width: BattingCareerColumn.ab, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            // Optional
            if visible.contains("R")    { Text(formatCount(agg.r))   .frame(width: BattingCareerColumn.r,       alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("H")    { Text(formatCount(agg.h))   .frame(width: BattingCareerColumn.h,       alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("2B")   { Text(formatCount(agg.dbl)) .frame(width: BattingCareerColumn.doubles, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("3B")   { Text(formatCount(agg.trp)) .frame(width: BattingCareerColumn.triples, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("HR")   { Text(formatCount(agg.hr))  .frame(width: BattingCareerColumn.hr,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("RBI")  { Text(formatCount(agg.rbi)) .frame(width: BattingCareerColumn.rbi,     alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SB")   { Text(formatCount(agg.sb))  .frame(width: BattingCareerColumn.sb,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("CS")   { Text(formatCount(agg.cs))  .frame(width: BattingCareerColumn.cs,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("BB")   { Text(formatCount(agg.bb))  .frame(width: BattingCareerColumn.bb,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SO")   { Text(formatCount(agg.so))  .frame(width: BattingCareerColumn.so,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("AVG")  { Text(format3(agg.avg))     .frame(width: BattingCareerColumn.ba,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("OBP")  { Text(format3(agg.obp))     .frame(width: BattingCareerColumn.obp,     alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SLG")  { Text(format3(agg.slg))     .frame(width: BattingCareerColumn.slg,     alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("OPS")  { Text(format3(agg.ops))     .frame(width: BattingCareerColumn.ops,     alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("OPS+") {
                Text(formatRoundedInt(totals?.OPS_plus))
                    .frame(width: BattingCareerColumn.opsPlus, alignment: .trailing)
                    .monospacedDigit()
                    .padding(.horizontal, 2)
            }
            if visible.contains("wOBA") { Text(format3(agg.woba))    .frame(width: BattingCareerColumn.woba,    alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("K%")   { Text(formatPct(agg.kPct))  .frame(width: BattingCareerColumn.kPct,    alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("BB%")  { Text(formatPct(agg.bbPct)) .frame(width: BattingCareerColumn.bbPct,   alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("TB")   { Text(formatCount(agg.tb))  .frame(width: BattingCareerColumn.tb,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("GIDP") { Text(formatCount(agg.gidp)).frame(width: BattingCareerColumn.gidp,    alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("HBP")  { Text(formatCount(agg.hbp)) .frame(width: BattingCareerColumn.hbp,     alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SH")   { Text(formatCount(agg.sh))  .frame(width: BattingCareerColumn.sh,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SF")   { Text(formatCount(agg.sf))  .frame(width: BattingCareerColumn.sf,      alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("IBB")  { Text(formatCount(agg.ibb)) .frame(width: BattingCareerColumn.ibb,     alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            // Empty awards cell at the totals row — career totals
            // don't carry per-year award context.
            Color.clear.frame(width: careerAwardsCellWidth)
                .padding(.horizontal, 2)
        }
        .font(.system(size: 9.5, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.trailing, 12)
        .frame(height: 28)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Pitching career table

// Pitching column layout — W-L combined into one cell, no AVG, ERA shown
// to two decimals.
// 34-column Baseball Reference pitching layout. Total intrinsic width
// ~1,096pt; wraps in a horizontal ScrollView.
private enum PitchingCareerColumn {
    // Same frozen-pane layout as the batting career table — see
    // BattingCareerColumn for the width derivation.
    static let year:       CGFloat = 32
    static let age:        CGFloat = 24
    /// Visual gap between right-aligned Age and left-aligned Team.
    static let ageTeamGap: CGFloat = 4
    static let team:       CGFloat = 30
    static let war:        CGFloat = 38
    static let w:          CGFloat = 26
    static let l:          CGFloat = 26
    static let wlPct:      CGFloat = 36
    static let era:        CGFloat = 38
    static let g:          CGFloat = 30
    static let gs:         CGFloat = 30
    static let gf:         CGFloat = 30
    static let cg:         CGFloat = 28
    static let sho:        CGFloat = 30
    static let sv:         CGFloat = 28
    static let ip:         CGFloat = 40
    static let h:          CGFloat = 30
    static let r:          CGFloat = 28
    static let er:         CGFloat = 28
    static let hr:         CGFloat = 28
    static let bb:         CGFloat = 30
    static let ibb:        CGFloat = 30
    static let so:         CGFloat = 32
    static let hbp:        CGFloat = 30
    static let bk:         CGFloat = 26
    static let wp:         CGFloat = 28
    static let bf:         CGFloat = 34
    static let eraPlus:    CGFloat = 36
    static let fip:        CGFloat = 36
    static let whip:       CGFloat = 38
    static let hPer9:      CGFloat = 34
    static let hrPer9:     CGFloat = 34
    static let bbPer9:     CGFloat = 34
    static let soPer9:     CGFloat = 34
    static let soBB:       CGFloat = 36
}

// MARK: - Frozen section (Year, Age, Team)

private struct PitchingCareerFrozenHeader: View {
    @Binding var sort: CareerSort
    /// Widened to fit "All teams" when the player has a traded season (TradedLayout).
    var teamWidth: CGFloat = PitchingCareerColumn.team
    var body: some View {
        HStack(spacing: 0) {
            CareerHeaderCell(label: "Year", width: PitchingCareerColumn.year,
                             alignment: .leading,  sort: $sort)
            CareerHeaderCell(label: "Age",  width: PitchingCareerColumn.age,
                             alignment: .trailing, sort: $sort)
            Color.clear.frame(width: PitchingCareerColumn.ageTeamGap)
            CareerHeaderCell(label: "Team", width: teamWidth,
                             alignment: .leading,  sort: $sort)
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.leading, 12)
        .frame(height: 28)
    }
}

private struct PitchingCareerFrozenSeasonRow: View {
    let season: PitcherCareerSeason
    let birthYear:  Int?
    let birthMonth: Int?
    let birthDay:   Int?
    let alternate:  Bool
    /// Same selection plumbing as the batting variant — Year/Age
    /// keeps its game-logs jump, Team toggles selection.
    let isSelected: Bool
    let tint: Color
    let onTapYearCell: () -> Void
    let onSelectToggle: () -> Void
    /// Widened to fit "All teams" when the player has a traded season (TradedLayout).
    var teamWidth: CGFloat = PitchingCareerColumn.team
    /// A traded season: the row is the season total, labelled "All teams",
    /// and its Team cell expands and collapses its club rows.
    var allTeams: Bool = false
    var expanded: Bool = false
    var clubCount: Int = 0
    var onToggleExpand: () -> Void = {}
    let spoken: SpokenSeason

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(formatYear(season.year))
                    .frame(width: PitchingCareerColumn.year, alignment: .leading)
                    .padding(.horizontal, 2)
                Text(formatAge(seasonYear: season.year,
                               birthYear: birthYear,
                               birthMonth: birthMonth,
                               birthDay: birthDay))
                    .frame(width: PitchingCareerColumn.age, alignment: .trailing)
                    .monospacedDigit()
                    .padding(.horizontal, 2)
            }
            .contentShape(Rectangle())
            .onTapGesture { onTapYearCell() }
            .modifier(SpokenSeasonRow(spoken: spoken))

            Color.clear.frame(width: PitchingCareerColumn.ageTeamGap)
            if allTeams {
                TradedDisclosure(expanded: expanded, clubCount: clubCount, onToggle: onToggleExpand)
                    .frame(width: teamWidth, alignment: .leading)
                    .padding(.horizontal, 2)
            } else {
                Text(displayTeamCode(season.team, season: season.year, league: season.league))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: teamWidth, alignment: .leading)
                    .padding(.horizontal, 2)
                    .contentShape(Rectangle())
                    .onTapGesture { onSelectToggle() }
                    .accessibilityHidden(true)      // read with the year
            }
        }
        .font(.system(size: 11))
        .padding(.leading, 12)
        .frame(maxWidth: .infinity, alignment: .leading)     // the highlight reaches the numbers' side
        .frame(height: 28)
        .background(careerRowBackground(
            isSelected: isSelected, tint: tint, alternate: alternate
        ))
        .animation(.easeInOut(duration: 0.15), value: isSelected)
    }
}

private struct PitchingCareerFrozenTotalsRow: View {
    /// Widened to fit "All teams" when the player has a traded season (TradedLayout).
    var teamWidth: CGFloat = PitchingCareerColumn.team
    var body: some View {
        HStack(spacing: 0) {
            Text("Career").frame(width: PitchingCareerColumn.year, alignment: .leading)
                .padding(.horizontal, 2)
            Color.clear.frame(width: PitchingCareerColumn.age)
                .padding(.horizontal, 2)
            Color.clear.frame(width: PitchingCareerColumn.ageTeamGap)
            Color.clear.frame(width: teamWidth)
                .padding(.horizontal, 2)
        }
        .font(.system(size: 9.5, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.leading, 12)
        .frame(height: 28)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Scrollable section (WAR through SO/BB)

private struct PitchingCareerScrollableHeader: View {
    let visible: Set<String>
    @Binding var sort: CareerSort
    var body: some View {
        HStack(spacing: 0) {
            // Core
            CareerHeaderCell(label: "WAR", width: PitchingCareerColumn.war, alignment: .trailing, sort: $sort)
            // Optional
            if visible.contains("W")     { CareerHeaderCell(label: "W",     width: PitchingCareerColumn.w,       alignment: .trailing, sort: $sort) }
            if visible.contains("L")     { CareerHeaderCell(label: "L",     width: PitchingCareerColumn.l,       alignment: .trailing, sort: $sort) }
            if visible.contains("W-L%")  { CareerHeaderCell(label: "W-L%",  width: PitchingCareerColumn.wlPct,   alignment: .trailing, sort: $sort) }
            if visible.contains("ERA")   { CareerHeaderCell(label: "ERA",   width: PitchingCareerColumn.era,     alignment: .trailing, sort: $sort) }
            // Core
            CareerHeaderCell(label: "G",   width: PitchingCareerColumn.g, alignment: .trailing, sort: $sort)
            // Optional
            if visible.contains("GS")    { CareerHeaderCell(label: "GS",    width: PitchingCareerColumn.gs,      alignment: .trailing, sort: $sort) }
            if visible.contains("GF")    { CareerHeaderCell(label: "GF",    width: PitchingCareerColumn.gf,      alignment: .trailing, sort: $sort) }
            if visible.contains("CG")    { CareerHeaderCell(label: "CG",    width: PitchingCareerColumn.cg,      alignment: .trailing, sort: $sort) }
            if visible.contains("SHO")   { CareerHeaderCell(label: "SHO",   width: PitchingCareerColumn.sho,     alignment: .trailing, sort: $sort) }
            if visible.contains("SV")    { CareerHeaderCell(label: "SV",    width: PitchingCareerColumn.sv,      alignment: .trailing, sort: $sort) }
            if visible.contains("IP")    { CareerHeaderCell(label: "IP",    width: PitchingCareerColumn.ip,      alignment: .trailing, sort: $sort) }
            if visible.contains("H")     { CareerHeaderCell(label: "H",     width: PitchingCareerColumn.h,       alignment: .trailing, sort: $sort) }
            if visible.contains("R")     { CareerHeaderCell(label: "R",     width: PitchingCareerColumn.r,       alignment: .trailing, sort: $sort) }
            if visible.contains("ER")    { CareerHeaderCell(label: "ER",    width: PitchingCareerColumn.er,      alignment: .trailing, sort: $sort) }
            if visible.contains("HR")    { CareerHeaderCell(label: "HR",    width: PitchingCareerColumn.hr,      alignment: .trailing, sort: $sort) }
            if visible.contains("BB")    { CareerHeaderCell(label: "BB",    width: PitchingCareerColumn.bb,      alignment: .trailing, sort: $sort) }
            if visible.contains("IBB")   { CareerHeaderCell(label: "IBB",   width: PitchingCareerColumn.ibb,     alignment: .trailing, sort: $sort) }
            if visible.contains("SO")    { CareerHeaderCell(label: "SO",    width: PitchingCareerColumn.so,      alignment: .trailing, sort: $sort) }
            if visible.contains("HBP")   { CareerHeaderCell(label: "HBP",   width: PitchingCareerColumn.hbp,     alignment: .trailing, sort: $sort) }
            if visible.contains("BK")    { CareerHeaderCell(label: "BK",    width: PitchingCareerColumn.bk,      alignment: .trailing, sort: $sort) }
            if visible.contains("WP")    { CareerHeaderCell(label: "WP",    width: PitchingCareerColumn.wp,      alignment: .trailing, sort: $sort) }
            if visible.contains("BF")    { CareerHeaderCell(label: "BF",    width: PitchingCareerColumn.bf,      alignment: .trailing, sort: $sort) }
            if visible.contains("ERA+")  { CareerHeaderCell(label: "ERA+",  width: PitchingCareerColumn.eraPlus, alignment: .trailing, sort: $sort) }
            if visible.contains("FIP")   { CareerHeaderCell(label: "FIP",   width: PitchingCareerColumn.fip,     alignment: .trailing, sort: $sort) }
            if visible.contains("WHIP")  { CareerHeaderCell(label: "WHIP",  width: PitchingCareerColumn.whip,    alignment: .trailing, sort: $sort) }
            if visible.contains("H/9")   { CareerHeaderCell(label: "H/9",   width: PitchingCareerColumn.hPer9,   alignment: .trailing, sort: $sort) }
            if visible.contains("HR/9")  { CareerHeaderCell(label: "HR/9",  width: PitchingCareerColumn.hrPer9,  alignment: .trailing, sort: $sort) }
            if visible.contains("BB/9")  { CareerHeaderCell(label: "BB/9",  width: PitchingCareerColumn.bbPer9,  alignment: .trailing, sort: $sort) }
            if visible.contains("SO/9")  { CareerHeaderCell(label: "SO/9",  width: PitchingCareerColumn.soPer9,  alignment: .trailing, sort: $sort) }
            if visible.contains("SO/BB") { CareerHeaderCell(label: "SO/BB", width: PitchingCareerColumn.soBB,    alignment: .trailing, sort: $sort) }
            Text("Awards")
                .accessibilityHidden(true)
                .frame(width: careerAwardsCellWidth, alignment: .leading)
                .padding(.horizontal, 2)
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.trailing, 12)
        .frame(height: 28)
    }
}

private struct PitchingCareerScrollableSeasonRow: View {
    let season: PitcherCareerSeason
    let alternate: Bool
    let visible: Set<String>
    let awardYear: PlayerAwardYear?
    let isSelected: Bool
    let tint: Color
    let onSelectToggle: () -> Void
    let onAwardTap: (AwardVotingDestination) -> Void

    var body: some View {
        let l = season.leaders
        HStack(spacing: 0) {
            // Core
            leaderCell(formatWAR(season.WAR), label: "WAR", leaders: l, width: PitchingCareerColumn.war)
            // Optional. Every stat in _LEADER_PITCHING_STATS uses
            // leaderCell. W-L%, H/9, and SO/BB stay as plain Text —
            // they're derived on-device from W/L, H/IP, and SO/BB so
            // the backend has no stored column to aggregate leaders
            // against.
            if visible.contains("W")     { leaderCell(formatCount(season.W),      label: "W",     leaders: l, width: PitchingCareerColumn.w) }
            if visible.contains("L")     { leaderCell(formatCount(season.L),      label: "L",     leaders: l, width: PitchingCareerColumn.l) }
            if visible.contains("W-L%")  {
                Text(formatWinPct(w: season.W, l: season.L))
                    .frame(width: PitchingCareerColumn.wlPct, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            }
            if visible.contains("ERA")   { leaderCell(format2(season.ERA),         label: "ERA",   leaders: l, width: PitchingCareerColumn.era) }
            // Core
            Text(formatCount(season.G)).frame(width: PitchingCareerColumn.g, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            // Optional. formatCountOrZero is preserved on GF/CG/SHO/HBP
            // /BK/WP — modern pitcher rows fetch with null for these
            // when bref didn't carry the column. leaderCell renders
            // whatever string we pass it; it doesn't change the
            // null-to-zero behavior.
            if visible.contains("GS")    { leaderCell(formatCount(season.GS),       label: "GS",    leaders: l, width: PitchingCareerColumn.gs) }
            if visible.contains("GF")    { Text(formatCountOrZero(season.GF)).frame(width: PitchingCareerColumn.gf,  alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("CG")    { leaderCell(formatCountOrZero(season.CG), label: "CG",    leaders: l, width: PitchingCareerColumn.cg) }
            if visible.contains("SHO")   { leaderCell(formatCountOrZero(season.SHO), label: "SHO",  leaders: l, width: PitchingCareerColumn.sho) }
            if visible.contains("SV")    { leaderCell(formatCountOrZero(season.SV),  label: "SV",    leaders: l, width: PitchingCareerColumn.sv) }
            if visible.contains("IP")    { leaderCell(formatIP(season.IP),          label: "IP",    leaders: l, width: PitchingCareerColumn.ip) }
            if visible.contains("H")     { Text(formatCount(season.H)).frame(width: PitchingCareerColumn.h, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("R")     { Text(formatCount(season.R)).frame(width: PitchingCareerColumn.r, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("ER")    { leaderCell(formatCount(season.ER),       label: "ER",    leaders: l, width: PitchingCareerColumn.er) }
            if visible.contains("HR")    { leaderCell(formatCount(season.HR),       label: "HR",    leaders: l, width: PitchingCareerColumn.hr) }
            if visible.contains("BB")    { leaderCell(formatCount(season.BB),       label: "BB",    leaders: l, width: PitchingCareerColumn.bb) }
            if visible.contains("IBB")   { leaderCell(formatCount(season.IBB),      label: "IBB",   leaders: l, width: PitchingCareerColumn.ibb) }
            if visible.contains("SO")    { leaderCell(formatCount(season.SO),       label: "SO",    leaders: l, width: PitchingCareerColumn.so) }
            // A CURRENT season's NULL HBP is unknown (a game balldontlie shipped
            // without it), not the "pybaseball never had the column" 0 — "—".
            if visible.contains("HBP")   { leaderCell((season.year ?? 0) >= UnknownRule.currentSeason ? formatCount(season.HBP) : formatCountOrZero(season.HBP), label: "HBP",  leaders: l, width: PitchingCareerColumn.hbp) }
            if visible.contains("BK")    { leaderCell(formatCountOrZero(season.BK),  label: "BK",    leaders: l, width: PitchingCareerColumn.bk) }
            if visible.contains("WP")    { leaderCell(formatCountOrZero(season.WP),  label: "WP",    leaders: l, width: PitchingCareerColumn.wp) }
            if visible.contains("BF")    { leaderCell(formatCount(season.BFP),      label: "BF",    leaders: l, width: PitchingCareerColumn.bf) }
            if visible.contains("ERA+")  { leaderCell(formatRoundedInt(season.ERA_plus), label: "ERA+", leaders: l, width: PitchingCareerColumn.eraPlus) }
            if visible.contains("FIP")   { leaderCell(format2(season.FIP),          label: "FIP",   leaders: l, width: PitchingCareerColumn.fip) }
            if visible.contains("WHIP")  { leaderCell(format2(season.WHIP),         label: "WHIP",  leaders: l, width: PitchingCareerColumn.whip) }
            // H/9 isn't stored — derive on-device, no leader lookup.
            if visible.contains("H/9")   {
                Text(format1(perNine(season.H, ip: season.IP)))
                    .frame(width: PitchingCareerColumn.hPer9, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            }
            if visible.contains("HR/9")  { leaderCell(format2(season.HR_per9),      label: "HR/9",  leaders: l, width: PitchingCareerColumn.hrPer9) }
            if visible.contains("BB/9")  { leaderCell(format1(season.BB_per9),      label: "BB/9",  leaders: l, width: PitchingCareerColumn.bbPer9) }
            if visible.contains("SO/9")  { leaderCell(format1(season.K_per9),       label: "SO/9",  leaders: l, width: PitchingCareerColumn.soPer9) }
            if visible.contains("SO/BB") {
                Text(format2(soBBRatio(so: season.SO, bb: season.BB)))
                    .frame(width: PitchingCareerColumn.soBB, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            }
            CareerAwardChipsCell(
                year: season.year,
                league: season.league,
                awardYear: awardYear,
                onAwardTap: onAwardTap
            )
        }
        .font(.system(size: 11))
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity)     // the highlight fills the table's width; the numbers stay put
        .frame(height: 28)
        .background(careerRowBackground(
            isSelected: isSelected, tint: tint, alternate: alternate
        ))
        .contentShape(Rectangle())
        .onTapGesture { onSelectToggle() }
        .animation(.easeInOut(duration: 0.15), value: isSelected)
    }
}

private struct PitchingCareerScrollableTotalsRow: View {
    let agg: PitchingCareerAgg
    /// Backend-computed `career_totals`. ERA+ comes from here
    /// rather than the local agg because the correct formula is
    /// ER-weighted (matches bref) — the iOS side doesn't have ER
    /// per season conveniently aggregated and would re-introduce
    /// the IP-weighted overestimate (170 vs 154 for Pedro).
    let totals: PitcherCareerTotals?
    let visible: Set<String>
    var body: some View {
        HStack(spacing: 0) {
            // Core
            Text(formatWAR(agg.war))
                .frame(width: PitchingCareerColumn.war, alignment: .trailing)
                .monospacedDigit().padding(.horizontal, 2)
            // Optional
            if visible.contains("W")     { Text(formatCount(agg.w)).frame(width: PitchingCareerColumn.w, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("L")     { Text(formatCount(agg.l)).frame(width: PitchingCareerColumn.l, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("W-L%")  {
                Text(formatWinPctValue(agg.winPct))
                    .frame(width: PitchingCareerColumn.wlPct, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            }
            if visible.contains("ERA")   { Text(format2(agg.era)).frame(width: PitchingCareerColumn.era, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            // Core
            Text(formatCount(agg.g)).frame(width: PitchingCareerColumn.g, alignment: .trailing).monospacedDigit().padding(.horizontal, 2)
            // Optional
            if visible.contains("GS")    { Text(formatCount(agg.gs)).frame(width: PitchingCareerColumn.gs, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("GF")    { Text(formatCount(agg.gf)).frame(width: PitchingCareerColumn.gf, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("CG")    { Text(formatCount(agg.cg)).frame(width: PitchingCareerColumn.cg, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SHO")   { Text(formatCount(agg.sho)).frame(width: PitchingCareerColumn.sho, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SV")    { Text(formatCount(agg.sv)).frame(width: PitchingCareerColumn.sv, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("IP")    { Text(formatIP(agg.ip)).frame(width: PitchingCareerColumn.ip, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("H")     { Text(formatCount(agg.h)).frame(width: PitchingCareerColumn.h, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("R")     { Text(formatCount(agg.r)).frame(width: PitchingCareerColumn.r, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("ER")    { Text(formatCount(agg.er)).frame(width: PitchingCareerColumn.er, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("HR")    { Text(formatCount(agg.hr)).frame(width: PitchingCareerColumn.hr, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("BB")    { Text(formatCount(agg.bb)).frame(width: PitchingCareerColumn.bb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("IBB")   { Text(formatCount(agg.ibb)).frame(width: PitchingCareerColumn.ibb, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SO")    { Text(formatCount(agg.so)).frame(width: PitchingCareerColumn.so, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("HBP")   { Text(formatCount(agg.hbp)).frame(width: PitchingCareerColumn.hbp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("BK")    { Text(formatCount(agg.bk)).frame(width: PitchingCareerColumn.bk, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("WP")    { Text(formatCount(agg.wp)).frame(width: PitchingCareerColumn.wp, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("BF")    { Text(formatCount(agg.bf)).frame(width: PitchingCareerColumn.bf, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            // ERA+ and FIP both come off the backend's career_totals.
            // ERA+ is ER-weighted; FIP is IP-weighted (which folds
            // in a per-era IP-weighted FIP constant by construction).
            if visible.contains("ERA+")  {
                Text(formatRoundedInt(totals?.ERA_plus))
                    .frame(width: PitchingCareerColumn.eraPlus, alignment: .trailing)
                    .monospacedDigit().padding(.horizontal, 2)
            }
            if visible.contains("FIP")   {
                Text(format2(totals?.FIP))
                    .frame(width: PitchingCareerColumn.fip, alignment: .trailing)
                    .monospacedDigit().padding(.horizontal, 2)
            }
            if visible.contains("WHIP")  { Text(format2(agg.whip)).frame(width: PitchingCareerColumn.whip, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("H/9")   { Text(format1(agg.hPer9)).frame(width: PitchingCareerColumn.hPer9, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("HR/9")  { Text(format2(agg.hrPer9)).frame(width: PitchingCareerColumn.hrPer9, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("BB/9")  { Text(format1(agg.careerBB9)).frame(width: PitchingCareerColumn.bbPer9, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SO/9")  { Text(format1(agg.kPer9)).frame(width: PitchingCareerColumn.soPer9, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            if visible.contains("SO/BB") { Text(format2(agg.soBB)).frame(width: PitchingCareerColumn.soBB, alignment: .trailing).monospacedDigit().padding(.horizontal, 2) }
            Color.clear.frame(width: careerAwardsCellWidth)
                .padding(.horizontal, 2)
        }
        .font(.system(size: 9.5, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.trailing, 12)
        .frame(height: 28)
        .background(Color(.systemGray5).opacity(0.7))
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Traded seasons (club rows)

/// Layout for a traded season in the career tables: the season row reads
/// "All teams" behind a disclosure chevron, collapsed by default; expanded,
/// each club follows as a smaller, indented row in both panes.
enum TradedLayout {
    static let allTeamsLabel = "All teams"
    /// The table's fixed 11pt type (it doesn't follow Dynamic Type).
    static let rowFont = UIFont.systemFont(ofSize: 11)
    /// The disclosure chevron ahead of the label: its glyph size, the slot it
    /// rotates in, and the gap before the label.
    static let chevronSize: CGFloat = 8
    static let chevronWidth: CGFloat = 9
    static let chevronGap: CGFloat = 2
    /// Chevron plus "All teams" measured in that type — the Team column's width
    /// for a player with a traded season (30pt fits a three-letter code, not this).
    static let allTeamsWidth: CGFloat = chevronWidth + chevronGap + ceil((allTeamsLabel as NSString)
        .size(withAttributes: [.font: rowFont]).width)
    /// The Team column's width: measured, never narrower than the code column.
    static func teamWidth(base: CGFloat, traded: Bool) -> CGFloat {
        traded ? max(base, allTeamsWidth) : base
    }
    /// Club rows are shorter than season rows, in both panes alike.
    static let clubRowHeight: CGFloat = 24
    /// Clubs sit under the label, a step in from it (past the chevron).
    static let clubIndent: CGFloat = chevronWidth + chevronGap + 4
}

/// The Team cell of a traded season: a chevron and "All teams", and its own
/// tap target. A season row already has two — Year/Age opens that season's
/// game logs, every other cell toggles the season's selection — so on a
/// traded row this cell expands instead of selecting; the stat cells still
/// select.
///
/// SwiftUI has no expanded-state accessibility API in this SDK (UIKit's
/// `accessibilityExpandedStatus` has no SwiftUI counterpart), so VoiceOver
/// hears the state as the value: "All teams, 2 clubs, Collapsed, Button".
private struct TradedDisclosure: View {
    let expanded: Bool
    let clubCount: Int
    let onToggle: () -> Void
    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: TradedLayout.chevronGap) {
                Image(systemName: "chevron.right")
                    .font(.system(size: TradedLayout.chevronSize, weight: .bold))
                    .foregroundStyle(.tint)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: TradedLayout.chevronWidth)
                Text(TradedLayout.allTeamsLabel)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("All teams, \(clubCount) clubs")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityHint(expanded ? "Hides each club's line." : "Shows each club's line.")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("tradedDisclosure")
    }
}

/// A club's Year/Age/Team cells: Year and Age blank, the club's code
/// indented in secondary type.
private struct CareerFrozenClubRow: View {
    let team: String
    let year: Int
    let teamWidth: CGFloat
    let cells: [StatCell]
    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: BattingCareerColumn.year).padding(.horizontal, 2)
            Color.clear.frame(width: BattingCareerColumn.age).padding(.horizontal, 2)
            Color.clear.frame(width: BattingCareerColumn.ageTeamGap)
            Text(displayTeamCode(team, season: year))
                .lineLimit(1)
                .padding(.leading, TradedLayout.clubIndent)
                .frame(width: teamWidth, alignment: .leading)
                .padding(.horizontal, 2)
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .padding(.leading, 12)
        .frame(height: TradedLayout.clubRowHeight)
        .spokenRow("\(String(year)), \(SpokenStats.club(team))", SpokenStats.line(cells))
    }
}

/// One stat cell of a club row — the season row's frame, without the
/// leader tint (league leaders are a season-total fact).
private func clubCell(_ value: String, _ width: CGFloat) -> some View {
    Text(value)
        .monospacedDigit()
        .frame(width: width, alignment: .trailing)
        .padding(.horizontal, 2)
}

private struct BattingCareerScrollableClubRow: View {
    let club: ClubLine
    let visible: Set<String>
    var body: some View {
        let c = club
        HStack(spacing: 0) {
            clubCell("—", BattingCareerColumn.war)                       // WAR: per season only
            clubCell("—", BattingCareerColumn.owar)                      // so are its parts
            clubCell("—", BattingCareerColumn.dwar)
            clubCell(formatCount(c.int("G")),  BattingCareerColumn.g)
            clubCell(formatCount(c.int("PA")), BattingCareerColumn.pa)
            clubCell(formatCount(c.int("AB")), BattingCareerColumn.ab)
            if visible.contains("R")    { clubCell(formatCount(c.int("R")),       BattingCareerColumn.r) }
            if visible.contains("H")    { clubCell(formatCount(c.int("H")),       BattingCareerColumn.h) }
            if visible.contains("2B")   { clubCell(formatCount(c.int("doubles")), BattingCareerColumn.doubles) }
            if visible.contains("3B")   { clubCell(formatCount(c.int("triples")), BattingCareerColumn.triples) }
            if visible.contains("HR")   { clubCell(formatCount(c.int("HR")),      BattingCareerColumn.hr) }
            if visible.contains("RBI")  { clubCell(formatCount(c.int("RBI")),     BattingCareerColumn.rbi) }
            if visible.contains("SB")   { clubCell(formatCount(c.int("SB")),      BattingCareerColumn.sb) }
            if visible.contains("CS")   { clubCell(formatCount(c.int("CS")),      BattingCareerColumn.cs) }
            if visible.contains("BB")   { clubCell(formatCount(c.int("BB")),      BattingCareerColumn.bb) }
            if visible.contains("SO")   { clubCell(formatCount(c.int("SO")),      BattingCareerColumn.so) }
            if visible.contains("AVG")  { clubCell(format3(c.avg),  BattingCareerColumn.ba) }
            if visible.contains("OBP")  { clubCell(format3(c.obp),  BattingCareerColumn.obp) }
            if visible.contains("SLG")  { clubCell(format3(c.slg),  BattingCareerColumn.slg) }
            if visible.contains("OPS")  { clubCell(format3(c.ops),  BattingCareerColumn.ops) }
            if visible.contains("OPS+") { clubCell("—",             BattingCareerColumn.opsPlus) }  // per season only
            if visible.contains("wOBA") { clubCell(format3(c.woba), BattingCareerColumn.woba) }
            if visible.contains("K%")   { clubCell(formatPct(c.kPct),  BattingCareerColumn.kPct) }
            if visible.contains("BB%")  { clubCell(formatPct(c.bbPct), BattingCareerColumn.bbPct) }
            if visible.contains("TB")   { clubCell(formatCount(c.tb),           BattingCareerColumn.tb) }
            if visible.contains("GIDP") { clubCell(formatCount(c.int("GIDP")),  BattingCareerColumn.gidp) }
            if visible.contains("HBP")  { clubCell(formatCount(c.int("HBP")),   BattingCareerColumn.hbp) }
            if visible.contains("SH")   { clubCell(formatCount(c.int("SH")),    BattingCareerColumn.sh) }
            if visible.contains("SF")   { clubCell(formatCount(c.int("SF")),    BattingCareerColumn.sf) }
            if visible.contains("IBB")  { clubCell(formatCount(c.int("IBB")),   BattingCareerColumn.ibb) }
            Color.clear.frame(width: careerAwardsCellWidth)
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .padding(.trailing, 12)
        .frame(height: TradedLayout.clubRowHeight)
    }
}

private struct PitchingCareerScrollableClubRow: View {
    let club: ClubLine
    let visible: Set<String>
    var body: some View {
        let c = club
        HStack(spacing: 0) {
            clubCell("—", PitchingCareerColumn.war)                      // WAR: per season only
            if visible.contains("W")     { clubCell(formatCount(c.int("W")), PitchingCareerColumn.w) }
            if visible.contains("L")     { clubCell(formatCount(c.int("L")), PitchingCareerColumn.l) }
            if visible.contains("W-L%")  { clubCell(formatWinPctValue(c.winPct), PitchingCareerColumn.wlPct) }
            if visible.contains("ERA")   { clubCell(format2(c.era), PitchingCareerColumn.era) }
            clubCell(formatCount(c.int("G")), PitchingCareerColumn.g)
            if visible.contains("GS")    { clubCell(formatCount(c.int("GS")),  PitchingCareerColumn.gs) }
            if visible.contains("GF")    { clubCell(formatCount(c.int("GF")),  PitchingCareerColumn.gf) }
            if visible.contains("CG")    { clubCell(formatCount(c.int("CG")),  PitchingCareerColumn.cg) }
            if visible.contains("SHO")   { clubCell(formatCount(c.int("SHO")), PitchingCareerColumn.sho) }
            if visible.contains("SV")    { clubCell(formatCount(c.int("SV")),  PitchingCareerColumn.sv) }
            if visible.contains("IP")    { clubCell(formatIP(c.double("IP")),  PitchingCareerColumn.ip) }
            if visible.contains("H")     { clubCell(formatCount(c.int("H")),   PitchingCareerColumn.h) }
            if visible.contains("R")     { clubCell(formatCount(c.int("R")),   PitchingCareerColumn.r) }
            if visible.contains("ER")    { clubCell(formatCount(c.int("ER")),  PitchingCareerColumn.er) }
            if visible.contains("HR")    { clubCell(formatCount(c.int("HR")),  PitchingCareerColumn.hr) }
            if visible.contains("BB")    { clubCell(formatCount(c.int("BB")),  PitchingCareerColumn.bb) }
            if visible.contains("IBB")   { clubCell(formatCount(c.int("IBB")), PitchingCareerColumn.ibb) }
            if visible.contains("SO")    { clubCell(formatCount(c.int("SO")),  PitchingCareerColumn.so) }
            if visible.contains("HBP")   { clubCell(formatCount(c.int("HBP")), PitchingCareerColumn.hbp) }
            if visible.contains("BK")    { clubCell(formatCount(c.int("BK")),  PitchingCareerColumn.bk) }
            if visible.contains("WP")    { clubCell(formatCount(c.int("WP")),  PitchingCareerColumn.wp) }
            if visible.contains("BF")    { clubCell(formatCount(c.int("BFP")), PitchingCareerColumn.bf) }
            if visible.contains("ERA+")  { clubCell("—", PitchingCareerColumn.eraPlus) }  // per season only
            if visible.contains("FIP")   { clubCell(format2(c.fip),    PitchingCareerColumn.fip) }
            if visible.contains("WHIP")  { clubCell(format2(c.whip),   PitchingCareerColumn.whip) }
            if visible.contains("H/9")   { clubCell(format1(c.hPer9),  PitchingCareerColumn.hPer9) }
            if visible.contains("HR/9")  { clubCell(format2(c.hrPer9), PitchingCareerColumn.hrPer9) }
            if visible.contains("BB/9")  { clubCell(format1(c.bbPer9), PitchingCareerColumn.bbPer9) }
            if visible.contains("SO/9")  { clubCell(format1(c.soPer9), PitchingCareerColumn.soPer9) }
            if visible.contains("SO/BB") { clubCell(format2(c.soBB),   PitchingCareerColumn.soBB) }
            Color.clear.frame(width: careerAwardsCellWidth)
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .padding(.trailing, 12)
        .frame(height: TradedLayout.clubRowHeight)
    }
}

// MARK: - Career cells for the large-text tables

/// One stat list per kind of row, the regular tables' columns in their order
/// with their formatting. `optional` columns show only when chosen.
private func shownCells(_ all: [(stat: String, value: String, optional: Bool)], _ visible: Set<String>) -> [(stat: String, value: String)] {
    all.filter { !$0.optional || visible.contains($0.stat) }.map { ($0.stat, $0.value) }
}

private func battingCells(_ season: CareerSeason, visible: Set<String>) -> [(stat: String, value: String)] {
    return shownCells([
        ("WAR", formatWAR(season.WAR), false),
        ("oWAR", formatWAR(season.oWAR), false),
        ("dWAR", formatWAR(season.dWAR), false),
        ("G", formatCount(season.G), false),
        ("PA", formatCount(season.PA), false),
        ("AB", formatCount(season.AB), false),
        ("R", formatCount(season.R), true),
        ("H", formatCount(season.H), true),
        ("2B", formatCount(season.doubles), true),
        ("3B", formatCount(season.triples), true),
        ("HR", formatCount(season.HR), true),
        ("RBI", formatCount(season.RBI), true),
        ("SB", formatCount(season.SB), true),
        ("CS", formatCount(season.CS), true),
        ("BB", formatCount(season.BB), true),
        ("SO", formatCount(season.SO), true),
        ("AVG", format3(season.BA), true),
        ("OBP", format3(season.OBP), true),
        ("SLG", format3(season.SLG), true),
        ("OPS", format3(season.OPS), true),
        ("OPS+", formatRoundedInt(season.OPS_plus), true),
        ("wOBA", format3(season.wOBA), true),
        ("K%", formatPct(season.K_pct), true),
        ("BB%", formatPct(season.BB_pct), true),
        ("TB", formatCount(seasonTB(season)), true),
        ("GIDP", formatCount(season.GIDP), true),
        ("HBP", formatCount(season.HBP), true),
        ("SH", formatCount(season.SH), true),
        ("SF", formatCount(season.SF), true),
        ("IBB", formatCount(season.IBB), true),
    ], visible)
}

private func battingCells(_ agg: BattingCareerAgg, _ totals: CareerTotals?, visible: Set<String>) -> [(stat: String, value: String)] {
    return shownCells([
        ("WAR", formatWAR(agg.war), false),
        ("oWAR", formatWAR(agg.owar), false),
        ("dWAR", formatWAR(agg.dwar), false),
        ("G", formatCount(agg.g), false),
        ("PA", formatCount(agg.pa), false),
        ("AB", formatCount(agg.ab), false),
        ("R", formatCount(agg.r), true),
        ("H", formatCount(agg.h), true),
        ("2B", formatCount(agg.dbl), true),
        ("3B", formatCount(agg.trp), true),
        ("HR", formatCount(agg.hr), true),
        ("RBI", formatCount(agg.rbi), true),
        ("SB", formatCount(agg.sb), true),
        ("CS", formatCount(agg.cs), true),
        ("BB", formatCount(agg.bb), true),
        ("SO", formatCount(agg.so), true),
        ("AVG", format3(agg.avg), true),
        ("OBP", format3(agg.obp), true),
        ("SLG", format3(agg.slg), true),
        ("OPS", format3(agg.ops), true),
        ("OPS+", formatRoundedInt(totals?.OPS_plus), true),
        ("wOBA", format3(agg.woba), true),
        ("K%", formatPct(agg.kPct), true),
        ("BB%", formatPct(agg.bbPct), true),
        ("TB", formatCount(agg.tb), true),
        ("GIDP", formatCount(agg.gidp), true),
        ("HBP", formatCount(agg.hbp), true),
        ("SH", formatCount(agg.sh), true),
        ("SF", formatCount(agg.sf), true),
        ("IBB", formatCount(agg.ibb), true),
    ], visible)
}

private func battingCells(_ c: ClubLine, visible: Set<String>) -> [(stat: String, value: String)] {
    return shownCells([
        ("WAR", "—", false),
        ("oWAR", "—", false),
        ("dWAR", "—", false),
        ("G", formatCount(c.int("G")), false),
        ("PA", formatCount(c.int("PA")), false),
        ("AB", formatCount(c.int("AB")), false),
        ("R", formatCount(c.int("R")), true),
        ("H", formatCount(c.int("H")), true),
        ("2B", formatCount(c.int("doubles")), true),
        ("3B", formatCount(c.int("triples")), true),
        ("HR", formatCount(c.int("HR")), true),
        ("RBI", formatCount(c.int("RBI")), true),
        ("SB", formatCount(c.int("SB")), true),
        ("CS", formatCount(c.int("CS")), true),
        ("BB", formatCount(c.int("BB")), true),
        ("SO", formatCount(c.int("SO")), true),
        ("AVG", format3(c.avg), true),
        ("OBP", format3(c.obp), true),
        ("SLG", format3(c.slg), true),
        ("OPS", format3(c.ops), true),
        ("OPS+", "—", true),
        ("wOBA", format3(c.woba), true),
        ("K%", formatPct(c.kPct), true),
        ("BB%", formatPct(c.bbPct), true),
        ("TB", formatCount(c.tb), true),
        ("GIDP", formatCount(c.int("GIDP")), true),
        ("HBP", formatCount(c.int("HBP")), true),
        ("SH", formatCount(c.int("SH")), true),
        ("SF", formatCount(c.int("SF")), true),
        ("IBB", formatCount(c.int("IBB")), true),
    ], visible)
}

/// The columns alone, for the sort menu.
private func battingStats(visible: Set<String>) -> [String] {
    shownCells([("WAR", "", false), ("oWAR", "", false), ("dWAR", "", false), ("G", "", false), ("PA", "", false), ("AB", "", false), ("R", "", true), ("H", "", true), ("2B", "", true), ("3B", "", true), ("HR", "", true), ("RBI", "", true), ("SB", "", true), ("CS", "", true), ("BB", "", true), ("SO", "", true), ("AVG", "", true), ("OBP", "", true), ("SLG", "", true), ("OPS", "", true), ("OPS+", "", true), ("wOBA", "", true), ("K%", "", true), ("BB%", "", true), ("TB", "", true), ("GIDP", "", true), ("HBP", "", true), ("SH", "", true), ("SF", "", true), ("IBB", "", true)], visible).map(\.stat)
}

private func pitchingCells(_ season: PitcherCareerSeason, visible: Set<String>) -> [(stat: String, value: String)] {
    return shownCells([
        ("WAR", formatWAR(season.WAR), false),
        ("W", formatCount(season.W), true),
        ("L", formatCount(season.L), true),
        ("W-L%", formatWinPct(w: season.W, l: season.L), true),
        ("ERA", format2(season.ERA), true),
        ("G", formatCount(season.G), false),
        ("GS", formatCount(season.GS), true),
        ("GF", formatCountOrZero(season.GF), true),
        ("CG", formatCountOrZero(season.CG), true),
        ("SHO", formatCountOrZero(season.SHO), true),
        ("SV", formatCountOrZero(season.SV), true),
        ("IP", formatIP(season.IP), true),
        ("H", formatCount(season.H), true),
        ("R", formatCount(season.R), true),
        ("ER", formatCount(season.ER), true),
        ("HR", formatCount(season.HR), true),
        ("BB", formatCount(season.BB), true),
        ("IBB", formatCount(season.IBB), true),
        ("SO", formatCount(season.SO), true),
        ("HBP", (season.year ?? 0) >= UnknownRule.currentSeason ? formatCount(season.HBP) : formatCountOrZero(season.HBP), true),
        ("BK", formatCountOrZero(season.BK), true),
        ("WP", formatCountOrZero(season.WP), true),
        ("BF", formatCount(season.BFP), true),
        ("ERA+", formatRoundedInt(season.ERA_plus), true),
        ("FIP", format2(season.FIP), true),
        ("WHIP", format2(season.WHIP), true),
        ("H/9", format1(perNine(season.H, ip: season.IP)), true),
        ("HR/9", format2(season.HR_per9), true),
        ("BB/9", format1(season.BB_per9), true),
        ("SO/9", format1(season.K_per9), true),
        ("SO/BB", format2(soBBRatio(so: season.SO, bb: season.BB)), true),
    ], visible)
}

private func pitchingCells(_ agg: PitchingCareerAgg, _ totals: PitcherCareerTotals?, visible: Set<String>) -> [(stat: String, value: String)] {
    return shownCells([
        ("WAR", formatWAR(agg.war), false),
        ("W", formatCount(agg.w), true),
        ("L", formatCount(agg.l), true),
        ("W-L%", formatWinPctValue(agg.winPct), true),
        ("ERA", format2(agg.era), true),
        ("G", formatCount(agg.g), false),
        ("GS", formatCount(agg.gs), true),
        ("GF", formatCount(agg.gf), true),
        ("CG", formatCount(agg.cg), true),
        ("SHO", formatCount(agg.sho), true),
        ("SV", formatCount(agg.sv), true),
        ("IP", formatIP(agg.ip), true),
        ("H", formatCount(agg.h), true),
        ("R", formatCount(agg.r), true),
        ("ER", formatCount(agg.er), true),
        ("HR", formatCount(agg.hr), true),
        ("BB", formatCount(agg.bb), true),
        ("IBB", formatCount(agg.ibb), true),
        ("SO", formatCount(agg.so), true),
        ("HBP", formatCount(agg.hbp), true),
        ("BK", formatCount(agg.bk), true),
        ("WP", formatCount(agg.wp), true),
        ("BF", formatCount(agg.bf), true),
        ("ERA+", formatRoundedInt(totals?.ERA_plus), true),
        ("FIP", format2(totals?.FIP), true),
        ("WHIP", format2(agg.whip), true),
        ("H/9", format1(agg.hPer9), true),
        ("HR/9", format2(agg.hrPer9), true),
        ("BB/9", format1(agg.careerBB9), true),
        ("SO/9", format1(agg.kPer9), true),
        ("SO/BB", format2(agg.soBB), true),
    ], visible)
}

private func pitchingCells(_ c: ClubLine, visible: Set<String>) -> [(stat: String, value: String)] {
    return shownCells([
        ("WAR", "—", false),
        ("W", formatCount(c.int("W")), true),
        ("L", formatCount(c.int("L")), true),
        ("W-L%", formatWinPctValue(c.winPct), true),
        ("ERA", format2(c.era), true),
        ("G", formatCount(c.int("G")), false),
        ("GS", formatCount(c.int("GS")), true),
        ("GF", formatCount(c.int("GF")), true),
        ("CG", formatCount(c.int("CG")), true),
        ("SHO", formatCount(c.int("SHO")), true),
        ("SV", formatCount(c.int("SV")), true),
        ("IP", formatIP(c.double("IP")), true),
        ("H", formatCount(c.int("H")), true),
        ("R", formatCount(c.int("R")), true),
        ("ER", formatCount(c.int("ER")), true),
        ("HR", formatCount(c.int("HR")), true),
        ("BB", formatCount(c.int("BB")), true),
        ("IBB", formatCount(c.int("IBB")), true),
        ("SO", formatCount(c.int("SO")), true),
        ("HBP", formatCount(c.int("HBP")), true),
        ("BK", formatCount(c.int("BK")), true),
        ("WP", formatCount(c.int("WP")), true),
        ("BF", formatCount(c.int("BFP")), true),
        ("ERA+", "—", true),
        ("FIP", format2(c.fip), true),
        ("WHIP", format2(c.whip), true),
        ("H/9", format1(c.hPer9), true),
        ("HR/9", format2(c.hrPer9), true),
        ("BB/9", format1(c.bbPer9), true),
        ("SO/9", format1(c.soPer9), true),
        ("SO/BB", format2(c.soBB), true),
    ], visible)
}

/// The columns alone, for the sort menu.
private func pitchingStats(visible: Set<String>) -> [String] {
    shownCells([("WAR", "", false), ("W", "", true), ("L", "", true), ("W-L%", "", true), ("ERA", "", true), ("G", "", false), ("GS", "", true), ("GF", "", true), ("CG", "", true), ("SHO", "", true), ("SV", "", true), ("IP", "", true), ("H", "", true), ("R", "", true), ("ER", "", true), ("HR", "", true), ("BB", "", true), ("IBB", "", true), ("SO", "", true), ("HBP", "", true), ("BK", "", true), ("WP", "", true), ("BF", "", true), ("ERA+", "", true), ("FIP", "", true), ("WHIP", "", true), ("H/9", "", true), ("HR/9", "", true), ("BB/9", "", true), ("SO/9", "", true), ("SO/BB", "", true)], visible).map(\.stat)
}

// MARK: - Career-table sort

/// Active sort for a career stat table — column key + direction.
/// `key` is the user-facing column label so the header cell only has
/// to know its own label to render the active-state indicator. The
/// comparator function below maps each label to a concrete extractor
/// over `CareerSeason` / `PitcherCareerSeason`.
struct CareerSort: Equatable {
    var key: String
    var direction: Direction
    enum Direction { case ascending, descending }
}

/// Nil-last comparator over any Comparable optional. Always returns
/// `false` for equal pairs so the caller's stable-sort fallback
/// behavior (here: tie-break by year via SwiftUI's `.sorted` not
/// being guaranteed stable, but acceptable for a UI sort) is well-
/// defined.
private func cmpOpt<T: Comparable>(_ a: T?, _ b: T?, asc: Bool) -> Bool {
    switch (a, b) {
    case (nil, nil):    return false
    case (nil, _):      return false  // nil sinks to the bottom
    case (_, nil):      return true
    case let (x?, y?):  return asc ? x < y : x > y
    }
}

private func sortBatting(_ seasons: [CareerSeason], by s: CareerSort) -> [CareerSeason] {
    let asc = s.direction == .ascending
    return seasons.sorted { a, b in
        switch s.key {
        case "Year": return cmpOpt(a.year,    b.year,    asc: asc)
        case "Age":  return cmpOpt(a.year,    b.year,    asc: asc)  // age is monotonic with year
        case "Team": return cmpOpt(a.team,    b.team,    asc: asc)
        case "WAR":  return cmpOpt(a.WAR,     b.WAR,     asc: asc)
        case "oWAR": return cmpOpt(a.oWAR,    b.oWAR,    asc: asc)
        case "dWAR": return cmpOpt(a.dWAR,    b.dWAR,    asc: asc)
        case "G":    return cmpOpt(a.G,       b.G,       asc: asc)
        case "PA":   return cmpOpt(a.PA,      b.PA,      asc: asc)
        case "AB":   return cmpOpt(a.AB,      b.AB,      asc: asc)
        case "R":    return cmpOpt(a.R,       b.R,       asc: asc)
        case "H":    return cmpOpt(a.H,       b.H,       asc: asc)
        case "2B":   return cmpOpt(a.doubles, b.doubles, asc: asc)
        case "3B":   return cmpOpt(a.triples, b.triples, asc: asc)
        case "HR":   return cmpOpt(a.HR,      b.HR,      asc: asc)
        case "RBI":  return cmpOpt(a.RBI,     b.RBI,     asc: asc)
        case "SB":   return cmpOpt(a.SB,      b.SB,      asc: asc)
        case "CS":   return cmpOpt(a.CS,      b.CS,      asc: asc)
        case "BB":   return cmpOpt(a.BB,      b.BB,      asc: asc)
        case "SO":   return cmpOpt(a.SO,      b.SO,      asc: asc)
        case "AVG":  return cmpOpt(a.BA,      b.BA,      asc: asc)
        case "OBP":  return cmpOpt(a.OBP,     b.OBP,     asc: asc)
        case "SLG":  return cmpOpt(a.SLG,     b.SLG,     asc: asc)
        case "OPS":  return cmpOpt(a.OPS,     b.OPS,     asc: asc)
        case "OPS+": return cmpOpt(a.OPS_plus, b.OPS_plus, asc: asc)
        case "wOBA": return cmpOpt(a.wOBA,     b.wOBA,     asc: asc)
        case "K%":   return cmpOpt(a.K_pct,    b.K_pct,    asc: asc)
        case "BB%":  return cmpOpt(a.BB_pct,   b.BB_pct,   asc: asc)
        case "TB":   return cmpOpt(seasonTB(a), seasonTB(b), asc: asc)
        case "GIDP": return cmpOpt(a.GIDP,    b.GIDP,    asc: asc)
        case "HBP":  return cmpOpt(a.HBP,     b.HBP,     asc: asc)
        case "SH":   return cmpOpt(a.SH,      b.SH,      asc: asc)
        case "SF":   return cmpOpt(a.SF,      b.SF,      asc: asc)
        case "IBB":  return cmpOpt(a.IBB,     b.IBB,     asc: asc)
        default:     return cmpOpt(a.year,    b.year,    asc: asc)
        }
    }
}

private func sortPitching(_ seasons: [PitcherCareerSeason], by s: CareerSort) -> [PitcherCareerSeason] {
    let asc = s.direction == .ascending
    return seasons.sorted { a, b in
        switch s.key {
        case "Year":  return cmpOpt(a.year,    b.year,    asc: asc)
        case "Age":   return cmpOpt(a.year,    b.year,    asc: asc)
        case "Team":  return cmpOpt(a.team,    b.team,    asc: asc)
        case "WAR":   return cmpOpt(a.WAR,     b.WAR,     asc: asc)
        case "W":     return cmpOpt(a.W,       b.W,       asc: asc)
        case "L":     return cmpOpt(a.L,       b.L,       asc: asc)
        case "W-L%":  return cmpOpt(winPctValue(w: a.W, l: a.L),
                                    winPctValue(w: b.W, l: b.L), asc: asc)
        case "ERA":   return cmpOpt(a.ERA,     b.ERA,     asc: asc)
        case "G":     return cmpOpt(a.G,       b.G,       asc: asc)
        case "GS":    return cmpOpt(a.GS,      b.GS,      asc: asc)
        case "GF":    return cmpOpt(a.GF,      b.GF,      asc: asc)
        case "CG":    return cmpOpt(a.CG,      b.CG,      asc: asc)
        case "SHO":   return cmpOpt(a.SHO,     b.SHO,     asc: asc)
        case "SV":    return cmpOpt(a.SV,      b.SV,      asc: asc)
        case "IP":    return cmpOpt(a.IP,      b.IP,      asc: asc)
        case "H":     return cmpOpt(a.H,       b.H,       asc: asc)
        case "R":     return cmpOpt(a.R,       b.R,       asc: asc)
        case "ER":    return cmpOpt(a.ER,      b.ER,      asc: asc)
        case "HR":    return cmpOpt(a.HR,      b.HR,      asc: asc)
        case "BB":    return cmpOpt(a.BB,      b.BB,      asc: asc)
        case "IBB":   return cmpOpt(a.IBB,     b.IBB,     asc: asc)
        case "SO":    return cmpOpt(a.SO,      b.SO,      asc: asc)
        case "HBP":   return cmpOpt(a.HBP,     b.HBP,     asc: asc)
        case "BK":    return cmpOpt(a.BK,      b.BK,      asc: asc)
        case "WP":    return cmpOpt(a.WP,      b.WP,      asc: asc)
        case "BF":    return cmpOpt(a.BFP,     b.BFP,     asc: asc)
        case "ERA+":  return cmpOpt(a.ERA_plus, b.ERA_plus, asc: asc)
        case "FIP":   return cmpOpt(a.FIP,     b.FIP,     asc: asc)
        case "WHIP":  return cmpOpt(a.WHIP,    b.WHIP,    asc: asc)
        case "H/9":   return cmpOpt(perNine(a.H, ip: a.IP),
                                    perNine(b.H, ip: b.IP), asc: asc)
        case "HR/9":  return cmpOpt(a.HR_per9, b.HR_per9, asc: asc)
        case "BB/9":  return cmpOpt(a.BB_per9, b.BB_per9, asc: asc)
        case "SO/9":  return cmpOpt(a.K_per9,  b.K_per9,  asc: asc)
        case "SO/BB": return cmpOpt(soBBRatio(so: a.SO, bb: a.BB),
                                    soBBRatio(so: b.SO, bb: b.BB), asc: asc)
        default:      return cmpOpt(a.year,    b.year,    asc: asc)
        }
    }
}

/// Win% for sorting — copied from formatWinPct's logic but returns the
/// numeric value instead of formatted text. nil when the denominator
/// is zero so the comparator can sink no-decision rows to the bottom.
private func winPctValue(w: Int?, l: Int?) -> Double? {
    let wins = w ?? 0
    let losses = l ?? 0
    let total = wins + losses
    guard total > 0 else { return nil }
    return Double(wins) / Double(total)
}

/// Shared background for every career-table season row. Selected
/// rows get a tinted wash; everything else is transparent — the
/// hairline dividers between rows carry the separation (no zebra
/// striping, matching the app-wide list treatment). Pulled out so
/// the batting + pitching, frozen + scrollable variants all render
/// identical backgrounds for the same state. `alternate` is kept in
/// the signature so the call sites stay stable.
@ViewBuilder
private func careerRowBackground(
    isSelected: Bool,
    tint: Color,
    alternate: Bool,
) -> some View {
    if isSelected {
        tint.opacity(0.15)
    } else {
        Color.clear
    }
}

// MARK: - Multi-year selection summary sheet

/// The picked seasons as runs: "2021, 2024" or "2015–2018, 2021", never a range
/// that takes in a season nobody picked.
enum SeasonRuns {
    static func text(_ years: Set<Int>) -> String {
        var runs: [ClosedRange<Int>] = []
        for year in years.sorted() {
            if let last = runs.last, last.upperBound == year - 1 {
                runs[runs.count - 1] = last.lowerBound...year
            } else {
                runs.append(year...year)
            }
        }
        return runs.map { $0.count == 1 ? String($0.lowerBound) : "\($0.lowerBound)–\($0.upperBound)" }
            .joined(separator: ", ")
    }
}

/// Sheet presented when the user taps Totals on the floating
/// selection bar. Single-line title pairs the year range (bold) with
/// a secondary season count; horizontal ScrollView holds uppercase
/// column headers above the aggregate values. Dismissal (drag-down
/// or in-sheet X) only closes the sheet — the parent keeps
/// `selectedSeasons` populated.
private struct MultiYearSummarySheet: View {
    let showingBatting:  Bool
    let battingSeasons:  [CareerSeason]
    let pitchingSeasons: [PitcherCareerSeason]
    let selectedYears:   Set<Int>
    let tint: Color

    @Environment(\.dismiss) private var dismiss

    // Row-height constants used by both the frozen label column on
    // the left and the scrollable stats grid on the right — same
    // numbers in both places so the three data rows line up across
    // the divider boundary.
    private let headerRowHeight: CGFloat = 22
    private let dividerSlotHeight: CGFloat = 9
    private let dataRowHeight: CGFloat = 28
    // Fixed cell width used by header + all three data rows. Using
    // a *fixed* width (not `minWidth`) is the alignment-critical
    // bit: `minWidth` lets per-row content widen its own cell ("1,234"
    // is wider than "82.3"), which drifts every column to its right
    // out of vertical alignment with the other rows. A fixed width
    // pins all rows to the same column rhythm regardless of content.
    // 56pt comfortably fits "1.000", "10,000", "162.0", "—" at 14pt
    // semibold monospaced — extreme career totals like Pete Rose's
    // 14,053 ABs ("14,053") still fit.
    private let cellWidth: CGFloat = 56

    /// The phone sheet's height at the regular text sizes: the title and the table.
    static let height: CGFloat = 215

    @Environment(\.dynamicTypeSize) private var typeSize

    /// "Per 162" games for a batter, innings for a pitcher.
    private var per162Label: String { showingBatting ? "Per 162 G" : "Per 162 IP" }

    var body: some View {
        if typeSize.isAccessibilitySize { largeText } else { table }
    }

    /// The title over three rows whose numbers slide under their names.
    private var largeText: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rangeText).font(.headline.weight(.bold))
                        Text(countText).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    closeButton
                }
                Divider()
                LargeTextStatTable(rows: [("Total", totalValues), ("Per season", perSeasonValues), (per162Label, per162Values)]
                    .enumerated().map { i, row in
                        .init(id: i, name: row.0, detail: nil,
                              cells: zip(cols, row.1).map { (stat: $0, value: $1) }, bold: false)
                    })
            }
            .padding(18)
            .padding(.top, 8)
        }
    }

    private var closeButton: some View {
        Button(action: { dismiss() }) {
            Image(systemName: "xmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss")
    }

    private var table: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Compact single-line title: team-color dot, bold range,
            // secondary count, trailing X.
            HStack(spacing: 8) {
                Circle()
                    .fill(tint)
                    .frame(width: 8, height: 8)
                Text(rangeText)
                    .font(.headline.weight(.bold))
                Text("· \(countText)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer()
                closeButton
            }

            Divider()

            // Frozen label column on the left, scrollable stats grid
            // on the right. Both columns use the same row-height
            // constants so the three data rows align across the
            // divider boundary.
            HStack(alignment: .top, spacing: 8) {
                frozenLabelColumn
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        headerRow
                        Divider()
                            .padding(.vertical, 4)
                        dataRow(values: totalValues)
                        dataRow(values: perSeasonValues)
                        dataRow(values: per162Values)
                    }
                }
                .accessibilityHidden(true)      // read with each label
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 24)
        .padding(.bottom, 8)
    }

    private var frozenLabelColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Spacer to clear the header row + divider on the right
            // pane. Using Color.clear keeps the slots in the layout
            // tree (so the row-height stack matches) without
            // rendering anything.
            Color.clear.frame(height: headerRowHeight)
            Color.clear.frame(height: dividerSlotHeight)
            rowLabel("Total", totalValues)
            rowLabel("Per season", perSeasonValues)
            rowLabel(per162Label, per162Values)
        }
        .frame(width: 74, alignment: .leading)
    }

    private func rowLabel(_ s: String, _ values: [String]) -> some View {
        Text(s)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: dataRowHeight, alignment: .center)
            .spokenRow(s, SpokenStats.line(zip(cols, values).map { (stat: $0, value: $1) }))
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            ForEach(cols, id: \.self) { col in
                Text(col)
                    .font(.caption2.weight(.semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                    .frame(width: cellWidth, alignment: .trailing)
            }
        }
        .frame(height: headerRowHeight, alignment: .center)
    }

    private func dataRow(values: [String]) -> some View {
        HStack(spacing: 8) {
            // `enumerated()` + `id: \.offset` so duplicate value
            // strings (two stats both "0") don't collide on identity.
            ForEach(Array(values.enumerated()), id: \.offset) { _, val in
                Text(val)
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
                    .frame(width: cellWidth, alignment: .trailing)
            }
        }
        .frame(height: dataRowHeight, alignment: .center)
    }

    /// The picked seasons this side actually has a row for. ⚠️ The selection is shared by the Batting
    /// and Pitching toggle, so a two-way player's picks can include years with no line on the side
    /// shown; dividing "Per Season" by every pick shrank the averages (pre-release audit, 2026-12-01).
    private var sideYears: Set<Int> {
        let years: [Int] = showingBatting
            ? battingSeasons.compactMap(\.year) : pitchingSeasons.compactMap(\.year)
        let onSide = selectedYears.intersection(years)
        return onSide.isEmpty ? selectedYears : onSide
    }

    private var rangeText: String { SeasonRuns.text(sideYears) }

    private var countText: String {
        let n = sideYears.count
        return "\(n) season\(n == 1 ? "" : "s")"
    }

    private var cols: [String] {
        showingBatting
            ? ["WAR","oWAR","dWAR","G","PA","AB","R","H","2B","3B","HR","RBI","SB","CS",
               "BB","SO","AVG","OBP","SLG","OPS","OPS+","TB","GIDP","HBP",
               "SH","SF","IBB"]
            : ["WAR","W","L","W-L%","ERA","G","GS","GF","CG","SHO","SV",
               "IP","H","R","ER","HR","BB","IBB","SO","HBP","BK","WP","BF",
               "ERA+","FIP","WHIP","H/9","HR/9","BB/9","SO/9","SO/BB"]
    }

    // MARK: Value rows
    //
    // Total: counting stats summed across selected seasons,
    //        rate stats recomputed from those totals.
    // Per Season: counting stats divided by # of selected seasons,
    //             rate stats unchanged (rates don't average over years).
    // Per 162: counting stats scaled by 162/totalG for batters,
    //          162/totalIP for pitchers; rate stats unchanged.
    // OPS+ / ERA+ are league-context numbers we don't have client-
    // side, so they read "—" in all three rows. FIP is computable
    // locally (PitchingCareerAgg.fip uses the standard 3.10 constant)
    // and shares one value across all three rows.

    private var totalValues: [String] {
        if showingBatting {
            let agg = battingAgg
            return [
                formatWAR(agg.war),
                formatWAR(agg.owar),
                formatWAR(agg.dwar),
                formatCount(agg.g),
                formatCount(agg.pa),
                formatCount(agg.ab),
                formatCount(agg.r),
                formatCount(agg.h),
                formatCount(agg.dbl),
                formatCount(agg.trp),
                formatCount(agg.hr),
                formatCount(agg.rbi),
                formatCount(agg.sb),
                formatCount(agg.cs),
                formatCount(agg.bb),
                formatCount(agg.so),
                format3(agg.avg),
                format3(agg.obp),
                format3(agg.slg),
                format3(agg.ops),
                "—",                        // OPS+
                formatCount(agg.tb),
                formatCount(agg.gidp),
                formatCount(agg.hbp),
                formatCount(agg.sh),
                formatCount(agg.sf),
                formatCount(agg.ibb),
            ]
        } else {
            let agg = pitchingAgg
            return [
                formatWAR(agg.war),
                formatCount(agg.w),
                formatCount(agg.l),
                format3(agg.winPct),
                format2(agg.era),
                formatCount(agg.g),
                formatCount(agg.gs),
                formatCount(agg.gf),
                formatCount(agg.cg),
                formatCount(agg.sho),
                formatCount(agg.sv),
                formatIP(agg.ip),
                formatCount(agg.h),
                formatCount(agg.r),
                formatCount(agg.er),
                formatCount(agg.hr),
                formatCount(agg.bb),
                formatCount(agg.ibb),
                formatCount(agg.so),
                formatCount(agg.hbp),
                formatCount(agg.bk),
                formatCount(agg.wp),
                formatCount(agg.bf),
                "—",                        // ERA+
                format2(agg.fip),
                format2(agg.whip),
                format1(agg.hPer9),
                format2(agg.hrPer9),
                format1(agg.careerBB9),
                format1(agg.kPer9),
                format2(agg.soBB),
            ]
        }
    }

    private var perSeasonValues: [String] {
        let n = Double(max(sideYears.count, 1))
        if showingBatting {
            let agg = battingAgg
            return [
                local1(agg.war.map { $0 / n }),
                local1(agg.owar.map { $0 / n }),
                local1(agg.dwar.map { $0 / n }),
                local1(Double(agg.g)    / n),
                local1(agg.pa.map { Double($0)   / n }),
                local1(Double(agg.ab)   / n),
                local1(Double(agg.r)    / n),
                local1(Double(agg.h)    / n),
                local1(Double(agg.dbl)  / n),
                local1(Double(agg.trp)  / n),
                local1(Double(agg.hr)   / n),
                local1(Double(agg.rbi)  / n),
                local1(Double(agg.sb)   / n),
                local1(agg.cs.map { Double($0)   / n }),
                local1(Double(agg.bb)   / n),
                local1(Double(agg.so)   / n),
                format3(agg.avg),
                format3(agg.obp),
                format3(agg.slg),
                format3(agg.ops),
                "—",                        // OPS+
                local1(Double(agg.tb)   / n),
                local1(agg.gidp.map { Double($0) / n }),
                local1(agg.hbp.map { Double($0)  / n }),
                local1(agg.sh.map { Double($0)   / n }),
                local1(agg.sf.map { Double($0)   / n }),
                local1(agg.ibb.map { Double($0)  / n }),
            ]
        } else {
            let agg = pitchingAgg
            return [
                local1(agg.war.map { $0 / n }),
                local1(Double(agg.w)   / n),
                local1(Double(agg.l)   / n),
                format3(agg.winPct),
                format2(agg.era),
                local1(Double(agg.g)   / n),
                local1(Double(agg.gs)  / n),
                local1(Double(agg.gf)  / n),
                local1(Double(agg.cg)  / n),
                local1(Double(agg.sho) / n),
                local1(Double(agg.sv)  / n),
                StatNumber.innings(agg.ip / n),   // baseball notation, like every other IP
                local1(Double(agg.h)   / n),
                local1(agg.r.map { Double($0)   / n }),
                local1(Double(agg.er)  / n),
                local1(Double(agg.hr)  / n),
                local1(Double(agg.bb)  / n),
                local1(Double(agg.ibb) / n),
                local1(Double(agg.so)  / n),
                local1(agg.hbp.map { Double($0) / n }),
                local1(Double(agg.bk)  / n),
                local1(Double(agg.wp)  / n),
                local1(Double(agg.bf)  / n),
                "—",                        // ERA+
                format2(agg.fip),
                format2(agg.whip),
                format1(agg.hPer9),
                format2(agg.hrPer9),
                format1(agg.careerBB9),
                format1(agg.kPer9),
                format2(agg.soBB),
            ]
        }
    }

    private var per162Values: [String] {
        if showingBatting {
            let agg = battingAgg
            // Batters scale to 162 games. `totalG == 0` falls back
            // to "—" rather than producing inf/NaN.
            guard agg.g > 0 else {
                return Array(repeating: "—", count: cols.count)
            }
            let s = 162.0 / Double(agg.g)
            return [
                local1(agg.war.map { $0 * s }),
                local1(agg.owar.map { $0 * s }),
                local1(agg.dwar.map { $0 * s }),
                local1(Double(agg.g)    * s),     // always 162.0
                local1(agg.pa.map { Double($0)   * s }),
                local1(Double(agg.ab)   * s),
                local1(Double(agg.r)    * s),
                local1(Double(agg.h)    * s),
                local1(Double(agg.dbl)  * s),
                local1(Double(agg.trp)  * s),
                local1(Double(agg.hr)   * s),
                local1(Double(agg.rbi)  * s),
                local1(Double(agg.sb)   * s),
                local1(agg.cs.map { Double($0)   * s }),
                local1(Double(agg.bb)   * s),
                local1(Double(agg.so)   * s),
                format3(agg.avg),
                format3(agg.obp),
                format3(agg.slg),
                format3(agg.ops),
                "—",                              // OPS+
                local1(Double(agg.tb)   * s),
                local1(agg.gidp.map { Double($0) * s }),
                local1(agg.hbp.map { Double($0)  * s }),
                local1(agg.sh.map { Double($0)   * s }),
                local1(agg.sf.map { Double($0)   * s }),
                local1(agg.ibb.map { Double($0)  * s }),
            ]
        } else {
            let agg = pitchingAgg
            // Pitchers scale to 162 IP. `totalIP == 0` falls back
            // to "—" rather than producing inf/NaN.
            guard agg.ip > 0 else {
                return Array(repeating: "—", count: cols.count)
            }
            let s = 162.0 / agg.ip
            return [
                local1(agg.war.map { $0 * s }),
                local1(Double(agg.w)   * s),
                local1(Double(agg.l)   * s),
                format3(agg.winPct),
                format2(agg.era),
                local1(Double(agg.g)   * s),
                local1(Double(agg.gs)  * s),
                local1(Double(agg.gf)  * s),
                local1(Double(agg.cg)  * s),
                local1(Double(agg.sho) * s),
                local1(Double(agg.sv)  * s),
                local1(agg.ip * s),               // always 162.0
                local1(Double(agg.h)   * s),
                local1(agg.r.map { Double($0)   * s }),
                local1(Double(agg.er)  * s),
                local1(Double(agg.hr)  * s),
                local1(Double(agg.bb)  * s),
                local1(Double(agg.ibb) * s),
                local1(Double(agg.so)  * s),
                local1(agg.hbp.map { Double($0) * s }),
                local1(Double(agg.bk)  * s),
                local1(Double(agg.wp)  * s),
                local1(Double(agg.bf)  * s),
                "—",                              // ERA+
                format2(agg.fip),
                format2(agg.whip),
                format1(agg.hPer9),
                format2(agg.hrPer9),
                format1(agg.careerBB9),
                format1(agg.kPer9),
                format2(agg.soBB),
            ]
        }
    }

    private var battingAgg: BattingCareerAgg {
        let filtered = battingSeasons.filter {
            $0.year.map(selectedYears.contains) ?? false
        }
        return BattingCareerAgg.compute(seasons: filtered)
    }

    private var pitchingAgg: PitchingCareerAgg {
        let filtered = pitchingSeasons.filter {
            $0.year.map(selectedYears.contains) ?? false
        }
        return PitchingCareerAgg.compute(seasons: filtered)
    }

    // Local helper for Per Season / Per 162 cells — takes non-
    // optional `Double` from division/multiplication of agg fields,
    // returns 1-decimal formatted string. Named `local1` to avoid
    // colliding with the file-level `format1(_ value: Double?)`
    // which has different nil-handling semantics.
    private func local1(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// An unknown total (nil) reads "—", never a rate on a short count.
    private func local1(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "—"
    }
}

/// Sortable career-table header cell. Tap toggles direction when the
/// cell is already the active sort, or sets it as the new active sort
/// (defaulting to descending — most use cases want "highest first").
/// Active state renders a small chevron beside the label.
private struct CareerHeaderCell: View {
    let label: String
    /// Sort identifier — defaults to `label` when not provided. Pass
    /// explicitly only when the visible label and the comparator key
    /// differ (currently the labels and keys always match).
    var sortKey: String? = nil
    let width: CGFloat
    let alignment: Alignment
    @Binding var sort: CareerSort

    var body: some View {
        let key = sortKey ?? label
        let isActive = sort.key == key
        HStack(spacing: 1) {
            if alignment == .leading {
                Text(label)
                if isActive { indicator }
            } else {
                if isActive { indicator }
                Text(label)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .foregroundStyle(isActive ? Color.primary : .secondary)
        .frame(width: width, alignment: alignment)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if isActive {
                sort.direction = sort.direction == .descending ? .ascending : .descending
            } else {
                sort = CareerSort(key: key, direction: .descending)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sort by \(SpokenStats.name(label))")
        .accessibilityValue(isActive ? (sort.direction == .descending ? "High to low" : "Low to high") : "")
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    }

    private var indicator: some View {
        Image(systemName: sort.direction == .descending ? "chevron.down" : "chevron.up")
            .font(.system(size: 7, weight: .semibold))
    }
}

// MARK: - League-leader cells

/// Tint colors marking leaders, by tier: gold for a majors (both-leagues)
/// lead, silver/slate for a league lead. Both are color-scheme adaptive —
/// a single muted shade reads muddy in dark mode — and the silver is kept
/// cool/saturated enough to read as an intentional metallic accent rather
/// than ordinary secondary-gray text. The legend swatches demonstrate the
/// exact renderings used in the cells.
private enum LeaderTint {
    /// Adaptive premium gold — majors leader. Brighter / more saturated in
    /// dark mode, deeper in light.
    static var gold: Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 1.0,  green: 0.82, blue: 0.25, alpha: 1.0)
                : UIColor(red: 0.78, green: 0.58, blue: 0.08, alpha: 1.0)
        })
    }
    /// System blue — league leader. Adaptive for light/dark and matches
    /// the Overview tab's rank-badge blue (`rankTierColor`), keeping the
    /// two surfaces consistent. Cool and clearly distinct from primary
    /// text and the gold majors tier.
    static var leagueBlue: Color {
        Color(.systemBlue)
    }
}

/// Builds the standard "career-row stat cell" and applies the leadership
/// styling by color tier — both semibold:
///   • league → system-blue text
///   • majors → gold text
/// Plain primary text when the leaders dict has no entry for `label`.
///
/// Alignment: color-only emphasis, so the value sits in the fixed-width
/// frame right-aligned exactly as in non-leader cells — the number's
/// position is byte-for-byte identical across non-leader / league / majors.
private func leaderCell(
    _ value: String,
    label: String,
    leaders: [String: String]?,
    width: CGFloat
) -> some View {
    let kind = leaders?[label]
    let color: Color = {
        switch kind {
        case "majors": return LeaderTint.gold
        case "league": return LeaderTint.leagueBlue
        default:       return .primary
        }
    }()
    return Text(value)
        .fontWeight(kind != nil ? .semibold : .regular)
        .monospacedDigit()
        .foregroundStyle(color)
        .frame(width: width, alignment: .trailing)
        .padding(.horizontal, 2)
}

// MARK: - Postseason Overview stats

/// THE stat set of both Overview postseason boxes — "<season> Postseason" and
/// "Postseason Career" — so they show the same stats in the same order.
/// Batting follows the season box's list with H in WAR's place (postseason
/// play has no WAR): H, AVG, OBP, SLG, OPS, HR, RBI, SB, G, PA.
func postseasonBattingStatItems(_ t: PostseasonBattingTotals) -> [StatItem] {
    [
        .init(label: "H",   value: formatCount(t.H),   rank: .unrankable),
        .init(label: "AVG", value: format3(t.AVG),     rank: .unrankable),
        .init(label: "OBP", value: format3(t.OBP),     rank: .unrankable),
        .init(label: "SLG", value: format3(t.SLG),     rank: .unrankable),
        .init(label: "OPS", value: format3(t.OPS),     rank: .unrankable),
        .init(label: "HR",  value: formatCount(t.HR),  rank: .unrankable),
        .init(label: "RBI", value: formatCount(t.RBI), rank: .unrankable),
        .init(label: "SB",  value: formatCount(t.SB),  rank: .unrankable),
        .init(label: "G",   value: formatCount(t.G),   rank: .unrankable),
        .init(label: "PA",  value: formatCount(t.PA),  rank: .unrankable),
    ]
}

/// Pitching follows the season box's list with H (hits allowed) in WAR's
/// place: H, W-L, ERA, WHIP, K/9, G, GS or SV, IP, SO, BB. `starter` picks
/// GS or SV — decided once from his postseason career, so both boxes match.
func postseasonPitchingStatItems(_ t: PostseasonPitchingTotals, starter: Bool) -> [StatItem] {
    [
        .init(label: "H",    value: formatCount(t.H),   rank: .unrankable),
        .init(label: "W-L",  value: formatWL(t.W, t.L), rank: .unrankable),
        .init(label: "ERA",  value: format2(t.ERA),     rank: .unrankable),
        .init(label: "WHIP", value: format2(t.WHIP),    rank: .unrankable),
        .init(label: "K/9",  value: format1(t.outs > 0 ? Double(t.SO) * 27 / Double(t.outs) : nil), rank: .unrankable),
        .init(label: "G",    value: formatCount(t.G),   rank: .unrankable),
        starter ? .init(label: "GS", value: formatCount(t.GS), rank: .unrankable)
                : .init(label: "SV", value: formatCount(t.SV), rank: .unrankable),
        .init(label: "IP",   value: t.IP,               rank: .unrankable),
        .init(label: "SO",   value: formatCount(t.SO),  rank: .unrankable),
        .init(label: "BB",   value: formatCount(t.BB),  rank: .unrankable),
    ]
}

/// The GS-or-SV choice for both pitching boxes: a starter if at least 40% of
/// his postseason appearances were starts (the season box's own threshold).
func postseasonPitcherIsStarter(_ career: PostseasonPitchingTotals?) -> Bool {
    guard let c = career, c.G > 0 else { return true }
    return Double(c.GS) / Double(c.G) >= 0.4
}

// MARK: - Formatters

private func formatYear(_ year: Int?) -> String {
    guard let year else { return "—" }
    return String(year)
}

/// Three-decimal display with the leading "0" stripped — ".342" not "0.342",
/// matching baseball convention. Returns "—" for nil.
private func format3(_ value: Double?) -> String {
    guard let value else { return "—" }
    let s = String(format: "%.3f", value)
    if s.hasPrefix("0.")  { return String(s.dropFirst()) }
    if s.hasPrefix("-0.") { return "-" + String(s.dropFirst(2)) }
    return s
}

/// Two-decimal display — used for ERA, WHIP, FIP. ERAs above 1 keep
/// the leading digit, so unlike `format3` we don't strip a leading
/// zero. Returns "—" for nil.
private func format2(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: "%.2f", value)
}

/// One-decimal display — used for K/9 on the Overview pitching
/// grid. Two decimals reads as false precision for a per-9 rate
/// (the underlying numerator is integer strikeouts), and one
/// decimal matches the Baseball Reference convention.
private func format1(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: "%.1f", value)
}

/// Percentage display for rate fractions stored 0…1 (K% / BB% on the
/// career table). 0.225 → "22.5%". Returns "—" for nil.
private func formatPct(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: "%.1f%%", value * 100)
}

// MARK: - Effective stats (overnight + today merge)

/// Player-profile season-grid values with today's box-score line
/// folded in when applicable. The grid builder reads these instead
/// of `currentBatting.standard.*` so the same render path works
/// whether or not the player has appeared today.
struct EffectiveBatting {
    let WAR: Double?
    let AVG: Double?
    let OBP: Double?
    let SLG: Double?
    let OPS: Double?
    let G:   Int?
    let HR:  Int?
    let RBI: Int?
    let SB:  Int?
    let PA:  Int?
}

struct EffectivePitching {
    let WAR:    Double?
    let W:      Int?
    let L:      Int?
    let ERA:    Double?
    let WHIP:   Double?
    let K_per9: Double?
    let G:      Int?
    let GS:     Int?
    let SV:     Int?
    let IP:     Double?
    let SO:     Int?
    let BB:     Int?
}

/// Merge the recent-game batting overlay on top of the overnight
/// season totals. When `recent == nil` we pass through the overnight
/// values; otherwise counting stats add directly and rate stats
/// (AVG / OBP / SLG / OPS) are recomputed off the merged H / AB /
/// BB / HBP / SF / TB so the third-decimal display is accurate.
/// WAR isn't updated — box scores don't ship game WAR.
func makeEffectiveBatting(
    overnight stats: PlayerCurrentStats,
    recent: BoxBattingLine?,
    usesBDLDirectStats: Bool = false
) -> EffectiveBatting {
    // When `usesBDLDirectStats` is true, the recent line carries
    // BDL's FULL season totals (not a per-game delta), so the
    // overnight stats should be ignored entirely — we treat them
    // as zero, and the existing `(s ?? 0) + recent` formulas
    // resolve to recent's values directly.
    let s = usesBDLDirectStats ? nil : stats.standard
    let war = stats.advanced?.WAR
    guard let recent else {
        return EffectiveBatting(
            WAR: war,
            AVG: stats.standard?.BA,  OBP: stats.standard?.OBP,
            SLG: stats.standard?.SLG, OPS: stats.standard?.OPS,
            G:   stats.standard?.G,   HR:  stats.standard?.HR,
            RBI: stats.standard?.RBI, SB:  stats.standard?.SB,
            PA:  stats.standard?.PA
        )
    }
    let H   = (s?.H   ?? 0) + recent.H
    let AB  = (s?.AB  ?? 0) + recent.AB
    let BB  = (s?.BB  ?? 0) + recent.BB
    let HR  = (s?.HR  ?? 0) + recent.HR
    // ⚠️ UNKNOWN STAYS UNKNOWN. A season value the server left NULL (no
    // row at all reads as 0), or a field today's line shipped empty
    // (`recent.unknown`), makes the merged figure nil — "—", never the
    // known part passed off as the whole (UnknownRule).
    func season(_ v: Int?) -> Int? { s == nil ? 0 : v }
    func today(_ v: Int, _ name: String) -> Int? { recent.unknown.contains(name) ? nil : v }
    let HBP = UnknownRule.plus(season(s?.HBP), today(recent.HBP, "HBP"))
    let SF  = UnknownRule.plus(season(s?.SF), today(recent.SF, "SF"))
    let d2  = UnknownRule.plus(season(s?.doubles), today(recent.doubles, "doubles"))
    let d3  = UnknownRule.plus(season(s?.triples), today(recent.triples, "triples"))
    let SB  = UnknownRule.plus(season(s?.SB), today(recent.SB, "SB"))
    let recentPA: Int? = (HBP == nil || SF == nil) ? nil : recent.PA
    let PA  = UnknownRule.plus(season(s?.PA), recentPA)
    // TB = singles + 2*doubles + 3*triples + 4*HR
    //    = (H - 2B - 3B - HR) + 2*2B + 3*3B + 4*HR
    //    = H + 2B + 2*3B + 3*HR
    let TB: Int? = (d2 != nil && d3 != nil) ? H + d2! + 2 * d3! + 3 * HR : nil
    // Rate stats: prefer BDL's own season-to-date numbers when
    // present on the recent line. BDL computes them off their
    // server-side season counts (which already include today's
    // PAs), so using them straight from the wire eliminates the
    // ~3rd-decimal drift you'd get re-deriving from
    // `overnight + this-game-counts` on the client. Fall back to
    // the integer-count formula when BDL didn't ship the rate
    // (early-season cold start, or qualifying gates not met).
    let computedAVG: Double? = AB > 0 ? Double(H) / Double(AB) : nil
    let computedOBP: Double? = {
        guard let HBP, let SF else { return nil }
        let den = AB + BB + HBP + SF
        return den > 0 ? Double(H + BB + HBP) / Double(den) : nil
    }()
    let computedSLG: Double? = (AB > 0 && TB != nil) ? Double(TB!) / Double(AB) : nil
    let computedOPS: Double? = {
        guard let computedOBP, let computedSLG else { return nil }
        return computedOBP + computedSLG
    }()
    let avg = recent.seasonAVG ?? computedAVG
    let obp = recent.seasonOBP ?? computedOBP
    let slg = recent.seasonSLG ?? computedSLG
    let ops = recent.seasonOPS ?? computedOPS
    return EffectiveBatting(
        WAR: war,
        AVG: avg, OBP: obp, SLG: slg, OPS: ops,
        G:   (s?.G   ?? 0) + recent.games,
        HR:  HR,
        RBI: (s?.RBI ?? 0) + recent.RBI,
        SB:  SB,
        PA:  PA
    )
}

/// Merge the recent-game pitching overlay on top of overnight
/// season totals. Counting stats add; ERA / WHIP / K9 are recomputed
/// off the merged ER / H / BB / SO / IP. W-L and SV aren't touched —
/// decisions arrive late in a game and updating them mid-game would
/// assert an outcome that isn't yet final.
func makeEffectivePitching(
    overnight stats: PitcherCurrentStats,
    recent: BoxPitchingLine?,
    usesBDLDirectStats: Bool = false
) -> EffectivePitching {
    // See `makeEffectiveBatting` — same pattern. When
    // `usesBDLDirectStats` is true, the recent line IS the full
    // season totals from BDL; the overnight stats are treated as
    // zero so the formulas resolve to recent's values.
    let s = usesBDLDirectStats ? nil : stats.standard
    let war = stats.advanced?.WAR
    guard let recent else {
        return EffectivePitching(
            WAR: war,
            W:  stats.standard?.W, L: stats.standard?.L,
            ERA: stats.standard?.ERA, WHIP: stats.standard?.WHIP,
            K_per9: stats.standard?.K_per9,
            G:  stats.standard?.G, GS: stats.standard?.GS,
            SV: stats.standard?.SV,
            IP: stats.standard?.IP, SO: stats.standard?.SO,
            BB: stats.standard?.BB
        )
    }
    let IP = (s?.IP ?? 0) + recent.IP
    let ER = (s?.ER ?? 0) + recent.ER
    let H  = (s?.H  ?? 0) + recent.H
    let BB = (s?.BB ?? 0) + recent.BB
    let SO = (s?.SO ?? 0) + recent.SO
    let era:  Double? = IP > 0 ? Double(ER) * 9.0 / IP : nil
    let whip: Double? = IP > 0 ? Double(H + BB) / IP : nil
    let k9:   Double? = IP > 0 ? Double(SO) * 9.0 / IP : nil
    // W / L / SV come from the box score's per-game decision flags
    // — zero for everyone except the actual decision pitchers, so
    // summing them in is safe for live games too (the values stay
    // zero until MLB records the decision at game end).
    // A final whose decisions balldontlie didn't ship leaves them unknown:
    // "—", never the season's figure passed off as current (UnknownRule).
    func decision(_ season: Int?, _ today: Int, _ name: String) -> Int? {
        recent.unknown.contains(name) ? nil : (season ?? 0) + today
    }
    return EffectivePitching(
        WAR: war,
        W:  decision(s?.W, recent.W, "W"),
        L:  decision(s?.L, recent.L, "L"),
        ERA: era, WHIP: whip, K_per9: k9,
        G:  (s?.G ?? 0) + recent.games,
        GS: usesBDLDirectStats ? recent.GS : stats.standard?.GS,
        SV: decision(s?.SV, recent.SV, "SV"),
        IP: IP, SO: SO, BB: BB
    )
}

private func formatInt(_ value: Int?) -> String {
    guard let value else { return "—" }
    return String(value)
}

/// Doubles displayed as a rounded integer — used for OPS+ and similar
/// integer-conventioned ratings (100 = league average).
private func formatRoundedInt(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(Int(value.rounded()))
}

/// Age for a given season, using Baseball Reference convention: a
/// player's age is their age on June 30 of that season. If month/day
/// aren't known we fall back to a simple year subtraction.
private func formatAge(seasonYear: Int?, birthYear: Int?, birthMonth: Int?, birthDay: Int?) -> String {
    guard let y = seasonYear, let by = birthYear, by > 0 else { return "—" }
    var age = y - by
    if let m = birthMonth, let d = birthDay {
        // If born on/after July 1, the player hasn't turned `y - by`
        // by June 30, so subtract one.
        if m > 6 || (m == 6 && d > 30) {
            age -= 1
        }
    }
    return String(age)
}

/// Per-season total bases — the backend doesn't ship TB directly so
/// we derive it the same way Baseball Reference does:
///   TB = 1·1B + 2·2B + 3·3B + 4·HR, simplified to h + 2B + 2·3B + 3·HR
/// since 1B = h − 2B − 3B − HR. Returns nil when H, 2B or 3B is missing
/// (older Lahman seasons sometimes lack batting counting stats).
private func seasonTB(_ s: CareerSeason) -> Int? {
    // Prefer the stored value from the backend so it stays in sync
    // with the league-leader detection (which reads `player_seasons.TB`
    // directly). Fall back to on-device derivation for older API
    // responses that predate the TB column or for cases where the
    // backfill hasn't reached a particular row.
    if let stored = s.TB { return stored }
    // A missing double or triple is not a zero: no TB rather than a short one.
    guard let h = s.H, let dbl = s.doubles, let trp = s.triples else { return nil }
    let hr  = s.HR ?? 0
    return h + dbl + 2 * trp + 3 * hr
}

/// Per-nine rate (e.g. H/9, HR/9) — generic helper for stats not
/// stored on the season row directly.
private func perNine(_ stat: Int?, ip: Double?) -> Double? {
    guard let stat = stat, let ip = ip, ip > 0 else { return nil }
    return Double(stat) * 9.0 / ip
}

/// Strikeout-to-walk ratio. nil when BB is 0 (would otherwise divide
/// by zero or render as a misleading "infinite" rate).
private func soBBRatio(so: Int?, bb: Int?) -> Double? {
    guard let so = so, let bb = bb, bb > 0 else { return nil }
    return Double(so) / Double(bb)
}

/// W-L percentage formatted as ".620" (3 decimals, leading zero
/// stripped). "—" when both wins and losses are missing or zero
/// (no decisions recorded).
private func formatWinPct(w: Int?, l: Int?) -> String {
    guard let w = w, let l = l, (w + l) > 0 else { return "—" }
    return formatWinPctValue(Double(w) / Double(w + l))
}

/// Same as formatWinPct but takes an already-computed Double — used by
/// the career totals row where the agg derives the value once and
/// passes it in.
private func formatWinPctValue(_ value: Double?) -> String {
    guard let value else { return "—" }
    let s = String(format: "%.3f", value)
    if s.hasPrefix("0.")  { return String(s.dropFirst()) }
    if s.hasPrefix("-0.") { return "-" + String(s.dropFirst(2)) }
    return s
}

/// Counting-stat display with thousands separators ("1,682"). Used for
/// career totals like career hits, career HRs, etc. — anything that can
/// realistically reach four digits over a long career. Cached
/// NumberFormatter so we don't allocate one per cell render.
private func formatCount(_ value: Int?) -> String {
    guard let value else { return "—" }
    return countFormatter.string(from: NSNumber(value: value)) ?? String(value)
}

/// Like `formatCount` but returns "0" for nil instead of "—". Right
/// for pitcher counting stats like CG/SHO/SV/GF/BK/WP/HBP where the
/// backend often stores null rather than zero (pybaseball bref
/// dataframe missing the column), but the player almost certainly has
/// 0 of that stat — not "unknown."
private func formatCountOrZero(_ value: Int?) -> String {
    guard let value else { return "0" }
    return countFormatter.string(from: NSNumber(value: value)) ?? String(value)
}

private let countFormatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f
}()

private func formatWAR(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: "%.1f", value)
}

/// Innings in baseball notation, by the app's one rule. (This page's own copy
/// printed Nolan Ryan's summed 5,385.9999 innings as "5,385.2".)
private func formatIP(_ value: Double?) -> String { StatNumber.innings(value) }

/// "12-8" — formats wins–losses as a single combined cell. Treats nil
/// as 0 on either side so a reliever with 0-1 (where the backend may
/// surface W as null instead of 0) renders as "0-1", not "—-1". Only
/// shows "—" when both sides are nil, i.e. no record data at all.
private func formatWL(_ w: Int?, _ l: Int?) -> String {
    guard w != nil || l != nil else { return "—" }
    return "\(w ?? 0)-\(l ?? 0)"
}

private func nonEmpty(_ s: String?) -> String? {
    guard let s, !s.isEmpty else { return nil }
    return s
}

/// "76" inches → "6'4\"". Uses straight quotes (foot/inch marks).
/// Returns nil for nil or non-positive values so the bio row can be
/// skipped entirely.
private func formatHeight(_ inches: Int?) -> String? {
    guard let inches, inches > 0 else { return nil }
    let feet = inches / 12
    let remaining = inches % 12
    return "\(feet)'\(remaining)\""
}

private func formatWeight(_ lbs: Int?) -> String? {
    guard let lbs, lbs > 0 else { return nil }
    return "\(lbs) lbs"
}

/// "1994-07-05" → "July 5, 1994". UTC + en_US_POSIX so the formatter
/// is locale- and timezone-stable across devices. Returns nil for
/// missing input or unparseable strings.
private func formatLongDate(_ iso: String?) -> String? {
    guard let iso = nonEmpty(iso) else { return nil }
    let input = DateFormatter()
    input.dateFormat = "yyyy-MM-dd"
    input.timeZone = TimeZone(identifier: "UTC")
    input.locale = Locale(identifier: "en_US_POSIX")
    guard let date = input.date(from: iso) else { return iso }

    let output = DateFormatter()
    output.dateFormat = "MMMM d, yyyy"
    output.timeZone = TimeZone(identifier: "UTC")
    return output.string(from: date)
}

/// Current age in whole years from an ISO "yyyy-MM-dd" birth date,
/// accounting for whether this year's birthday has passed. nil when the
/// string is empty or unparseable. No death-date data exists, so this is
/// the player's age if living — correct for the common active-player case.
/// Parse an ISO date that may be a full "yyyy-MM-dd" or a year-only
/// "yyyy" (the server emits year-only death dates when month/day are
/// unknown). Year-only resolves to Jan 1 of that year — an acceptable
/// approximation for an age computation.
private func parseISODate(_ iso: String) -> Date? {
    let full = DateFormatter()
    full.dateFormat = "yyyy-MM-dd"
    full.timeZone = TimeZone(identifier: "UTC")
    full.locale = Locale(identifier: "en_US_POSIX")
    if let d = full.date(from: iso) { return d }

    let yearOnly = DateFormatter()
    yearOnly.dateFormat = "yyyy"
    yearOnly.timeZone = TimeZone(identifier: "UTC")
    yearOnly.locale = Locale(identifier: "en_US_POSIX")
    return yearOnly.date(from: iso)
}

/// Age to show in parentheses next to Date of Birth: current age for a
/// living player (death nil), age at death for a deceased one (death
/// present). nil when there's no usable birth date. The bare number
/// matches the reference-site convention for both cases.
private func ageDisplay(birthISO: String?, deathISO: String?) -> Int? {
    guard let birthISO = nonEmpty(birthISO), let birth = parseISODate(birthISO) else {
        return nil
    }
    let endDate: Date
    if let deathISO = nonEmpty(deathISO), let death = parseISODate(deathISO) {
        endDate = death
    } else {
        endDate = Date()
    }
    return Calendar.current.dateComponents([.year], from: birth, to: endDate).year
}

// MARK: - Column filter metadata

/// One toggleable column in the career-table filter sheet.
struct ColumnFilterEntry: Identifiable {
    let key: String
    let label: String
    let description: String
    var id: String { key }
}

struct ColumnFilterGroup: Identifiable {
    let title: String
    let columns: [ColumnFilterEntry]
    var id: String { title }
}

// Batting filter groups. PA/AB/G/WAR are core (always rendered) so
// they don't appear here. Counting stats live together — the previous
// "Advanced" section was actually a misclassification of TB/GIDP/HBP/
// SH/SF/IBB, which are all counting stats. The real Advanced section
// is just OPS+ for batters (the only derived metric on the table that
// isn't WAR).
let battingFilterGroups: [ColumnFilterGroup] = [
    ColumnFilterGroup(title: "Rate Stats", columns: [
        ColumnFilterEntry(key: "AVG", label: "AVG", description: "Batting average (H ÷ AB)"),
        ColumnFilterEntry(key: "OBP", label: "OBP", description: "On-base percentage"),
        ColumnFilterEntry(key: "SLG", label: "SLG", description: "Slugging percentage"),
        ColumnFilterEntry(key: "OPS", label: "OPS", description: "On-base + slugging"),
    ]),
    ColumnFilterGroup(title: "Counting — Offense", columns: [
        ColumnFilterEntry(key: "R",    label: "R",    description: "Runs scored"),
        ColumnFilterEntry(key: "H",    label: "H",    description: "Hits"),
        ColumnFilterEntry(key: "2B",   label: "2B",   description: "Doubles"),
        ColumnFilterEntry(key: "3B",   label: "3B",   description: "Triples"),
        ColumnFilterEntry(key: "HR",   label: "HR",   description: "Home runs"),
        ColumnFilterEntry(key: "RBI",  label: "RBI",  description: "Runs batted in"),
        ColumnFilterEntry(key: "SB",   label: "SB",   description: "Stolen bases"),
        ColumnFilterEntry(key: "CS",   label: "CS",   description: "Caught stealing"),
        ColumnFilterEntry(key: "BB",   label: "BB",   description: "Walks"),
        ColumnFilterEntry(key: "SO",   label: "SO",   description: "Strikeouts"),
        ColumnFilterEntry(key: "HBP",  label: "HBP",  description: "Hit by pitch"),
        ColumnFilterEntry(key: "IBB",  label: "IBB",  description: "Intentional walks"),
        ColumnFilterEntry(key: "SH",   label: "SH",   description: "Sacrifice hits"),
        ColumnFilterEntry(key: "SF",   label: "SF",   description: "Sacrifice flies"),
        ColumnFilterEntry(key: "GIDP", label: "GIDP", description: "Grounded into double play"),
        ColumnFilterEntry(key: "TB",   label: "TB",   description: "Total bases"),
    ]),
    ColumnFilterGroup(title: "Advanced", columns: [
        ColumnFilterEntry(key: "OPS+", label: "OPS+", description: "OPS adjusted to league/park (100 = avg)"),
        ColumnFilterEntry(key: "wOBA", label: "wOBA", description: "Weighted on-base average (run-value weighted)"),
        ColumnFilterEntry(key: "K%",   label: "K%",   description: "Strikeout rate (SO ÷ PA)"),
        ColumnFilterEntry(key: "BB%",  label: "BB%",  description: "Walk rate (BB ÷ PA)"),
    ]),
]

// Pitching filter groups. G/WAR are core. FIP and ERA+ moved out of
// Rate Stats into Advanced — they're derived sabermetric values, not
// raw rate stats. H/9, HR/9, BB/9, SO/9, SO/BB stay in Rate Stats
// since they're per-inning ratios computed directly from counting
// stats. HLD / BS would belong here too but pitcher_seasons doesn't
// track them — omitted rather than ship empty toggles.
let pitchingFilterGroups: [ColumnFilterGroup] = [
    ColumnFilterGroup(title: "Rate Stats", columns: [
        ColumnFilterEntry(key: "ERA",   label: "ERA",   description: "Earned-run average"),
        ColumnFilterEntry(key: "WHIP",  label: "WHIP",  description: "Walks + hits per inning"),
        ColumnFilterEntry(key: "H/9",   label: "H/9",   description: "Hits per nine innings"),
        ColumnFilterEntry(key: "HR/9",  label: "HR/9",  description: "Home runs per nine innings"),
        ColumnFilterEntry(key: "BB/9",  label: "BB/9",  description: "Walks per nine innings"),
        ColumnFilterEntry(key: "SO/9",  label: "SO/9",  description: "Strikeouts per nine innings"),
        ColumnFilterEntry(key: "SO/BB", label: "SO/BB", description: "Strikeout-to-walk ratio"),
    ]),
    ColumnFilterGroup(title: "Counting — Pitching", columns: [
        ColumnFilterEntry(key: "W",    label: "W",    description: "Wins"),
        ColumnFilterEntry(key: "L",    label: "L",    description: "Losses"),
        ColumnFilterEntry(key: "W-L%", label: "W-L%", description: "Winning percentage"),
        ColumnFilterEntry(key: "GS",   label: "GS",   description: "Games started"),
        ColumnFilterEntry(key: "GF",   label: "GF",   description: "Games finished"),
        ColumnFilterEntry(key: "CG",   label: "CG",   description: "Complete games"),
        ColumnFilterEntry(key: "SHO",  label: "SHO",  description: "Shutouts"),
        ColumnFilterEntry(key: "SV",   label: "SV",   description: "Saves"),
        ColumnFilterEntry(key: "IP",   label: "IP",   description: "Innings pitched"),
        ColumnFilterEntry(key: "H",    label: "H",    description: "Hits allowed"),
        ColumnFilterEntry(key: "R",    label: "R",    description: "Runs allowed"),
        ColumnFilterEntry(key: "ER",   label: "ER",   description: "Earned runs"),
        ColumnFilterEntry(key: "HR",   label: "HR",   description: "Home runs allowed"),
        ColumnFilterEntry(key: "BB",   label: "BB",   description: "Walks allowed"),
        ColumnFilterEntry(key: "IBB",  label: "IBB",  description: "Intentional walks"),
        ColumnFilterEntry(key: "SO",   label: "SO",   description: "Strikeouts"),
        ColumnFilterEntry(key: "HBP",  label: "HBP",  description: "Hit batters"),
        ColumnFilterEntry(key: "BK",   label: "BK",   description: "Balks"),
        ColumnFilterEntry(key: "WP",   label: "WP",   description: "Wild pitches"),
        ColumnFilterEntry(key: "BF",   label: "BF",   description: "Batters faced"),
    ]),
    ColumnFilterGroup(title: "Advanced", columns: [
        ColumnFilterEntry(key: "FIP",  label: "FIP",  description: "Fielding-independent pitching"),
        ColumnFilterEntry(key: "ERA+", label: "ERA+", description: "ERA adjusted to league/park (100 = avg)"),
    ]),
]

// MARK: - Column filter sheet

/// Modal sheet with grouped toggles for the optional career-table
/// columns. Core columns (WAR/G/PA/AB for batting, WAR/G for pitching)
/// aren't shown here — they're always visible and aren't toggleable.
/// Bottom-aligned column filter panel — replaces the previous
/// `.sheet(isPresented:)` + `ColumnFilterSheet` combination. Under
/// iOS 26 the system sheet card forces its own opaque chrome that
/// `.presentationBackground(.ultraThinMaterial)` couldn't reliably
/// override. Rendering this ourselves inside a ZStack lets the
/// .ultraThinMaterial actually be glass.
///
/// The panel: drag indicator → Reset/title/Done bar → divider →
/// scrolling list of grouped toggle rows. Top corners rounded to
/// 24pt; bottom extends past the safe area so the material reads
/// flush with the screen edge. Tap-to-dismiss is handled by the
/// dim layer in `PlayerProfileView.body`; this view only exposes
/// the Done callback.
struct ColumnFilterPanel: View {
    let title: String
    let groups: [ColumnFilterGroup]
    @Binding var visible: Set<String>
    let defaults: Set<String>
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Drag indicator — visual affordance only (the dim-tap and
            // Done button do the actual dismiss; we don't wire a drag
            // gesture to the panel itself).
            Capsule()
                .fill(Color(.systemFill))
                .frame(width: 40, height: 5)
                .padding(.top, 10)
                .padding(.bottom, 8)

            // Header bar — Reset on the left, title centered, Done
            // on the right. Same chrome as the previous sheet's
            // toolbar.
            HStack {
                Button("Reset") { visible = defaults }
                    .font(.subheadline)
                Spacer()
                Text(title)
                    .font(.headline)
                Spacer()
                Button("Done") { onDismiss() }
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            // Custom divider — SwiftUI's Divider() renders as a near-
            // invisible hairline against the panel's glass. A flat
            // Rectangle filled with .primary at 15% opacity stays
            // legible in both light and dark mode while still reading
            // as a hairline rather than a hard rule.
            Rectangle()
                .fill(Color.primary.opacity(0.15))
                .frame(height: 0.5)

            ScrollView {
                VStack(spacing: 22) {
                    ForEach(groups) { group in
                        ColumnFilterGroupView(
                            group: group,
                            bindingFor: binding(for:)
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                // Bottom padding clears the home indicator on safe-
                // area-extending phones since the panel ignores the
                // bottom inset for its material backdrop.
                .padding(.bottom, 36)
            }
            .scrollContentBackground(.hidden)
            .background(Color.clear)
        }
        .frame(maxWidth: .infinity)
        // Cap height to roughly the bottom 78% of the screen so the
        // user can still see (and tap) the dimmed profile content
        // peeking out above. 720pt is enough for any of the longer
        // column groups; on shorter phones the panel naturally
        // shrinks to fit.
        .frame(maxHeight: 720)
        // .regularMaterial reads as a lighter frosted surface than
        // .ultraThinMaterial in dark mode, where ultraThin showed too
        // much of the dark content behind and made the panel feel
        // like a dark overlay. regularMaterial trades a bit of
        // transparency in light mode for consistent legibility in
        // both schemes.
        .background(.regularMaterial)
        .clipShape(UnevenRoundedRectangle(cornerRadii: .init(
            topLeading: 24, bottomLeading: 0, bottomTrailing: 0, topTrailing: 24
        )))
        // Soft shadow above the panel reinforces the elevation cue
        // even when the dim layer alone isn't enough contrast.
        .shadow(color: .black.opacity(0.12), radius: 12, x: 0, y: -4)
        // Let the material extend to the absolute screen bottom; the
        // inner ScrollView's bottom padding above handles home-
        // indicator clearance for the toggle rows.
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private func binding(for key: String) -> Binding<Bool> {
        Binding(
            get: { visible.contains(key) },
            set: { newValue in
                if newValue { visible.insert(key) }
                else        { visible.remove(key) }
            }
        )
    }
}

// MARK: - Column filter sheet subviews

/// One group ("Rate Stats", "Counting — Offense", …) inside the column
/// filter sheet. Section title + a column of `ColumnFilterRow`s with
/// hairline dividers between them. Sits on the sheet's glass — no
/// internal background, just the dividers as visual structure.
private struct ColumnFilterGroupView: View {
    let group: ColumnFilterGroup
    let bindingFor: (String) -> Binding<Bool>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Section title sits on the panel's glass (not inside the
            // card). .primary at 50% gives the same contrast it
            // showed at on the all-glass version.
            Text(group.title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.primary)
                .opacity(0.5)
                .textCase(.uppercase)
                .tracking(1.0)
                .padding(.horizontal, 16)
                .padding(.bottom, 2)

            // Form-grouped-style card. systemBackground is solid white
            // in light mode and solid black in dark mode — high
            // contrast against the panel's regularMaterial backdrop in
            // both schemes. Inside the card, row content uses standard
            // .primary / .secondary text styles.
            VStack(spacing: 0) {
                ForEach(Array(group.columns.enumerated()), id: \.element.id) { idx, col in
                    ColumnFilterRow(column: col, isOn: bindingFor(col.key))
                    if idx != group.columns.count - 1 {
                        Divider()
                            .padding(.leading, 16)
                    }
                }
            }
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Single toggle row. Earlier this fed a VStack into `Toggle`'s label
/// slot, but the iOS 26 switch style was collapsing the two-line label
/// (abbreviation + description) so the description never rendered.
/// Splitting into an explicit HStack + a labelless Toggle gives us
/// total control over the label layout. Tap target spans the full row
/// via `contentShape(Rectangle())`; the gesture flips the binding,
/// matching the switch toggle behavior.
private struct ColumnFilterRow: View {
    let column: ColumnFilterEntry
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(column.label)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                // Rows sit inside the systemBackground card now, so
                // .secondary reads correctly — it was only the
                // ultraThinMaterial glass backdrop that washed it out
                // in the earlier all-glass layout.
                Text(column.description)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
        }
        // 16pt horizontal inset to match iOS Form's standard
        // grouped-section row indent (label text aligns with the
        // section header above the card).
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
    }
}

// MARK: - Header bio row

/// Compact label/value row inside the player header card. Label sits
/// left in secondary color, value right-aligned in primary. .caption
/// throughout — denser than the previous standalone Player Info card.
private struct HeaderBioRow: View {
    let label: String
    let value: String

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Side by side, "September" broke in two at the accessibility sizes.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Text(label).foregroundStyle(.secondary)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            Text(value)
        }
        .font(.caption)
    }
}

// MARK: - Career aggregation

/// Career batting aggregates derived from the seasons array. The
/// backend's `career_totals` payload omits AB / SB / AVG / OBP / SLG,
/// so we sum on-device. Mirrors the same formulas used elsewhere in
/// the app (matches `WindowSnapshot.computeBatting` in GameLogsView).
struct BattingCareerAgg {
    /// Career plate appearances — summed from seasons because
    /// CareerTotals doesn't ship a PA total.
    ///
    /// ⚠️ nil = unknown. PA, HBP, SF, CS, GIDP, SH and IBB come from the
    /// game logs for the current season, and a game balldontlie shipped
    /// without detail leaves the season's value unknown; summing past it
    /// gave a short career total. See UnknownRule.careerSum.
    let pa: Int?
    let ab: Int
    let h: Int
    let bb: Int
    let hbp: Int?
    let sf: Int?
    let dbl: Int
    let trp: Int
    let hr: Int
    let sb: Int
    // Additional sums used by the full-detail career table totals row.
    let g:    Int
    let r:    Int
    let rbi:  Int
    let cs:   Int?
    let so:   Int
    let gidp: Int?
    let sh:   Int?
    let ibb:  Int?
    let war:  Double?
    /// oWAR / dWAR sums (same rule as `war`); nil for the stored Baseball-Reference figures, whose parts don't add up.
    let owar: Double?
    let dwar: Double?

    var avg: Double? {
        ab > 0 ? Double(h) / Double(ab) : nil
    }

    var obp: Double? {
        guard let hbp, let sf else { return nil }
        let den = ab + bb + hbp + sf
        return den > 0 ? Double(h + bb + hbp) / Double(den) : nil
    }

    var slg: Double? {
        guard ab > 0 else { return nil }
        let singles = h - dbl - trp - hr
        let tb = singles + 2 * dbl + 3 * trp + 4 * hr
        return Double(tb) / Double(ab)
    }

    /// OPS = OBP + SLG. nil only when neither side resolved (no ABs).
    var ops: Double? {
        guard let obp, let slg else { return nil }
        return obp + slg
    }

    /// Career total bases. h + 2B + 2*3B + 3*HR is the closed form of
    /// 1*singles + 2*2B + 3*3B + 4*HR with `singles = h - 2B - 3B - HR`.
    var tb: Int {
        h + dbl + 2 * trp + 3 * hr
    }

    var kPct:  Double? { pa.flatMap { $0 > 0 ? Double(so) / Double($0) : nil } }
    var bbPct: Double? { pa.flatMap { $0 > 0 ? Double(bb) / Double($0) : nil } }

    /// Career wOBA from summed components — standard linear weights
    /// (uBB = BB - IBB, singles), matching the backend.
    var woba: Double? {
        guard let ibb, let sf, let hbp else { return nil }
        let ubb = bb - ibb
        let den = ab + ubb + sf + hbp
        guard den > 0 else { return nil }
        let singles = h - dbl - trp - hr
        let num = 0.69 * Double(ubb) + 0.72 * Double(hbp) + 0.89 * Double(singles)
                + 1.27 * Double(dbl) + 1.62 * Double(trp) + 2.10 * Double(hr)
        return num / Double(den)
    }

    static func compute(seasons: [CareerSeason],
                        currentSeason: Int = UnknownRule.currentSeason) -> BattingCareerAgg {
        // The columns the server can leave unknown for a current season.
        func sum(_ key: KeyPath<CareerSeason, Int?>, _ name: String) -> Int? {
            UnknownRule.careerSum(seasons, unknownable: UnknownRule.battingSeasonUnknownable.contains(name),
                                  currentSeason: currentSeason, year: \.year, played: { $0.H != nil }, value: { $0[keyPath: key] })
        }
        return BattingCareerAgg(
            pa:   sum(\.PA, "PA"),
            ab:   seasons.reduce(0) { $0 + ($1.AB ?? 0) },
            h:    seasons.reduce(0) { $0 + ($1.H ?? 0) },
            bb:   seasons.reduce(0) { $0 + ($1.BB ?? 0) },
            hbp:  sum(\.HBP, "HBP"),
            sf:   sum(\.SF, "SF"),
            dbl:  seasons.reduce(0) { $0 + ($1.doubles ?? 0) },
            trp:  seasons.reduce(0) { $0 + ($1.triples ?? 0) },
            hr:   seasons.reduce(0) { $0 + ($1.HR ?? 0) },
            sb:   seasons.reduce(0) { $0 + ($1.SB ?? 0) },
            g:    seasons.reduce(0) { $0 + ($1.G ?? 0) },
            r:    seasons.reduce(0) { $0 + ($1.R ?? 0) },
            rbi:  seasons.reduce(0) { $0 + ($1.RBI ?? 0) },
            cs:   sum(\.CS, "CS"),
            so:   seasons.reduce(0) { $0 + ($1.SO ?? 0) },
            gidp: sum(\.GIDP, "GIDP"),
            sh:   sum(\.SH, "SH"),
            ibb:  sum(\.IBB, "IBB"),
            war:  UnknownRule.warSum(seasons, year: \.year, games: \.G, war: \.WAR,
                                    league: \.league, source: \.WAR_source),
            owar: UnknownRule.warPartSum(seasons, year: \.year, games: \.G, part: \.WAR_off,
                                         league: \.league, source: \.WAR_source),
            dwar: UnknownRule.warPartSum(seasons, year: \.year, games: \.G, part: \.WAR_def,
                                         league: \.league, source: \.WAR_source)
        )
    }
}

/// Career pitching aggregates — `career_totals` carries IP/SO/W/L/WAR
/// but not ER/GS/SV/G, so we sum from seasons. ERA is computed as the
/// IP-weighted equivalent: sum(ER)*9 / sum(IP), which is exactly the
/// rate over the entire career.
struct PitchingCareerAgg {
    let ip: Double
    let er: Int
    let h: Int
    /// ⚠️ nil = unknown: R and HBP come from the game logs for the current
    /// season (UnknownRule.careerSum).
    let r: Int?
    let bb: Int
    let ibb: Int
    let so: Int
    let hr: Int
    let hbp: Int?
    let bk: Int
    let wp: Int
    let bf: Int
    let g: Int
    let gs: Int
    let gf: Int
    let cg: Int
    let sho: Int
    let sv: Int
    let w: Int
    let l: Int
    let war: Double?

    var era: Double? {
        ip > 0 ? Double(er) * 9.0 / ip : nil
    }

    var whip: Double? {
        ip > 0 ? Double(bb + h) / ip : nil
    }

    /// K/9 — strikeouts per nine innings.
    var kPer9: Double? {
        ip > 0 ? Double(so) * 9.0 / ip : nil
    }

    /// Career BB/9 — career walks per nine innings. PitcherCareerTotals
    /// ships BB but not BB/9 (that needs IP-weighting, which for linear
    /// totals is just bb*9/ip).
    var careerBB9: Double? {
        ip > 0 ? Double(bb) * 9.0 / ip : nil
    }

    var hPer9: Double? {
        ip > 0 ? Double(h) * 9.0 / ip : nil
    }

    var hrPer9: Double? {
        ip > 0 ? Double(hr) * 9.0 / ip : nil
    }

    /// SO / BB — strikeout-to-walk ratio. nil when BB == 0 (would
    /// divide by zero or render as a misleading "infinite" rate).
    var soBB: Double? {
        bb > 0 ? Double(so) / Double(bb) : nil
    }

    /// W-L percentage. nil when both W and L are 0 (no decisions).
    var winPct: Double? {
        let total = w + l
        return total > 0 ? Double(w) / Double(total) : nil
    }

    /// Career games started. Same value as the stored `gs` field —
    /// surfaced under a more explicit name for the career grid call
    /// site.
    var totalGS: Int { gs }

    /// FIP — fielding-independent pitching. Constant 3.10 matches the
    /// backend's `_fip` helper in data_service.py.
    var fip: Double? {
        guard ip > 0, let hbp else { return nil }
        return (13.0 * Double(hr) + 3.0 * Double(bb + hbp) - 2.0 * Double(so)) / ip + 3.10
    }

    static func compute(seasons: [PitcherCareerSeason],
                        currentSeason: Int = UnknownRule.currentSeason) -> PitchingCareerAgg {
        // The columns the server can leave unknown for a current season.
        func sum(_ key: KeyPath<PitcherCareerSeason, Int?>, _ name: String) -> Int? {
            UnknownRule.careerSum(seasons, unknownable: UnknownRule.pitchingSeasonUnknownable.contains(name),
                                  currentSeason: currentSeason, year: \.year, played: { $0.IP != nil }, value: { $0[keyPath: key] })
        }
        return PitchingCareerAgg(
            ip:  seasons.reduce(0.0) { $0 + ($1.IP  ?? 0) },
            er:  seasons.reduce(0)   { $0 + ($1.ER  ?? 0) },
            h:   seasons.reduce(0)   { $0 + ($1.H   ?? 0) },
            r:   sum(\.R, "R"),
            bb:  seasons.reduce(0)   { $0 + ($1.BB  ?? 0) },
            ibb: seasons.reduce(0)   { $0 + ($1.IBB ?? 0) },
            so:  seasons.reduce(0)   { $0 + ($1.SO  ?? 0) },
            hr:  seasons.reduce(0)   { $0 + ($1.HR  ?? 0) },
            hbp: sum(\.HBP, "HBP"),
            bk:  seasons.reduce(0)   { $0 + ($1.BK  ?? 0) },
            wp:  seasons.reduce(0)   { $0 + ($1.WP  ?? 0) },
            bf:  seasons.reduce(0)   { $0 + ($1.BFP ?? 0) },
            g:   seasons.reduce(0)   { $0 + ($1.G   ?? 0) },
            gs:  seasons.reduce(0)   { $0 + ($1.GS  ?? 0) },
            gf:  seasons.reduce(0)   { $0 + ($1.GF  ?? 0) },
            cg:  seasons.reduce(0)   { $0 + ($1.CG  ?? 0) },
            sho: seasons.reduce(0)   { $0 + ($1.SHO ?? 0) },
            sv:  seasons.reduce(0)   { $0 + ($1.SV  ?? 0) },
            w:   seasons.reduce(0)   { $0 + ($1.W   ?? 0) },
            l:   seasons.reduce(0)   { $0 + ($1.L   ?? 0) },
            war: UnknownRule.warSum(seasons, year: \.year, games: \.G, war: \.WAR,
                                    league: \.league, source: \.WAR_source)
        )
    }
}

// MARK: - Current-season rank fetching

/// Pulls per-stat league and MLB rankings for the current-season grid
/// — same source as LeagueRankingsCard, just consolidated so the grid
/// can render the rank inline under each cell. Each stat fires two
/// `/leaderboards` calls in parallel (one league-scoped, one MLB-
/// wide); the VM stitches them together and picks the better display
/// rank per stat (MLB > league > absent).
@MainActor
final class CurrentSeasonRanksViewModel: ObservableObject {
    let playerId: Int
    let isPitcher: Bool
    let season: Int
    let teamCode: String?

    /// Final per-stat display rank, post-coalescing. Reading is keyed
    /// off the same stat strings the grid passes in — "WAR", "HR",
    /// "AVG", … — so the grid cells can look up their slot directly.
    @Published var byStat: [String: BestRank] = [:]
    @Published var didLoad = false

    private let api: APIClient

    /// Stats fetched per role. Skip G/PA on the batter side and
    /// G/GS/BB on the pitcher side — those either aren't ranked
    /// meaningfully or aren't on `_LEADERBOARD_*` server-side. The
    /// "SO/9" key matches the backend catalog entry that aliases
    /// to the `K_per9` column (IP-qualified).
    static let battingStats:  [String] = ["WAR", "HR", "AVG", "OBP", "SLG", "OPS", "RBI", "SB"]
    static let pitchingStats: [String] = ["WAR", "ERA", "WHIP", "SO", "W", "SV", "IP", "SO/9"]

    init(playerId: Int, isPitcher: Bool, season: Int, teamCode: String?, api: APIClient = .shared) {
        self.playerId  = playerId
        self.isPitcher = isPitcher
        self.season    = season
        self.teamCode  = teamCode
        self.api       = api
    }

    func load() async {
        // No resolvable league → no fetches at all. byStat stays
        // empty, every cell falls through to `.outside` ("—").
        guard let league = leagueForTeamCode(teamCode) else {
            byStat = [:]
            didLoad = true
            return
        }

        let stats = isPitcher ? Self.pitchingStats : Self.battingStats
        let playerType = isPitcher ? "pitcher" : "batter"

        // Each stat fires two queries in parallel: one for the
        // league top-25 and one for MLB top-25. Tuple element is
        // (stat, isMLB, rank); nil = the player didn't show up in
        // that scope's top 25 (or the call failed — we treat that
        // identically to "not found" so a single transient failure
        // doesn't blank the whole grid).
        let hits: [(stat: String, isMLB: Bool, rank: Int)] = await withTaskGroup(
            of: (String, Bool, Int)?.self
        ) { group in
            for stat in stats {
                // League-scoped fetch
                group.addTask { [api, playerId, season, playerType, league] in
                    do {
                        let r = try await api.getLeaderboard(
                            stat: stat, year: season, playerType: playerType,
                            league: league, team: nil, limit: 25
                        )
                        guard let hit = r?.leaders.first(where: { $0.player.player_id == playerId })
                        else { return nil }
                        return (stat, false, hit.rank)
                    } catch { return nil }
                }
                // MLB-wide fetch — same call with league: nil.
                group.addTask { [api, playerId, season, playerType] in
                    do {
                        let r = try await api.getLeaderboard(
                            stat: stat, year: season, playerType: playerType,
                            league: nil, team: nil, limit: 25
                        )
                        guard let hit = r?.leaders.first(where: { $0.player.player_id == playerId })
                        else { return nil }
                        return (stat, true, hit.rank)
                    } catch { return nil }
                }
            }
            var out: [(String, Bool, Int)] = []
            for await maybe in group {
                if let h = maybe { out.append(h) }
            }
            return out.map { (stat: $0.0, isMLB: $0.1, rank: $0.2) }
        }

        // Collate by stat → (leagueRank?, mlbRank?), then prefer MLB
        // (more impressive framing) and fall back to league.
        var collated: [String: (league: Int?, mlb: Int?)] = [:]
        for hit in hits {
            var entry = collated[hit.stat] ?? (nil, nil)
            if hit.isMLB { entry.mlb = hit.rank } else { entry.league = hit.rank }
            collated[hit.stat] = entry
        }
        var out: [String: BestRank] = [:]
        for (stat, e) in collated {
            if let m = e.mlb        { out[stat] = .mlb(m) }
            else if let l = e.league { out[stat] = .league(l, league) }
        }
        byStat = out
        didLoad = true
    }
}

#Preview {
    NavigationStack {
        PlayerProfileView(player: .init(
            player_id: 660271,
            name: "Shohei Ohtani",
            bbref_id: "ohtansh01",
            mlb_debut: 2018,
            mlb_last_season: 2026,
            latest_season: 2026,
            currentTeam: "Los Angeles",
            teamCode: "LAN",
            position: "DH",
            bats: "L",
            throwingArm: "R",
            height: 76,
            weight: 210,
            birth_year: 1994, birth_month: 7, birth_day: 5,
            death_year: nil, death_month: nil, death_day: nil,
            birth_city: "Oshu", birth_state: nil, birth_country: "Japan",
            debut: "2018-03-29",
            final_game: nil,
            birthdate: "1994-07-05",
            deathdate: nil,
            is_hof: false,
            hof_year: nil,
            heat_score: 0.24, heat_tier: "red_hot", heat_updated: nil,
            is_pitcher: nil,
            bdl_id: nil
        ))
    }
}



// MARK: - Postseason career (Career tab switch, rounds sheet)

/// Career tab scope. The switch appears only when the side being shown has a
/// postseason (`/players/{id}/postseason`); otherwise it is never offered.
enum CareerScope: String, CaseIterable, Identifiable {
    case regular, postseason
    var id: String { rawValue }
    var label: String { self == .regular ? "Regular Season" : "Postseason" }
}

/// One postseason season's rounds, for the sheet.
enum PostseasonSheetItem: Identifiable {
    case batting(PostseasonSeasonLine<PostseasonBattingTotals>)
    case pitching(PostseasonSeasonLine<PostseasonPitchingTotals>)

    var id: String {
        switch self {
        case .batting(let s):  return "bat-\(s.season)"
        case .pitching(let s): return "pit-\(s.season)"
        }
    }
}

/// Frozen pane of the postseason tables: Year + Age + Team, the regular
/// table's pane at the regular table's widths.
private let postseasonFrozenWidth: CGFloat = 12 + (BattingCareerColumn.year + 4) + (BattingCareerColumn.age + 4)
    + 4 + (BattingCareerColumn.team + 4)

/// The player's birth date, for the Age column — the regular table's inputs.
struct PostseasonBirth {
    let year: Int?
    let month: Int?
    let day: Int?
}

/// The postseason career table, batting: the regular table's look — frozen
/// Year/Team pane, scrolling stat columns at the same widths, the same
/// formatters — with only the columns a postseason has. A row opens that
/// season's rounds.
private struct PostseasonBattingTable: View {
    let side: PostseasonSide<PostseasonBattingTotals>
    let birth: PostseasonBirth
    let onTapSeason: (PostseasonSeasonLine<PostseasonBattingTotals>) -> Void

    private typealias C = BattingCareerColumn
    private static let columns: [(String, CGFloat)] = [
        ("G", C.g), ("PA", C.pa), ("AB", C.ab), ("R", C.r), ("H", C.h), ("2B", C.doubles),
        ("3B", C.triples), ("HR", C.hr), ("RBI", C.rbi), ("SB", C.sb), ("BB", C.bb), ("SO", C.so),
        ("AVG", C.ba), ("OBP", C.obp), ("SLG", C.slg), ("OPS", C.ops),
    ]

    private func values(_ t: PostseasonBattingTotals) -> [String] {
        [formatCount(t.G), formatCount(t.PA), formatCount(t.AB), formatCount(t.R), formatCount(t.H),
         formatCount(t.doubles), formatCount(t.triples), formatCount(t.HR), formatCount(t.RBI),
         formatCount(t.SB), formatCount(t.BB), formatCount(t.SO),
         format3(t.AVG), format3(t.OBP), format3(t.SLG), format3(t.OPS)]
    }

    var body: some View {
        PostseasonTableFrame(
            seasons: side.seasons.map { ($0.season, $0.team, values($0.totals)) },
            career: values(side.career),
            columns: Self.columns,
            birth: birth,
            onTap: { i in onTapSeason(side.seasons[i]) })
    }
}

private struct PostseasonPitchingTable: View {
    let side: PostseasonSide<PostseasonPitchingTotals>
    let birth: PostseasonBirth
    let onTapSeason: (PostseasonSeasonLine<PostseasonPitchingTotals>) -> Void

    private typealias C = PitchingCareerColumn
    private static let columns: [(String, CGFloat)] = [
        ("G", C.g), ("GS", C.gs), ("W", C.w), ("L", C.l), ("SV", C.sv), ("IP", C.ip), ("H", C.h),
        ("R", C.r), ("ER", C.er), ("HR", C.hr), ("BB", C.bb), ("SO", C.so), ("ERA", C.era), ("WHIP", C.whip),
    ]

    private func values(_ t: PostseasonPitchingTotals) -> [String] {
        [formatCount(t.G), formatCount(t.GS), formatCount(t.W), formatCount(t.L), formatCount(t.SV),
         formatIP(t.inningsDecimal), formatCount(t.H), formatCount(t.R), formatCount(t.ER),
         formatCount(t.HR), formatCount(t.BB), formatCount(t.SO), format2(t.ERA), format2(t.WHIP)]
    }

    var body: some View {
        PostseasonTableFrame(
            seasons: side.seasons.map { ($0.season, $0.team, values($0.totals)) },
            career: values(side.career),
            columns: Self.columns,
            birth: birth,
            onTap: { i in onTapSeason(side.seasons[i]) })
    }
}

/// The shared frame of both postseason tables.
private struct PostseasonTableFrame: View {
    let seasons: [(year: Int, team: String, values: [String])]
    let career: [String]
    let columns: [(String, CGFloat)]
    let birth: PostseasonBirth
    let onTap: (Int) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize { largeText } else { table }
    }

    private func cells(_ v: [String]) -> [StatCell] { zip(columns, v).map { ($0.0, $1) } }

    private var largeText: some View {
        LargeTextStatTable(rows: seasons.enumerated().map { i, s in
            .init(id: i, name: "\(s.year) · \(displayTeamCode(s.team, season: s.year))",
                  detail: "Age " + formatAge(seasonYear: s.year, birthYear: birth.year, birthMonth: birth.month, birthDay: birth.day),
                  cells: cells(s.values), onTap: { onTap(i) }, numbersAction: ("Shows its series", { onTap(i) }))
        } + [.init(id: -1, name: "Career", detail: nil, cells: cells(career))])
        .padding(14)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private var table: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                frozenRow(year: "Year", age: "Age", team: "Team", header: true).accessibilityHidden(true)
                Divider()
                ForEach(Array(seasons.enumerated()), id: \.offset) { i, s in
                    frozenRow(year: String(s.year),
                              age: formatAge(seasonYear: s.year, birthYear: birth.year,
                                             birthMonth: birth.month, birthDay: birth.day),
                              team: displayTeamCode(s.team, season: s.year), header: false)
                        .contentShape(Rectangle())
                        .onTapGesture { onTap(i) }
                        .accessibilityElement(children: .ignore)
                        .spokenLabel("\(String(s.year)), \(SpokenStats.club(s.team))", SpokenStats.line(cells(s.values)))
                        .accessibilityHint("Shows its series")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { onTap(i) }
                    if i != seasons.count - 1 { Divider().opacity(0.4) }
                }
                Divider()
                frozenRow(year: "Career", age: "", team: "", header: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.systemGray5).opacity(0.7))
                    .spokenRow("Career", SpokenStats.line(cells(career)))
            }
            .frame(width: postseasonFrozenWidth)
            .background(Rectangle().fill(.ultraThinMaterial).shadow(color: .black.opacity(0.08), radius: 4, x: 2, y: 0))
            .zIndex(1)

            FilledColumns(columns: columns.map(\.1).reduce(0, +), padding: CGFloat(columns.count) * 4 + 12) {
                VStack(spacing: 0) {
                    statRow(columns.map(\.0), header: true)
                    Divider()
                    ForEach(Array(seasons.enumerated()), id: \.offset) { i, s in
                        statRow(s.values, header: false)
                            .contentShape(Rectangle())
                            .onTapGesture { onTap(i) }
                        if i != seasons.count - 1 { Divider().opacity(0.4) }
                    }
                    Divider()
                    statRow(career, header: true)
                        .background(Color(.systemGray5).opacity(0.7))
                }
            }
            .accessibilityHidden(true)      // read with each year
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16))   // the frozen column's square corners
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func frozenRow(year: String, age: String, team: String, header: Bool) -> some View {
        HStack(spacing: 0) {
            Text(year)
                .frame(width: BattingCareerColumn.year, alignment: .leading)
                .padding(.horizontal, 2)
            Text(age)
                .frame(width: BattingCareerColumn.age, alignment: .trailing)
                .monospacedDigit()
                .padding(.horizontal, 2)
            Color.clear.frame(width: 4)
            Text(team)
                .lineLimit(1)
                .frame(width: BattingCareerColumn.team, alignment: .leading)
                .padding(.horizontal, 2)
        }
        .font(.system(size: header ? 9.5 : 11, weight: header ? .semibold : .regular))
        .foregroundStyle(header && year == "Year" ? .secondary : .primary)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.leading, 12)
        .frame(height: 28)
    }

    private func statRow(_ values: [String], header: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(zip(values, columns).enumerated()), id: \.offset) { _, pair in
                Text(pair.0)
                    .columnWidth(pair.1.1, alignment: .trailing)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 2)
            }
        }
        .font(.system(size: 11, weight: header ? .semibold : .regular))
        .foregroundStyle(header && values == columns.map(\.0) ? .secondary : .primary)
        .padding(.trailing, 12)
        .frame(height: 28)
    }
}

/// One postseason season, round by round: opponent, series result, his line.
struct PostseasonSeasonSheet: View {
    let item: PostseasonSheetItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                switch item {
                case .batting(let s):
                    Section {
                        ForEach(s.rounds) { r in
                            roundRow(r.roundName, r.opponentName ?? r.opponent, r.series, battingLine(r.totals))
                        }
                    } header: {
                        Text(s.teamName ?? s.team)
                    } footer: {
                        Text("Season: \(battingLine(s.totals))")
                    }
                case .pitching(let s):
                    Section {
                        ForEach(s.rounds) { r in
                            roundRow(r.roundName, r.opponentName ?? r.opponent, r.series, pitchingLine(r.totals))
                        }
                    } header: {
                        Text(s.teamName ?? s.team)
                    } footer: {
                        Text("Season: \(pitchingLine(s.totals))")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var title: String {
        switch item {
        case .batting(let s):  return "\(String(s.season)) Postseason"
        case .pitching(let s): return "\(String(s.season)) Postseason"
        }
    }

    /// One Text per line: an HStack of Texts breaks mid-word at AX sizes.
    private func roundRow(_ round: String, _ opponent: String, _ series: PostseasonRoundSeries,
                          _ line: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(round) vs \(opponent)")
                .font(.subheadline.weight(.semibold))
            Text(series.summary)
                .font(.caption)
                .foregroundStyle(series.won == nil ? Color.accentColor : .secondary)
            Text(line)
                .font(.caption)
                .monospacedDigit()
        }
        .padding(.vertical, 2)
    }

    private func battingLine(_ t: PostseasonBattingTotals) -> String {
        "\(t.G) G · \(t.H)-for-\(t.AB) · \(t.HR) HR · \(t.RBI) RBI · \(t.BB) BB · \(t.SO) SO · "
            + "\(format3(t.AVG))/\(format3(t.OBP))/\(format3(t.SLG))"
    }

    private func pitchingLine(_ t: PostseasonPitchingTotals) -> String {
        "\(t.G) G · \(t.IP) IP · \(t.W)-\(t.L)" + (t.SV > 0 ? " · \(t.SV) SV" : "")
            + " · \(t.ER) ER · \(t.SO) SO · \(t.BB) BB · \(format2(t.ERA)) ERA"
    }
}
