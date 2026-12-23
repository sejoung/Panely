import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Main-actor-isolated, `@Observable` store for the reader feature.
///
/// Composition over inheritance: state and persistence that don't depend on
/// the open book live in dedicated collaborators, so this class only carries
/// the navigation/source plumbing that genuinely belongs together:
///
/// - `ReaderPreferences` — **owns all UI/chrome state** (layout, direction,
///   fit, sidebar/toolbar pin, thumbnail visibility). Persists each via
///   `UserDefaults` on assignment.
/// - `ReaderPositionStore` — debounced per-book page memory + key derivation.
/// - `ReaderImageLoader` — cache, lazy window, preload, paged refresh.
/// - `ReaderTempDirectory` — zip-in-zip extraction lifecycle.
/// - `ReaderViewModel+Source` — open entry points, library root, scope helpers.
/// - `ReaderViewModel+LoadPipeline` — the `load(url:)` state machine.
/// - `ReaderViewModel+Navigation` — page stepping, chrome toggles, jumps.
/// - `ReaderViewModel+ImageLoading` — thin facade over `imageLoader`.
/// - `ReaderViewModel+Volumes` — sibling-volume counters, prev/next volume
///   prompts/actions, and the "can't step" notice.
/// - `ReaderViewModel+ReadingProgress` — sidebar badges and Continue Reading
///   suggestion/opening.
/// - `ReaderViewModel+Bookmarks` — favorites + per-page bookmarks.
/// - `ReaderViewModel+Toolbar` — toolbar state/actions wiring.
/// - `ReaderViewModel+Cache` — extraction-cache management.
/// - `ReaderViewModel+Translation` — experimental translation assist wiring.
///
/// **State separation:** domain state lives directly on this class (`source`,
/// `currentPageIndex`, `siblings`, error/loading flags). UI state lives on
/// `ReaderPreferences`. The forwarding computed properties below (`layout`,
/// `direction`, …) preserve a stable view-facing API; `@Observable` tracks
/// through them so views never need to know about the collaborator. The
/// `layout` setter additionally calls `handleLayoutChange` to refresh images
/// — see `ReaderViewModel+ImageLoading`.
@Observable
@MainActor
final class ReaderViewModel {
    static let maxPageFileWatchCount = 128

    // MARK: - Collaborators

    let preferences: ReaderPreferences
    let positions: ReaderPositionStore
    let readingProgress: ReadingProgressStore
    let lastLibraryRoot: LastLibraryRootStore
    let imageLoader = ReaderImageLoader()
    let tempDir: ReaderTempDirectory
    let libraryScope: ReaderLibraryScope
    let dependencies: AppDependencies
    let recentItems: RecentItemsStore
    let favorites: FavoritesStore
    let pageBookmarks: PageBookmarksStore
    /// Per-series override of direction/layout/fitMode. The effective value the
    /// reader uses is `seriesPreferences ?? preferences` (global) — applied on
    /// load via `applySeriesPreferences`, written through on every change.
    let seriesPreferences: ReaderSeriesPreferencesStore
    let makeSourceChangeMonitor: @MainActor () -> any SourceChangeMonitoring
    let makeLibraryDirectoryWatcher: @MainActor () -> any LibraryDirectoryWatching
    let libraryAutoRefreshEnabled: Bool
    let filePicker: any FilePicking
    let localization: AppLocalization
    /// Experimental translation assist: one job per book, kept running in the
    /// background when another book is opened (see `ReaderViewModel+Translation`).
    let translationManager: TranslationManager
    /// The reader's balloon edits for the open book, laid over every language.
    let translationEdits: TranslationEdits
    /// Translated copies of books being written, and the finished ones
    /// (see `ReaderViewModel+TranslationExport`).
    let translationExports: TranslationExportManager
    /// The export sheet's subject while it's up.
    var translationExportRequest: TranslationExportRequest?
    /// The AI chat sheet's subject while it's up (`ReaderViewModel+AIChat`).
    var aiChatRequest: AIChatRequest?
    /// The balloons last copied for the AI chat, to map its reply back.
    @ObservationIgnored var aiChatLines: [AIChatExchange.Line] = []
    /// What the last reply changed, to undo it.
    var aiChatUndo: [AIChatUndoEntry]?
    /// What translation getters read on every render keep between renders
    /// (`ReaderViewModel+Translation`).
    @ObservationIgnored var translationMemo = TranslationMemo()
    /// Balloon edit mode: edited balloons are marked, hidden ones show as
    /// outlines, and a balloon's popover offers its edits. Off = reading,
    /// with nothing on the page but the translation.
    var isEditingTranslations = false
    /// Edit mode was entered to add a balloon ("Add a Balloon Here…"): the
    /// edit bar says to drag over the text until one is added.
    var isAddingTranslationBalloon = false
    /// The Settings tab shown next time Settings opens (the translation panel
    /// opens it on Experimental).
    var settingsTab: SettingsTab = .general

    // MARK: - Source state

    var source: ComicSource = .empty {
        didSet { translationSourceDidChange() }
    }
    var currentPageIndex: Int = 0 {
        didSet {
            savePosition()
            translation.setFocus(currentPageIndex)
            // Any page-change clears the "show prev-volume card" cue. The
            // backward path re-sets it immediately after the assignment when
            // landing on page 0, so we don't lose intent there.
            wantsPreviousVolumePrompt = false
            // Only a real page change brings a dismissed card back: vertical
            // scrolling can reassign the same index.
            if currentPageIndex != oldValue {
                endOfVolumeCardDismissed = false
            }
        }
    }
    var errorMessage: String?
    /// Set when a bookmark-backed Continue/Open Recent item cannot currently
    /// be reached. Drives the status banner's explicit removal action.
    var unavailableRecentItem: RecentItem?
    /// Child-volume progress under an available container folder can become
    /// stale independently of the folder bookmark. Refreshed off the render
    /// path and consulted when building the Continue Reading suggestion.
    var unavailableContinueReadingKeys: Set<String> = []
    var continueReadingAvailabilityRefreshGeneration = 0
    /// Memo for `continueReadingSuggestion` / `readingBadge(for:)`. Both are
    /// read from SwiftUI `body` on every page turn and would otherwise redo
    /// file-identity stats and full progress-key scans on the main thread.
    @ObservationIgnored var continueReadingMemo: ContinueReadingMemo?
    @ObservationIgnored var readingBadgeKeyMemo = ReadingBadgeKeyMemo()
    /// File identities of the sidebar's rows and of Continue Reading's books,
    /// stat'ed off the main thread. Each revision is bumped when an arriving
    /// identity changes what its reader shows.
    ///
    /// Both stat through a new `URL`: an instance caches resource values until
    /// the next run-loop turn, which a background thread never gets, so a
    /// re-lookup through the same one would keep a replaced file's old identity.
    @ObservationIgnored let badgeIdentities = OffMainLookup<BadgeIdentityRequest, String> {
        PositionKey.keys(
            for: URL(fileURLWithPath: $0.url.path),
            opened: $0.opened.map { URL(fileURLWithPath: $0.path) },
            tempRoot: $0.tempRoot
        ).fileIdentity
    }
    @ObservationIgnored let continueReadingIdentities = OffMainLookup<URL, String> {
        PositionKey.fileIdentity(for: URL(fileURLWithPath: $0.path))
    }
    @ObservationIgnored var translationWarmupHandled = false
    var readingBadgeIdentityRevision = 0
    var continueReadingIdentityRevision = 0
    /// Which progress keys belong to which recent source — the part of the
    /// Continue Reading scan that a page turn can't change.
    @ObservationIgnored var continueReadingIndexMemo: ContinueReadingIndexMemo?
    /// The open book's position keys, derived once per load instead of per
    /// page change (see `ReaderViewModel+Source.persistPosition`).
    @ObservationIgnored var currentPositionKeysMemo: CurrentPositionKeysMemo?
    var isLoading: Bool = false
    var loadingMessage: String = ""

    var currentSourceURL: URL? {
        didSet { updateCurrentSiblingIndex() }
    }
    var pendingSourceURL: URL?
    var siblings: [URL] = [] {
        didSet { updateCurrentSiblingIndex() }
    }
    /// The open book's place in `siblings`. Stored rather than searched for:
    /// the slider and the toolbar read it (through their volume counters and
    /// buttons) on every page turn, and a flat library can have thousands of
    /// siblings. Only the two properties above can change it.
    private(set) var currentSiblingIndex: Int?
    /// True when the open book's folder can't be listed — it was opened on
    /// its own, so the sandbox grant covers just that file. Volume stepping
    /// then needs a folder grant before it can find the neighbours.
    var siblingFolderUnreadable = false
    /// Transient feedback for a volume step that couldn't happen (no
    /// neighbour, or the folder isn't readable yet). Shown in the status
    /// banner; cleared on a timer, by the next load, or on dismissal.
    var volumeNotice: VolumeNavigationNotice?
    @ObservationIgnored var volumeNoticeDismissTask: Task<Void, Never>?
    /// The in-flight paged-mode spread refresh. Each page change cancels the
    /// previous one so a slider scrub decodes only the spread it lands on.
    @ObservationIgnored var pagedRefreshTask: Task<Void, Never>?
    var sourceRenderRevision: Int = 0
    var sourceChangedOnDisk: Bool = false
    var sourceChangeMessage: String?
    var sourceChangeMonitor: (any SourceChangeMonitoring)?

    /// Recursive watcher on the current library root. Bumps `libraryRefreshToken`
    /// when files appear/disappear on disk so the sidebar tree auto-refreshes.
    /// `watchedLibraryRootURL` records what it's currently pointed at so
    /// `syncLibraryWatcher()` can skip redundant restarts.
    var libraryDirectoryWatcher: (any LibraryDirectoryWatching)?
    var watchedLibraryRootURL: URL?

    /// Coalesces FSEvents-driven tree refreshes. The delay is intentionally
    /// **longer than the FSEvents stream latency** so a busy or cloud-synced
    /// library root (whose daemon writes continuously) keeps resetting the
    /// timer and never fires — breaking the refresh→rescan→event feedback that
    /// otherwise pegs the main thread. A folder that settles gets one refresh.
    /// The manual refresh button bypasses this and calls `refreshLibraryTree`
    /// directly.
    let libraryRefreshDebouncer = Debouncer(delay: .milliseconds(1500))

    /// One-press cue for advancing to the previous volume from page 0.
    /// Set by `goBackward()` (either when arriving at 0 from a higher page,
    /// or on an explicit backward press at 0). Cleared by any page change
    /// (`currentPageIndex` didSet) and by `load(url:)`.
    var wantsPreviousVolumePrompt: Bool = false

    /// The user closed the end-of-volume card to see the page under it.
    /// Cleared by moving to another page, by `load(url:)`, and by a forward
    /// press on the last page (which brings the card back).
    var endOfVolumeCardDismissed: Bool = false

    var openedSourceURL: URL?
    /// Whether `openedSourceURL` is a directory, once a stat has said so
    /// (see `libraryRootURL`, which `body` reads).
    @ObservationIgnored var openedSourceKindMemo: (url: URL, isDirectory: Bool)?
    var libraryRefreshToken: UUID = UUID() {
        didSet {
            // A rescan means files may have been replaced on disk.
            badgeIdentities.refreshAll()
            continueReadingIdentities.refreshAll()
        }
    }
    var explicitLibraryRootURL: URL?

    /// Monotonic counter incremented at the start of every `load(url:)` call.
    /// Each in-flight load captures the value, then re-checks it after every
    /// `await`. If the counter has advanced, a newer load has started and
    /// the older one bails out without writing stale state. Without this,
    /// rapid book switches could leave the viewer showing the result of an
    /// earlier-clicked book that happened to finish loading after the later
    /// one (race in `currentImages` / `currentSourceURL` assignments).
    var loadEpoch: Int = 0

    /// Volumes the last "translate entire series" couldn't queue (archives
    /// inside archives), shown in the translation panel.
    var seriesTranslationSkipped: [String] = []

    /// The Files tree. Lives here, not in the sidebar view: the overlay
    /// sidebar is mounted per reveal, and a model owned by the view would be
    /// rebuilt each time — blank tree, full rescan, expansion lost.
    @ObservationIgnored let librarySidebarModel = LibrarySidebarModel()
    /// Identifies an open request that does async work before its `load` (see
    /// `beginOpenRequest`).
    @ObservationIgnored var openRequestGeneration = 0
    /// The toolbar's language menus, kept between renders
    /// (`ReaderViewModel+Toolbar`).
    @ObservationIgnored var toolbarLanguagesMemo: ToolbarLanguagesMemo?

    // MARK: - UI-state forwarding to `ReaderPreferences`
    //
    // These properties keep the historical `viewModel.layout` / `.direction`
    // / … API at view callsites. `ReaderPreferences` is the actual source of
    // truth (and the persistence layer); changes flow through these setters.
    // The `layout` setter additionally triggers `handleLayoutChange` so an
    // image refresh and page-index snap happen on the same call.

    // The direction/layout/fitMode setters write through to BOTH the global
    // default (`preferences`, the fallback for unseen series) and the current
    // series' override (`seriesPreferences`), so the value is remembered per
    // series while the global default also tracks the user's latest choice.
    // The series write no-ops when no book is open (empty `seriesIdentity`).
    // Load-time restore sets `preferences.*` directly (not through these
    // setters) so applying a series' remembered value never writes it back.

    var layout: PageLayout {
        get { preferences.layout }
        set {
            let oldValue = preferences.layout
            preferences.layout = newValue
            seriesPreferences.setLayout(newValue, forSeries: seriesIdentity)
            if oldValue != newValue {
                handleLayoutChange(from: oldValue)
                // Paged ↔ vertical changes how pages are read (page vs strip).
                if oldValue.isContinuous != newValue.isContinuous {
                    reloadTranslations()
                }
            }
        }
    }

    var direction: ReadingDirection {
        get { preferences.direction }
        set {
            preferences.direction = newValue
            seriesPreferences.setDirection(newValue, forSeries: seriesIdentity)
        }
    }

    var fitMode: FitMode {
        get { preferences.fitMode }
        set {
            preferences.fitMode = newValue
            seriesPreferences.setFitMode(newValue, forSeries: seriesIdentity)
        }
    }

    var autoFitOnResize: Bool {
        get { preferences.autoFitOnResize }
        set { preferences.autoFitOnResize = newValue }
    }

    var toolbarPinned: Bool {
        get { preferences.toolbarPinned }
        set { preferences.toolbarPinned = newValue }
    }

    var thumbnailSidebarVisible: Bool {
        get { preferences.thumbnailSidebarVisible }
        set { preferences.thumbnailSidebarVisible = newValue }
    }

    /// User preference for standalone-cover spread pairing. Persisted; the
    /// re-align-and-refresh side effects live in `toggleDoublePageCoverAlone()`
    /// (this plain forwarder is what the toolbar reads for its active state).
    var doublePageCoverAlone: Bool {
        get { preferences.doublePageCoverAlone }
        set { preferences.doublePageCoverAlone = newValue }
    }

    /// Whether a cold launch reopens the last browsed library folder. Settings
    /// binds to this; `restoreLastLibraryRootIfNeeded()` honors it.
    var reopenLastFolderOnLaunch: Bool {
        get { preferences.reopenLastFolderOnLaunch }
        set { preferences.reopenLastFolderOnLaunch = newValue }
    }

    /// Paged layouts: plain scroll turns the page at the content edge. The
    /// View menu toggles it; `ViewerArea` feeds it into the AppKit scroller.
    var wheelPageTurn: Bool {
        get { preferences.wheelPageTurn }
        set { preferences.wheelPageTurn = newValue }
    }

    /// Interface language chosen in Settings. Panely's own UI switches on
    /// assignment (through `localization`); `AppMenuLocalizer` updates the
    /// standard macOS menu titles in the same running process.
    var appLanguage: AppLanguage {
        get { preferences.appLanguage }
        set {
            preferences.appLanguage = newValue
            localization.apply(newValue)
            // An unset translation target follows the interface language.
            if preferences.translationTargetLanguage == nil {
                reloadTranslations()
            }
        }
    }

    /// The folder a cold launch would reopen, resolved read-only for display in
    /// Settings (`nil` when nothing is remembered or it no longer resolves).
    var rememberedLibraryRoot: URL? { lastLibraryRoot.peek() }

    /// True when a last-folder bookmark is stored — gates the "Forget" action.
    var hasRememberedLibraryRoot: Bool { lastLibraryRoot.hasSavedRoot }

    /// Drop the saved last-folder bookmark so the next cold launch starts empty.
    /// One-shot: opening another folder will remember it again. Independent of
    /// `reopenLastFolderOnLaunch` (which governs the behavior, not the data).
    func forgetLastLibraryRoot() {
        lastLibraryRoot.clear()
        AppLog.info(.library, "Forgot last library root")
    }

    var sidebarMode: SidebarMode {
        get { preferences.sidebarMode }
        set { preferences.sidebarMode = newValue }
    }

    var sidebarVisible: Bool { sidebarMode.visible }
    var sidebarPinned: Bool { sidebarMode.pinned }
    var sidebarOverlayVisible: Bool { sidebarMode.overlayVisible }

    /// Direction used for navigation/page-ordering decisions. In continuous
    /// (vertical) layouts the user's RTL preference doesn't apply — webtoons
    /// are top-to-bottom — but the underlying `direction` is preserved so it
    /// returns once paged mode resumes.
    var effectiveDirection: ReadingDirection {
        layout.isContinuous ? .leftToRight : direction
    }

    // MARK: - Image-loader forwarding (preserves existing view API)

    var currentImages: [NSImage] {
        get { imageLoader.currentImages }
        set { imageLoader.currentImages = newValue }
    }

    var pageDimensions: [CGSize] {
        get { imageLoader.pageDimensions }
        set { imageLoader.pageDimensions = newValue }
    }

    // MARK: - Trivial derived state

    var totalPages: Int { source.pageCount }
    var hasSource: Bool { !source.isEmpty }
    var navigationStep: Int { layout.navigationStep }

    /// Whether the standalone-cover offset is *currently in effect* — only in
    /// double-page mode. All spread math (`SpreadCalculator`) takes this, so
    /// single/vertical layouts are unaffected by the preference.
    var spreadCoverAlone: Bool { layout == .double && doublePageCoverAlone }

    // MARK: - Init

    init(dependencies: AppDependencies = .live) {
        self.dependencies = dependencies
        self.preferences = dependencies.makeReaderPreferences()
        self.positions = dependencies.makeReaderPositions()
        self.readingProgress = dependencies.makeReadingProgress()
        self.lastLibraryRoot = dependencies.makeLastLibraryRoot()
        self.tempDir = dependencies.makeReaderTempDirectory()
        self.libraryScope = dependencies.makeReaderLibraryScope()
        self.recentItems = RecentItemsStore(
            bookmarks: dependencies.bookmarkResolver,
            defaults: dependencies.keyValueStore
        )
        self.favorites = FavoritesStore(
            bookmarks: dependencies.bookmarkResolver,
            defaults: dependencies.keyValueStore
        )
        self.pageBookmarks = PageBookmarksStore(defaults: dependencies.keyValueStore)
        self.seriesPreferences = ReaderSeriesPreferencesStore(defaults: dependencies.keyValueStore)
        self.makeSourceChangeMonitor = dependencies.sourceChangeMonitorFactory
        self.makeLibraryDirectoryWatcher = dependencies.libraryDirectoryWatcherFactory
        self.libraryAutoRefreshEnabled = dependencies.libraryAutoRefreshEnabled
        self.filePicker = dependencies.filePickerFactory()
        self.localization = dependencies.localization
        self.translationManager = TranslationManager(
            store: dependencies.translationStore,
            defaults: dependencies.keyValueStore,
            translator: dependencies.translator,
            model: dependencies.makeTranslationModelStore(),
            makeAnalyzer: dependencies.makePageAnalyzer
        )
        self.translationEdits = TranslationEdits(store: dependencies.translationEditStore)
        self.translationExports = TranslationExportManager(defaults: dependencies.keyValueStore)
        localization.apply(preferences.appLanguage)
        preferences.refreshAppleLanguagesOverride()

        badgeIdentities.onChange = { [weak self] request, identity in
            self?.badgeIdentityResolved(request, identity: identity)
        }
        continueReadingIdentities.onChange = { [weak self] _, _ in
            self?.continueReadingIdentityRevision &+= 1
        }
        observeAppTermination()

        // Fire-and-forget: a previous session may have crashed mid-extraction
        // and orphaned a `panely-*` temp dir. Do this off the main actor so
        // a slow tmp scan doesn't delay first paint.
        let extractionCache = dependencies.extractionCache
        Task.detached(priority: .background) {
            ReaderTempDirectory.cleanupStaleEntries(extractionCache: extractionCache)
        }
        warmUpTranslationIfNeeded()
    }

    private func updateCurrentSiblingIndex() {
        var index: Int?
        if let target = currentSourceURL?.standardizedFileURL.path {
            // Same rule as `URL.isAncestor(of:)`, with the target's path
            // standardized once instead of per sibling.
            index = siblings.firstIndex {
                let sibling = $0.standardizedFileURL.path
                return sibling == target || target.hasPrefix(sibling + "/")
            }
        }
        if currentSiblingIndex != index { currentSiblingIndex = index }
    }

    /// Flush any pending debounced save when the process is about to exit.
    /// Must be a block observer, not an async notification sequence:
    /// `terminate(_:)` posts the notification synchronously and exits without
    /// spinning the run loop again, so a Task continuation would never run and
    /// a page turn inside the debounce window before ⌘Q would be lost. With a
    /// nil queue the block runs inline on the posting (main) thread. The weak
    /// capture makes it a no-op once the VM is gone.
    ///
    /// Resigning active lands any still-debounced write too, so the stores'
    /// multi-second persistence debounce never outlives the user's session
    /// with the app in front.
    private func observeAppTermination() {
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // The pending write may belong to a book that is no longer
                // open (its load failed, or an empty folder was picked), which
                // `flushPositionImmediately` — current book only — can't reach.
                self?.flushPendingPositionWrites()
                self?.flushPositionImmediately()
                // Nothing runs after this notification, so a debounced save
                // still being encoded in the background has to land here.
                self?.flushPendingPositionWrites()
            }
        }
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.willResignActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingPositionWrites()
            }
        }
    }
}
