import SwiftUI

/// The viewer pane: image container, key/hover handlers, and all
/// overlays anchored to the viewer (toolbar, slider, volume cards).
/// Owns nothing — the parent passes a hover-binding for toolbar reveal and
/// a `requestFocus` callback so child actions can return keyboard focus to
/// the viewer.
struct ViewerArea: View {
    @Environment(ReaderViewModel.self) private var viewModel
    @Environment(ViewerController.self) private var viewerController
    @Binding var toolbarVisible: Bool
    let toolbarShown: Bool
    let requestFocus: () -> Void
    let focusBinding: FocusState<Bool>.Binding

    private let revealZoneHeight: CGFloat = 80

    var body: some View {
        GeometryReader { geo in
            ViewerContainer(
                images: viewModel.currentImages,
                direction: viewModel.effectiveDirection,
                fitMode: viewModel.fitMode,
                layout: viewModel.layout,
                pageIndex: viewModel.currentPageIndex,
                hasSource: viewModel.hasSource,
                identity: viewerIdentity,
                seriesIdentity: viewModel.seriesIdentity,
                onPageIndexChanged: { idx in viewModel.setCurrentPageFromScroll(idx) },
                onVisibleRangeChanged: { range in viewModel.setVisibleRange(range) },
                autoFitOnResize: viewModel.autoFitOnResize,
                wheelPageTurn: viewModel.wheelPageTurn,
                // Same semantic actions as the arrow keys, so wheel turns
                // honor RTL and the end-of-volume / prev-volume cards.
                onWheelPageTurn: { direction in
                    switch direction {
                    case .forward: viewModel.advanceForward()
                    case .backward: viewModel.goBackward()
                    }
                },
                viewerController: viewerController,
                translationPages: viewModel.translationOverlayPages,
                showsTranslation: viewModel.translationOverlayVisible,
                isEditingTranslation: viewModel.isEditingTranslations,
                onTranslationEdit: { viewModel.applyTranslationEdit($0) }
            )
            .overlay(alignment: .top) {
                TitleBarPassthrough(systemSettings: viewModel.dependencies.systemSettings)
                    .frame(height: 28)
                    .ignoresSafeArea(edges: .top)
            }
            .overlay(alignment: .top) { ReaderToolbarOverlay(shown: toolbarShown) }
            .overlay(alignment: .bottom) { ReaderSliderOverlay(shown: toolbarShown) }
            // Above the slider so both can show at once.
            .overlay(alignment: .bottom) {
                VStack(spacing: PanelySpacing.xs) {
                    BackgroundTranslationsIndicator()
                    TranslationProgressHUD()
                    TranslationEditBar()
                }
                .padding(.bottom, 76)
                .animation(PanelyMotion.uiReveal, value: viewModel.translation.phase)
                .animation(PanelyMotion.uiReveal, value: viewModel.translationManager.backgroundJobs.count)
                .animation(PanelyMotion.uiReveal, value: viewModel.translationExports.activeJobs.count)
                .animation(PanelyMotion.uiReveal, value: viewModel.isEditingTranslations)
            }
            .overlay(alignment: .bottom) { EndOfVolumeCardOverlay(requestFocus: requestFocus) }
            .overlay(alignment: .top) { PreviousVolumeCardOverlay(requestFocus: requestFocus) }
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let isTop = location.y < revealZoneHeight
                    let isBottom = location.y > geo.size.height - revealZoneHeight
                    toolbarVisible = isTop || isBottom
                case .ended:
                    toolbarVisible = false
                }
            }
            .focusable()
            .focused(focusBinding)
            .focusEffectDisabled()
            .onKeyPress(.leftArrow) {
                viewModel.effectiveDirection.isRTL ? viewModel.advanceForward() : viewModel.goBackward()
                return .handled
            }
            .onKeyPress(.rightArrow) {
                viewModel.effectiveDirection.isRTL ? viewModel.goBackward() : viewModel.advanceForward()
                return .handled
            }
            .onKeyPress(.space) {
                viewModel.advanceForward()
                return .handled
            }
            // Bare brackets step between books in the folder. Modified presses
            // fall through to the menu (`⌘[`/`⌘]` volumes, `⇧⌘[`/`⇧⌘]` bookmarks).
            // `.down` only — a held key shouldn't machine-gun through a series.
            .onKeyPress(keys: ["[", "]"], phases: .down) { press in
                guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else {
                    return .ignored
                }
                if press.key == "[" {
                    viewModel.stepToPreviousVolume()
                } else {
                    viewModel.stepToNextVolume()
                }
                return .handled
            }
            .onKeyPress(.escape) {
                if viewModel.isEditingTranslations {
                    viewModel.setEditingTranslations(false)
                    return .handled
                }
                if viewModel.sidebarOverlayVisible {
                    viewModel.dismissSidebarOverlay()
                    return .handled
                }
                if viewModel.dismissVolumeCard() {
                    return .handled
                }
                return .ignored
            }
            .onAppear { requestFocus() }
            .onChange(of: viewModel.currentSourceURL) { _, _ in
                requestFocus()
            }
        }
    }

    /// Identity changes ONLY when the source changes — that's what triggers
    /// force-reset of magnification (a new book legitimately resets fit).
    /// Layout-driven stack rebuilds happen automatically inside
    /// ImageStackView.setImages (count + axis comparison), no need to encode
    /// the layout here. Including it would otherwise override the lock and
    /// defeat user-zoom preservation.
    private var viewerIdentity: String {
        viewModel.currentSourceURL?.path ?? ""
    }
}
