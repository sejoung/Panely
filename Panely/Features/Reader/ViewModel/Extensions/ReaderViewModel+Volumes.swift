import Foundation

/// Why a volume step didn't happen. Surfaced in the status banner so a
/// keypress that can't go anywhere still answers the user instead of
/// silently doing nothing.
enum VolumeNavigationNotice: Equatable {
    /// The book was opened on its own, so its folder is unreadable. The
    /// banner offers the folder grant that unlocks stepping.
    case needsFolderAccess
    case noNextVolume
    case noPreviousVolume

    var message: String {
        switch self {
        case .needsFolderAccess:
            String(localized: "Panely can only see this one book. Allow access to its folder to move between the books in it.", bundle: .localized)
        case .noNextVolume:
            String(localized: "This is the last book in the folder.", bundle: .localized)
        case .noPreviousVolume:
            String(localized: "This is the first book in the folder.", bundle: .localized)
        }
    }
}

/// Volume / sibling navigation: counter labels, prev/next sibling stepping,
/// and the end- and start-of-volume card decisions. Reads `siblings` and
/// `currentSourceURL` from the viewmodel; drives `load(url:knownSiblings:intent:)`
/// for the actual book switch.
extension ReaderViewModel {

    // MARK: - Sibling lookup

    var hasMultipleVolumes: Bool { siblings.count > 1 }

    var canGoPreviousVolume: Bool {
        guard let idx = currentSiblingIndex else { return false }
        return idx > 0
    }

    var canGoNextVolume: Bool {
        guard let idx = currentSiblingIndex else { return false }
        return idx + 1 < siblings.count
    }

    // MARK: - Counter labels

    var volumeCounterLabel: String? {
        guard hasMultipleVolumes, let idx = currentSiblingIndex else { return nil }
        return String(localized: "Vol \(idx + 1) / \(siblings.count)", bundle: .localized)
    }

    var combinedCounterLabel: String {
        guard let vol = volumeCounterLabel else { return pageCounterLabel }
        return "\(vol) · \(pageCounterLabel)"
    }

    /// Volumes to surface as a dedicated sidebar section. Only populated for
    /// zip-in-zip (when the volumes live inside `tempDir` and are not visible
    /// in the Files tree). For folder/cbz series the volumes already appear
    /// in the tree under the parent folder, so a separate section would just
    /// duplicate what's already on screen.
    var sidebarVolumes: [URL] {
        guard hasMultipleVolumes, tempDir.isActive else { return [] }
        return siblings
    }

    // MARK: - Stepping between volumes

    func nextVolume() {
        guard canGoNextVolume, let idx = currentSiblingIndex else { return }
        let target = siblings[idx + 1]
        let preservedSiblings = siblings
        AppLog.info(
            .load,
            "Next volume requested",
            metadata: ["target": "\(DiagnosticRedactor.describe(target))"]
        )
        recordVolumeRecent(target)
        Task {
            await load(
                url: target,
                knownSiblings: preservedSiblings,
                intent: .nextVolumeFromEnd
            )
        }
    }

    func previousVolume() {
        guard canGoPreviousVolume, let idx = currentSiblingIndex else { return }
        let target = siblings[idx - 1]
        let preservedSiblings = siblings
        AppLog.info(
            .load,
            "Previous volume requested",
            metadata: ["target": "\(DiagnosticRedactor.describe(target))"]
        )
        recordVolumeRecent(target)
        Task { await load(url: target, knownSiblings: preservedSiblings, intent: .previousVolume) }
    }

    // MARK: - Explicit volume stepping (`[` / `]`, toolbar, Go menu)

    /// True when the open book has no neighbours *because its folder can't be
    /// read* — as opposed to genuinely being alone. Volume controls stay
    /// available in this state so using one can offer the folder grant.
    var volumeNavigationNeedsFolderAccess: Bool {
        hasSource && !hasMultipleVolumes && siblingFolderUnreadable
    }

    var canStepToPreviousVolume: Bool {
        canGoPreviousVolume || volumeNavigationNeedsFolderAccess
    }

    var canStepToNextVolume: Bool {
        canGoNextVolume || volumeNavigationNeedsFolderAccess
    }

    /// Go to the next sibling, or say why not. Unlike `nextVolume()` (which
    /// silently no-ops) this is for a direct "next book" request, where
    /// nothing happening reads as the feature being missing.
    func stepToNextVolume() {
        if canGoNextVolume {
            nextVolume()
        } else if hasSource {
            presentVolumeNotice(volumeNavigationNeedsFolderAccess ? .needsFolderAccess : .noNextVolume)
        }
    }

    func stepToPreviousVolume() {
        if canGoPreviousVolume {
            previousVolume()
        } else if hasSource {
            presentVolumeNotice(volumeNavigationNeedsFolderAccess ? .needsFolderAccess : .noPreviousVolume)
        }
    }

    private func presentVolumeNotice(_ notice: VolumeNavigationNotice) {
        AppLog.info(.reader, "Volume step unavailable", metadata: ["reason": "\(notice)"])
        volumeNotice = notice
        volumeNoticeDismissTask?.cancel()
        // The folder prompt carries an action, so it stays until answered;
        // the "no more books" notes are just an acknowledgement.
        guard notice != .needsFolderAccess else { return }
        volumeNoticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.volumeNotice = nil
        }
    }

    func dismissVolumeNotice() {
        volumeNoticeDismissTask?.cancel()
        volumeNoticeDismissTask = nil
        if volumeNotice != nil {
            volumeNotice = nil
        }
    }

    /// Volume navigation opens a sibling book, so it should land in Recents
    /// just like a tree click or Open… — that's what keeps the "Continue
    /// Reading" suggestion (and the Recents menu) tracking a read-by-volume
    /// session. Skipped for zip-in-zip: those volumes live in the temp
    /// extraction dir, whose bookmark wouldn't resolve next launch, and the
    /// outer archive is already the recent entry.
    private func recordVolumeRecent(_ url: URL) {
        guard !tempDir.isActive else { return }
        recentItems.recordInBackground(url, title: displayTitle(for: url))
    }

    // MARK: - End-of-volume card

    /// True when the user is on the final page/spread — i.e., when `next()`
    /// would no-op. Mirrors `next()`'s guard exactly so the card appears
    /// precisely when forward navigation runs out, in both paged and vertical
    /// layouts.
    var isAtLastPage: Bool {
        let count = source.pageCount
        guard count > 0 else { return false }
        return SpreadCalculator.nextStart(
            from: currentPageIndex,
            pageCount: count,
            step: navigationStep,
            coverAlone: spreadCoverAlone
        ) == nil
    }

    /// Drives the end-of-volume card. Visible only when there's a next sibling
    /// to advance to — last volume in a series shows nothing rather than a
    /// "completion" toast (kept simple for v1).
    var showsEndOfVolumeCard: Bool {
        isAtLastPage && canGoNextVolume && !endOfVolumeCardDismissed
    }

    /// Close whichever volume card is up so the page under it can be read.
    /// Returns false when there was nothing to close.
    @discardableResult
    func dismissVolumeCard() -> Bool {
        guard showsEndOfVolumeCard || showsPreviousVolumeCard else { return false }
        if showsEndOfVolumeCard {
            endOfVolumeCardDismissed = true
        }
        wantsPreviousVolumePrompt = false
        return true
    }

    /// Filename (no extension) of the next sibling. Used as the card's
    /// preview label so users see *which* volume they'd advance to.
    var nextVolumeDisplayName: String? {
        guard canGoNextVolume, let idx = currentSiblingIndex else { return nil }
        return siblings[idx + 1].deletingPathExtension().lastPathComponent
    }

    /// Restart the current volume from page 1. Used by the card's secondary
    /// action so users can re-read without picking from the slider.
    func restartCurrentVolume() {
        if let currentSourceURL, totalPages > 0 {
            let keys = PositionKey.keys(
                for: currentSourceURL,
                opened: openedSourceURL,
                tempRoot: tempDir.url
            )
            readingProgress.resetCompletion(
                forKey: keys.primary,
                fileIdentityKey: keys.fileIdentity,
                page: 0,
                total: totalPages
            )
        }
        jump(toPageNumber: 1)
    }

    // MARK: - Previous-volume card

    /// Drives the previous-volume card. Asymmetric vs `showsEndOfVolumeCard`
    /// on purpose: that card auto-appears whenever you're at the last page,
    /// but this one only surfaces after the user has signaled intent (via
    /// `goBackward()`). Otherwise opening Vol N (which lands on page 0 on
    /// first read) would noisily prompt about Vol N-1 every time.
    var showsPreviousVolumeCard: Bool {
        wantsPreviousVolumePrompt && canGoPreviousVolume
    }

    /// Filename (no extension) of the previous sibling.
    var previousVolumeDisplayName: String? {
        guard canGoPreviousVolume, let idx = currentSiblingIndex else { return nil }
        return siblings[idx - 1].deletingPathExtension().lastPathComponent
    }
}
