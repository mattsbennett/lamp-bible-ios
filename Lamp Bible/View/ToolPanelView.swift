//
//  ToolPanelView.swift
//  Lamp Bible
//
//  Created by Claude on 2024-12-27.
//

// A verse preview shows no text when its passage can’t be read, as in SearchView.

import Combine
import Foundation
import GRDB
import SwiftUI
import LampModuleKit
import LampCore
import UIKit

// MARK: - Scroll Sync Coordinator

/// Direct coordinator for scroll sync - bypasses SwiftUI state entirely
class ScrollSyncCoordinator {
    static let shared = ScrollSyncCoordinator()

    // Registered scroll controllers
    private weak var toolPanelController: (any ToolPanelScrollable)?

    // Direct reader scroll view reference for UIKit-based scrolling
    weak var readerScrollView: UIScrollView?
    /// The reader's text view. Verse positions are measured from its top, and
    /// it sits below whatever the reader stacks above the text — the
    /// previous-chapter button among them.
    weak var readerTextView: UIView?
    // Full verseId (BBCCCVVV) -> yPosition (set by ReaderScrollSpyView)
    private var readerVersePositions: [Int: CGFloat] = [:]
    // Sorted full verseIds for closest-preceding binary search
    private var sortedReaderVerseIds: [Int] = []

    // Current state
    private(set) var currentVerse: Int = 1
    private(set) var activeScroller: ScrollSource = .none
    private var lastReportedReaderVerse: Int = 0

    /// Temporarily pause scroll sync (e.g., during keyboard display)
    var isPaused: Bool = false

    /// How far below the top of the visible text a verse has to come before it
    /// is the one being read. Both panes use the same line, so the verse one
    /// pane brings to the top is the verse the other reads back. Under half a
    /// line, so the panel moves on as a verse arrives at the top rather than
    /// while it is still on its way up.
    static let readingLineInset: CGFloat = 16

    // Throttle reader scrolling driven by tool panel (avoids hammering setContentOffset)
    private var lastReaderScrollTime: CFTimeInterval = 0
    private let minReaderScrollInterval: CFTimeInterval = 1.0 / 60.0 // ~60 Hz

    // Check if scroll linking is enabled (reads from UserDefaults, defaults to true)
    private var isScrollLinked: Bool {
        // AppStorage defaults to true, so we need to match that behavior
        if UserDefaults.standard.object(forKey: "toolPanelScrollLinked") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "toolPanelScrollLinked")
    }

    enum ScrollSource {
        case none
        case reader
        case toolPanel
    }

    private init() {}

    func updateReaderVersePositions(_ positions: [Int: CGFloat]) {
        readerVersePositions = positions
        sortedReaderVerseIds = positions.keys.sorted()
    }

    /// Whether the reader has laid out `verse`: the verses of its passage,
    /// a plan reading's and no more, as its text measured them.
    func readerHolds(_ verse: Int) -> Bool {
        readerVersePositions[verse] != nil
    }

    func registerToolPanel(_ controller: any ToolPanelScrollable) {
        toolPanelController = controller
    }

    /// Called by reader when user scrolls - direct from UIKit
    func readerDidScrollToVerse(_ verse: Int) {
        guard isScrollLinked && !isPaused else { return }
        guard activeScroller != .toolPanel else { return }
        // Update currentVerse for state tracking
        currentVerse = verse
        activeScroller = .reader
        // Direct call - no throttling since we're using lightweight setContentOffset
        toolPanelController?.scrollToVerse(verse, animated: false)
    }

    /// Called by tool panel when user scrolls
    func toolPanelDidScrollToVerse(_ verse: Int) {
        guard isScrollLinked && !isPaused else { return }
        guard activeScroller != .reader else { return }
        // Update currentVerse for state tracking
        currentVerse = verse
        activeScroller = .toolPanel

        // Direct UIKit scroll - no SwiftUI state involved
        scrollReaderToVerse(verse)
    }

    /// Scroll the reader directly via UIKit
    private func scrollReaderToVerse(_ verse: Int) {
        guard let scrollView = readerScrollView else { return }

        // Rate-limit setContentOffset calls.
        let now = CACurrentMediaTime()
        if now - lastReaderScrollTime < minReaderScrollInterval {
            return
        }
        lastReaderScrollTime = now

        // Find matching y or closest preceding verseId using cached lookup.
        var targetY: CGFloat? = readerVersePositions[verse]
        if targetY == nil, !sortedReaderVerseIds.isEmpty {
            // Binary search for last verseId <= verse (BBCCCVVV sorts naturally)
            var low = 0
            var high = sortedReaderVerseIds.count - 1
            var best: Int? = nil
            while low <= high {
                let mid = (low + high) / 2
                let v = sortedReaderVerseIds[mid]
                if v <= verse {
                    best = v
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            if let best, let y = readerVersePositions[best] {
                targetY = y
            }
        }

        if let y = targetY {
            let clampedY = readerOffset(bringingToTop: y, in: scrollView)

            // Skip tiny adjustments to avoid churn.
            if abs(scrollView.contentOffset.y - clampedY) > 0.5 {
                scrollView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
            }
        }
    }

    /// Scroll the reader to a specific verse ID (book*1000000 + chapter*1000 + verse)
    /// Returns true if scroll was performed, false if scroll view not ready or position not found
    @discardableResult
    func scrollReaderToVerseId(_ verseId: Int) -> Bool {
        guard let scrollView = readerScrollView else { return false }

        // Try exact match first
        var targetY: CGFloat? = readerVersePositions[verseId]

        // If no exact match, find closest preceding verse in the same chapter
        if targetY == nil {
            let targetVerse = verseId % 1000
            let chapterPrefix = verseId / 1000 * 1000

            let chapterPositions = readerVersePositions.filter { ($0.key / 1000 * 1000) == chapterPrefix }
            if let closest = chapterPositions
                .filter({ ($0.key % 1000) <= targetVerse })
                .max(by: { $0.key < $1.key }) {
                targetY = closest.value
            }
        }

        guard let y = targetY else { return false }

        let clampedY = readerOffset(bringingToTop: y, in: scrollView)
        scrollView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
        return true
    }

    /// Where the reader's text starts in its scroll content: add it to a verse
    /// position to place the verse in the scroll view.
    var readerTextTop: CGFloat {
        readerScrollView.map { Self.textTop(of: readerTextView, in: $0) } ?? 0
    }

    /// The same of any reader's text in its own scroll view.
    static func textTop(of textView: UIView?, in scrollView: UIScrollView) -> CGFloat {
        guard let textView, textView.isDescendant(of: scrollView) else { return 0 }
        return textView.convert(CGPoint.zero, to: scrollView).y
    }

    /// The content offset that puts a verse at the top of the reader's visible
    /// area, just under whichever header is showing. `adjustedContentInset`
    /// already tracks the header as it shows, collapses and hides.
    private func readerOffset(bringingToTop verseY: CGFloat, in scrollView: UIScrollView) -> CGFloat {
        let insets = scrollView.adjustedContentInset
        let minY = -insets.top
        let maxY = max(minY, scrollView.contentSize.height + insets.bottom - scrollView.bounds.height)
        // The chapter's start (the first verse's lead-in) is the content's top.
        let target = verseY > 0 ? verseY + readerTextTop - insets.top : minY
        return min(max(minY, target), maxY)
    }

    /// Called when drag ends to reset active scroller
    func scrollEnded(from source: ScrollSource) {
        // Reset active scroller when scroll ends
        activeScroller = .none
    }

    /// Called when drag begins
    func readerBeganScrolling() {
        activeScroller = .reader
        toolPanelController?.readerBeganDragging()
    }

    func toolPanelBeganScrolling() {
        activeScroller = .toolPanel
    }
}

/// One reader's verses as its own text measured them, for finding the one at
/// its reading line. Sorted once per update — positions can be large, so
/// never during a scroll.
struct ReaderReadingLine {
    private let verses: [(verseId: Int, yPos: CGFloat)]

    init(positions: [Int: CGFloat]) {
        verses = positions
            .map { (verseId: $0.key, yPos: $0.value) }
            .sorted { $0.yPos < $1.yPos }
    }

    /// The verse being read: the last one to reach the reading line, just below
    /// the top of the reader's visible text. Above the first verse — among the
    /// chapter's titles — that is the first verse: the reader is at its start.
    func verse(in scrollView: UIScrollView, textTop: CGFloat) -> Int? {
        // Verse positions count from the top of the text, not of the scroll
        // content, so move the line into the same terms.
        let line = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
            + ScrollSyncCoordinator.readingLineInset - textTop

        var low = 0
        var high = verses.count - 1
        var best: Int?
        while low <= high {
            let mid = (low + high) / 2
            if verses[mid].yPos <= line {
                best = verses[mid].verseId
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best ?? verses.first?.verseId
    }
}

protocol ToolPanelScrollable: AnyObject {
    func scrollToVerse(_ verse: Int, animated: Bool)
    /// The reader is being dragged: what it reports from here is the
    /// reader's own reading, to follow.
    func readerBeganDragging()
}

// MARK: - Empty states in visible space

private struct PanelObscuredBottomKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// How much of the bottom of the tool panel something else covers, for
    /// the views inside it. Zero anywhere else.
    var panelObscuredBottom: CGFloat {
        get { self[PanelObscuredBottomKey.self] }
        set { self[PanelObscuredBottomKey.self] = newValue }
    }
}

/// Centres an empty state in the part of its container that can be seen,
/// rather than in its full height, part of which may be under a toolbar.
struct VisibleSpaceCentering: ViewModifier {
    @Environment(\.panelObscuredBottom) private var obscuredBottom

    func body(content: Content) -> some View {
        content
            .padding(.bottom, obscuredBottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension View {
    func centeredInVisibleSpace() -> some View {
        modifier(VisibleSpaceCentering())
    }
}

// MARK: - Toolbar Collapse Tracking

/// Collapses the headers when the reader scrolls down, and brings them back
/// when the reader scrolls a deliberate distance up or reaches the top; a tap
/// on the collapsed header brings them back too.
///
/// Revealing takes a few lines' travel up, not the slightest drag: revealing
/// on any upward drag meant the small corrections a reader makes to find
/// their place kept throwing the controls back over the text.
///
/// Shared by the reader and the tool panel so both panes collapse on the same
/// gesture and by the same threshold — in split view they show one combined
/// header, and it would read as broken if one pane collapsed without the other.
final class ToolbarCollapseTracker {
    /// Nil until the scroll view has been seen: where it starts is no travel.
    private var lastOffset: CGFloat?
    private var downwardTravel: CGFloat = 0
    private var upwardTravel: CGFloat = 0
    private var isCollapsed = false

    private let collapseThreshold: CGFloat = 140
    private let revealThreshold: CGFloat = 100

    /// Adopt a state decided elsewhere — the other pane, a tap on the collapsed
    /// header, leaving immersive mode — so the next scroll is measured against
    /// what is actually on screen rather than what this tracker last reported.
    func sync(_ collapsed: Bool) {
        guard isCollapsed != collapsed else { return }
        isCollapsed = collapsed
        downwardTravel = 0
        upwardTravel = 0
    }

    /// Takes a scroll that isn't the reader's own, so the next one is
    /// measured from where it left the text.
    func moved(_ scrollView: UIScrollView) {
        lastOffset = scrollView.contentOffset.y
        downwardTravel = 0
        upwardTravel = 0
    }

    /// The new collapse state when it should change, otherwise `nil`.
    ///
    /// Travel is net distance in the direction that would change the bars,
    /// so a small nudge the other way only gives back what it moved rather
    /// than wiping out everything scrolled so far.
    func update(scrollView: UIScrollView) -> Bool? {
        let offset = scrollView.contentOffset.y
        let topInset = scrollView.adjustedContentInset.top
        let bottomInset = scrollView.adjustedContentInset.bottom
        let viewport = scrollView.bounds.height
        let delta = offset - (lastOffset ?? offset)
        lastOffset = offset

        func change(to collapsed: Bool) -> Bool? {
            guard isCollapsed != collapsed else { return nil }
            isCollapsed = collapsed
            downwardTravel = 0
            upwardTravel = 0
            return collapsed
        }

        // Only the reader's own hand moves the bars. Programmatic scrolling — the
        // read-aloud follow, chapter jumps, cross-pane scroll sync — sets none of
        // these flags, and must not disturb them.
        guard scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating else {
            moved(scrollView)
            return nil
        }

        // Scrolling up to the top of the chapter always shows its controls.
        // Setting off down from it, after a tap has hidden them, doesn't, and
        // coming back from a pull past it is no reading on.
        if offset <= -topInset + 1 {
            downwardTravel = 0
            return delta < 0 ? change(to: false) : nil
        }

        // Overscroll at the end belongs to pull-to-navigate, not to the
        // toolbars.
        guard offset + viewport < scrollView.contentSize.height + bottomInset else { return nil }

        if isCollapsed {
            upwardTravel = max(0, upwardTravel - delta)
            return upwardTravel > revealThreshold ? change(to: false) : nil
        }
        // Nothing worth hiding for when the content already fits on screen.
        guard scrollView.contentSize.height > viewport + collapseThreshold else { return nil }
        downwardTravel = max(0, downwardTravel + delta)
        return downwardTravel > collapseThreshold ? change(to: true) : nil
    }
}

// MARK: - Reader Scroll Spy

/// Invisible UIView that intercepts scroll events from the parent SwiftUI ScrollView
class ReaderScrollSpyView: UIView, UIScrollViewDelegate {
    private weak var scrollView: UIScrollView?
    private var originalDelegate: UIScrollViewDelegate?
    private let coordinator = ScrollSyncCoordinator.shared
    private var lastReportedVerseId: Int = 0
    private var isReady: Bool = false // Prevents sync during initial load
    private var isUserScrolling: Bool = false // Track if user is actively scrolling
    private var isPullNavigationTriggered: Bool = false // Suppress progress after navigation triggers

    weak var verseSource: PhoneVerseSource?

    // Optional callback for SwiftUI to observe verse changes without doing expensive geometry tracking
    var onVerseIdChange: ((Int) -> Void)?

    // Optional callback fired when user scroll ends (drag end without decel, or decel end)
    // Provides the last reported verseId (full id, not just verse number).
    var onUserScrollEndedAtVerseId: ((Int) -> Void)?

    // Optional callback fired when user scroll completely stops (including deceleration)
    var onScrollFullyStopped: (() -> Void)?

    // Pull-to-refresh callbacks (triggered when user releases while overscrolled)
    var onPullToLoadPrevious: (() -> Void)?
    var onPullToLoadNext: (() -> Void)?

    // Pull progress callbacks (0.0 to 1.0+, for scaling arrows)
    var onPullProgressTop: ((CGFloat) -> Void)?
    var onPullProgressBottom: ((CGFloat) -> Void)?

    /// Fires with `true` when sustained downward scrolling should collapse the
    /// toolbars, `false` when upward scrolling should bring them back.
    var onToolbarCollapseChange: ((Bool) -> Void)?

    // Threshold for triggering pull-to-refresh (in points)
    private let pullToRefreshThreshold: CGFloat = 84

    private let collapseTracker = ToolbarCollapseTracker()

    /// This reader's text, which its verse positions are measured in.
    weak var textView: UIView?
    private var readingLine = ReaderReadingLine(positions: [:])

    // Verse position lookup - set by ReaderView
    var versePositions: [Int: CGFloat] = [:] {
        didSet {
            if versePositions != oldValue {
                readingLine = ReaderReadingLine(positions: versePositions)
                // The passage has changed: a verse read in the last one isn't
                // a place in this.
                if versePositions[lastReportedVerseId] == nil { lastReportedVerseId = 0 }
            }
            shareVersePositions()
        }
    }

    /// The coordinator scrolls one reader, the last opened, so it takes that
    /// reader's positions and no other window's.
    private func shareVersePositions() {
        guard coordinator.readerScrollView == nil || coordinator.readerScrollView === scrollView else { return }
        coordinator.readerTextView = textView
        coordinator.updateReaderVersePositions(versePositions)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            // Find and intercept the parent scroll view
            DispatchQueue.main.async { [weak self] in
                self?.findAndInterceptScrollView()
            }
            // Enable sync after initial load settles
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.isReady = true
            }
        }
    }

    private func findAndInterceptScrollView() {
        guard scrollView == nil else { return }

        // Walk up the view hierarchy to find UIScrollView
        var view: UIView? = self.superview
        while let v = view {
            if let sv = v as? UIScrollView {
                scrollView = sv
                coordinator.readerScrollView = sv
                shareVersePositions()
                verseSource?.scrollView = sv
                originalDelegate = sv.delegate
                sv.delegate = self
                return
            }
            view = v.superview
        }
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Forward to original delegate
        originalDelegate?.scrollViewDidScroll?(scrollView)

        // Report pull progress for arrow scaling
        reportPullProgress(scrollView: scrollView)

        updateToolbarCollapse(scrollView: scrollView)

        let textTop = ScrollSyncCoordinator.textTop(of: textView, in: scrollView)
        guard let verseId = readingLine.verse(in: scrollView, textTop: textTop) else { return }
        // Verse follows the reading line even when another pane drove this
        // scroll. Only linked lists need to suppress the return trip.
        verseSource?.read(verseId, linked: coordinator.readerScrollView === scrollView
                                           && coordinator.activeScroller == .toolPanel)
        guard isReady, coordinator.activeScroller != .toolPanel, verseId != lastReportedVerseId else { return }
        lastReportedVerseId = verseId
        coordinator.readerDidScrollToVerse(verseId)
    }

    /// Adopt a collapse state decided elsewhere — a tap on the collapsed header,
    /// or leaving immersive mode — so the next scroll is measured against what is
    /// actually on screen rather than what this view last reported.
    /// Adopt a collapse state decided elsewhere so the next scroll is measured
    /// against what is actually on screen.
    func syncToolbarCollapsed(_ collapsed: Bool) {
        collapseTracker.sync(collapsed)
    }

    private func updateToolbarCollapse(scrollView: UIScrollView) {
        // The next chapter can load under the bounce of the pull that asked
        // for it, and its own move to the top is nobody's scrolling up.
        guard let onToolbarCollapseChange, isReady, !isPullNavigationTriggered else {
            return collapseTracker.moved(scrollView)
        }
        if let collapsed = collapseTracker.update(scrollView: scrollView) {
            onToolbarCollapseChange(collapsed)
        }
    }

    /// Report pull progress for arrow scaling effect
    private func reportPullProgress(scrollView: UIScrollView) {
        let offset = scrollView.contentOffset.y
        let contentHeight = scrollView.contentSize.height
        let viewportHeight = scrollView.bounds.height

        // Guard against invalid state (during layout or before content is sized)
        guard viewportHeight > 0, contentHeight > 0 else {
            onPullProgressTop?(0)
            onPullProgressBottom?(0)
            return
        }

        // Only report progress when user is actively scrolling (not programmatic)
        // Also suppress if navigation was just triggered (waiting for new chapter to load)
        guard !isPullNavigationTriggered,
              isUserScrolling || scrollView.isTracking || scrollView.isDragging else {
            onPullProgressTop?(0)
            onPullProgressBottom?(0)
            return
        }

        // Account for content insets (toolbars, safe areas)
        let topInset = scrollView.adjustedContentInset.top
        let bottomInset = scrollView.adjustedContentInset.bottom

        // Pull down at top (negative offset = overscrolled past top)
        // Top overscroll starts when offset goes below -topInset
        if offset < -topInset {
            let overscroll = -(offset + topInset)
            let progress = min(2.0, overscroll / pullToRefreshThreshold)
            onPullProgressTop?(progress)
        } else {
            onPullProgressTop?(0)
        }

        // Pull up at bottom (offset past content end)
        // Account for bottom inset (toolbar height)
        let maxOffset = contentHeight - viewportHeight + bottomInset
        if maxOffset > 0 && offset > maxOffset {
            let overscroll = offset - maxOffset
            let progress = min(2.0, overscroll / pullToRefreshThreshold)
            onPullProgressBottom?(progress)
        } else {
            onPullProgressBottom?(0)
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        originalDelegate?.scrollViewWillBeginDragging?(scrollView)
        isUserScrolling = true
        isPullNavigationTriggered = false  // Reset flag for new scroll gesture
        coordinator.readerBeganScrolling()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        originalDelegate?.scrollViewDidEndDragging?(scrollView, willDecelerate: decelerate)

        // Check for pull-to-refresh gestures
        checkPullToRefresh(scrollView: scrollView)

        if !decelerate {
            // Scroll stopped immediately - sync tool panel now
            isUserScrolling = false
            reportScrollEnded()
        }
    }

    /// Check if user released while overscrolled past threshold and trigger pull-to-refresh
    private func checkPullToRefresh(scrollView: UIScrollView) {
        let offset = scrollView.contentOffset.y
        let contentHeight = scrollView.contentSize.height
        let viewportHeight = scrollView.bounds.height

        // Account for content insets (toolbars, safe areas) - must match reportPullProgress
        let topInset = scrollView.adjustedContentInset.top
        let bottomInset = scrollView.adjustedContentInset.bottom

        // Pull down at top - check if overscroll exceeds threshold
        // Top overscroll starts when offset goes below -topInset
        if offset < -topInset {
            let overscroll = -(offset + topInset)
            if overscroll >= pullToRefreshThreshold {
                isPullNavigationTriggered = true
                onPullProgressTop?(0)
                onPullProgressBottom?(0)
                onPullToLoadPrevious?()
                return
            }
        }

        // Pull up at bottom - check if overscroll exceeds threshold
        let maxOffset = contentHeight - viewportHeight + bottomInset
        if maxOffset > 0 && offset > maxOffset {
            let overscroll = offset - maxOffset
            if overscroll >= pullToRefreshThreshold {
                isPullNavigationTriggered = true
                onPullProgressTop?(0)
                onPullProgressBottom?(0)
                onPullToLoadNext?()
            }
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        originalDelegate?.scrollViewDidEndDecelerating?(scrollView)
        // Deceleration finished - sync tool panel now
        isUserScrolling = false
        reportScrollEnded()
    }

    /// Sync the tool panel and commit the verse a scroll came to rest on. A
    /// scroll that never read a verse — one begun before the reader was ready,
    /// or before its positions were measured — has nothing to commit: its
    /// placeholder of 0 would put the reader on chapter 0.
    private func reportScrollEnded() {
        coordinator.scrollEnded(from: .reader)
        onScrollFullyStopped?()
        guard lastReportedVerseId != 0 else { return }
        coordinator.readerDidScrollToVerse(lastReportedVerseId)
        onUserScrollEndedAtVerseId?(lastReportedVerseId)
        onVerseIdChange?(lastReportedVerseId)
    }

    // Forward other delegate methods
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        return originalDelegate?.scrollViewShouldScrollToTop?(scrollView) ?? true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        originalDelegate?.scrollViewDidScrollToTop?(scrollView)
    }

    func scrollViewWillBeginDecelerating(_ scrollView: UIScrollView) {
        originalDelegate?.scrollViewWillBeginDecelerating?(scrollView)
    }
}

/// SwiftUI wrapper for the scroll spy
struct ReaderScrollSpy: UIViewRepresentable {
    let verseSource: PhoneVerseSource
    let versePositions: [Int: CGFloat]
    let textView: UIView?
    var onVerseIdChange: ((Int) -> Void)? = nil
    var onUserScrollEndedAtVerseId: ((Int) -> Void)? = nil
    var onScrollFullyStopped: (() -> Void)? = nil
    var onPullToLoadPrevious: (() -> Void)? = nil
    var onPullToLoadNext: (() -> Void)? = nil
    var onPullProgressTop: ((CGFloat) -> Void)? = nil
    var onPullProgressBottom: ((CGFloat) -> Void)? = nil
    var onToolbarCollapseChange: ((Bool) -> Void)? = nil
    /// Current collapse state, fed back so a change made outside this view doesn't
    /// leave the scroll tracking out of step with the screen.
    var toolbarsCollapsed: Bool = false

    func makeUIView(context: Context) -> ReaderScrollSpyView {
        let view = ReaderScrollSpyView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: ReaderScrollSpyView, context: Context) {
        uiView.verseSource = verseSource
        uiView.textView = textView
        uiView.versePositions = versePositions
        uiView.onVerseIdChange = onVerseIdChange
        uiView.onUserScrollEndedAtVerseId = onUserScrollEndedAtVerseId
        uiView.onScrollFullyStopped = onScrollFullyStopped
        uiView.onPullToLoadPrevious = onPullToLoadPrevious
        uiView.onPullToLoadNext = onPullToLoadNext
        uiView.onPullProgressTop = onPullProgressTop
        uiView.onPullProgressBottom = onPullProgressBottom
        uiView.onToolbarCollapseChange = onToolbarCollapseChange
        uiView.syncToolbarCollapsed(toolbarsCollapsed)
    }
}

// MARK: - UIKit Collection View for Scroll Sync

/// Item type for verse-based content in the collection view
struct VerseItem: Hashable {
    let verse: Int
    let id: String // Unique identifier for diffable data source
    /// The last verse the row covers, where it covers more than `verse`: a
    /// commentary note's passage, which verse sync crosses into the reader
    /// by (`ReaderVerseMapping.readerVerse(forRow:through:loaded:)`).
    var endVerse: Int? = nil
}

/// A row a list is asked to scroll to once: the note sheet's arrow lands the
/// commentary panel on the row drawing its note (`CommentaryLanding`).
struct VerseListLanding: Equatable {
    let index: Int
    /// Each landing is made once, however often the list is updated.
    let serial: Int
}

/// SwiftUI wrapper for UIKit collection view - scroll sync handled by coordinator
struct UIKitVerseList<ItemData, CellContent: View>: UIViewControllerRepresentable {
    let items: [(verse: Int, data: ItemData)]
    let cellContent: (ItemData) -> CellContent
    let listId: String // Force recreation when this changes
    var rowID: ((ItemData) -> String)? = nil
    var additionalTopOffset: CGFloat = 0  // Extra offset for collapsed header in horizontal split
    /// The height of the panel's header bar, which the list runs on beneath.
    /// SwiftUI doesn't pass a bar's inset through to a UIKit scroll view that
    /// extends under it, so it is stated.
    var topInset: CGFloat = 0
    var onToolbarCollapseChange: ((Bool) -> Void)? = nil
    var toolbarsCollapsed: Bool = false
    /// A row to scroll to, once per serial, after the items are applied.
    var landing: VerseListLanding? = nil
    /// Told a landing's serial a turn after the list is given it.
    var onLanded: ((Int) -> Void)? = nil
    /// Whether the list follows the reader's verse and the reader follows
    /// its (`UIKitVerseListController.syncsWithReader`).
    var syncsWithReader: Bool = true
    /// How the rows' verses and the reader's cross, where they are numbered
    /// differently (`UIKitVerseListController.verseMapping`); nil for the
    /// same numbering.
    var verseMapping: ReaderVerseMapping? = nil
    /// The last verse a row covers, where it covers more than its own
    /// (`VerseItem.endVerse`).
    var endVerse: ((ItemData) -> Int?)? = nil

    class Coordinator {
        var lastListId: String?
        var landedSerial: Int?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> UIKitVerseListController<ItemData, CellContent> {
        UIKitVerseListController<ItemData, CellContent>()
    }

    func updateUIViewController(_ uiViewController: UIKitVerseListController<ItemData, CellContent>, context: Context) {
        uiViewController.additionalTopOffset = additionalTopOffset
        uiViewController.topInset = topInset
        uiViewController.onToolbarCollapseChange = onToolbarCollapseChange
        uiViewController.syncToolbarCollapsed(toolbarsCollapsed)

        // Ensure this controller is registered for scroll sync (re-register on every update
        // in case SwiftUI recreated the view or another panel was active)
        ScrollSyncCoordinator.shared.registerToolPanel(uiViewController)

        // Check if list changed (book/chapter change)
        let listChanged = context.coordinator.lastListId != listId
        context.coordinator.lastListId = listId
        // Laid out anew, the list lands again on a row still asked for: a
        // note's own page keeps its row through a change of typeface.
        if listChanged { context.coordinator.landedSerial = nil }

        // Keep a visible note's menu in its cell when sync inserts a row above it.
        var seen = Set<String>()
        let verseItems = items.enumerated().map { index, item in
            let key = (rowID?(item.data)).flatMap { seen.insert($0).inserted ? $0 : nil }
            let id = key ?? "\(index)_\(item.verse)"
            return VerseItem(verse: item.verse, id: "\(listId)_\(id)", endVerse: endVerse?(item.data))
        }
        var asked: UIKitVerseListController<ItemData, CellContent>.Landing?
        if let landing, landing.serial != context.coordinator.landedSerial, landing.index < verseItems.count {
            context.coordinator.landedSerial = landing.serial
            asked = .init(rowID: verseItems[landing.index].id) { [onLanded] in onLanded?(landing.serial) }
        }
        uiViewController.update(
            .init(
                items: verseItems, data: items.map { $0.data }, cellContent: cellContent,
                syncsWithReader: syncsWithReader, verseMapping: verseMapping
            ),
            // Scroll to current verse on list change
            scrollingTo: listChanged ? ScrollSyncCoordinator.shared.currentVerse : nil,
            landing: asked
        )
    }
}

extension UIView {
    /// The first responder, where that is this view or one in it.
    var focusedView: UIView? { isFirstResponder ? self : subviews.lazy.compactMap(\.focusedView).first }
}

/// Generic UICollectionView controller for verse-based content
class UIKitVerseListController<ItemData, CellContent: View>: UIViewController, UICollectionViewDelegate, ToolPanelScrollable {
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, VerseItem>!

    // Content configuration
    var cellContent: ((ItemData) -> CellContent)?
    private var rawData: [ItemData] = []

    // Additional top offset for collapsed header in horizontal split
    var additionalTopOffset: CGFloat = 0

    /// Clears the panel's header bar. Part of `adjustedContentInset`, so a verse
    /// brought to the top lands just below the bar, and the reading line is read
    /// from there.
    var topInset: CGFloat = 0 {
        didSet {
            guard topInset != oldValue, let collectionView else { return }
            applyTopInset(to: collectionView)
        }
    }

    private func applyTopInset(to collectionView: UICollectionView) {
        collectionView.contentInset.top = topInset
        collectionView.verticalScrollIndicatorInsets.top = topInset
    }

    // Scrolling this pane collapses both headers, same as scrolling the reader.
    var onToolbarCollapseChange: ((Bool) -> Void)?
    private let collapseTracker = ToolbarCollapseTracker()

    func syncToolbarCollapsed(_ collapsed: Bool) {
        collapseTracker.sync(collapsed)
    }

    // Direct coordinator reference - no SwiftUI state
    private let scrollCoordinator = ScrollSyncCoordinator.shared

    // Scroll state
    /// The last verse reported to the reader, in the reader's numbering.
    private var lastReportedVerse: Int = 0
    /// The row last resolved to a reader verse, by its id: a row is
    /// resolved once as it comes to the reading line, and two rows at one
    /// verse are resolved apart, as their passages may end apart (found by
    /// Codex).
    private var lastResolvedRowID: String?
    private var isProgrammaticScroll: Bool = false
    private var items: [VerseItem] = []
    /// How long after a landing the reader's verse isn't followed: the
    /// jump that comes with a landing reports its verse in the reader's
    /// numbering, which can differ from the rows' (a Hebrew-numbered
    /// reader's Psalm 3:3 is the English 3:2), and following it would undo
    /// the landing (found by Codex).
    var landingHold: CFTimeInterval = 1.5
    private var holdsLandingUntil: CFTimeInterval = 0
    /// The row landed on, until either pane is dragged.
    private var landedRowID: String?

    /// Whether the list follows the reader and leads it: off while the
    /// commentary panel shows a note's own page away from the reader's
    /// chapters. Verse ids can't be compared across numberings there: a
    /// Hebrew-numbered Joel 4:1 sent to English Joel 3 rows would drag the
    /// list to its last row as the closest preceding verse. Off, the
    /// reader's verse moves nothing, and the list reports no verse and
    /// claims no scroll of the coordinator's.
    var syncsWithReader = true

    /// How the rows' verses and the reader's cross, where the rows are
    /// numbered otherwise: the commentary panel's are English, and an LXX
    /// reader's Psalm 50:3 is the English 51:1 (core-97). The reader's verse
    /// finds the rows at any of its English counterparts; a row moves the
    /// reader to the first counterpart of its passage the reader has laid
    /// out (`ReaderVerseMapping.readerVerse(forRow:through:loaded:)`).
    /// Nil where both are numbered alike: verse ids are compared as they
    /// are.
    var verseMapping: ReaderVerseMapping?

    /// A drag in either pane is the reader's own move: a landing's hold,
    /// which keeps the reader's jump from undoing it, ends there, so the
    /// verse the drag settles on is followed (found by Codex). One still to
    /// be made isn't: it would move the list from under the finger.
    func readerBeganDragging() {
        letLandingGo()
    }

    private func letLandingGo() {
        holdsLandingUntil = 0
        waitingLanding = nil
        landedRowID = nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupCollectionView()
        setupDataSource()
        // Register with coordinator for direct scroll sync
        scrollCoordinator.registerToolPanel(self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Overscroll padding: allows last item to scroll up for scroll-sync
        let bottomInset = max(0, collectionView.bounds.height - 150)
        if collectionView.contentInset.bottom != bottomInset {
            collectionView.contentInset.bottom = bottomInset
        }
        makeWaitingScrolls()
    }

    /// Scrolls the row at `index` to the reading line, as a verse is, as the
    /// list is next laid out.
    func land(at index: Int) {
        guard items.indices.contains(index) else { return }
        waitingLanding = Landing(rowID: items[index].id, taken: {})
        view.setNeedsLayout()
    }

    /// Whether the list has been laid out at a height.
    private var isLaidOut = false

    /// Whether the list is to move before its rows are next drawn.
    private var isAboutToScroll: Bool { waitingVerse != nil || waitingLanding != nil }

    /// Scrolls to the verse and the row waiting for the list to be laid out.
    /// That is after the SwiftUI update that asked for them and before the
    /// new rows are drawn, so they are never seen from their top first.
    private func makeWaitingScrolls() {
        // Laid out as rows are taken in, or with others on their way: these
        // ask for a layout of their own.
        guard waiting == nil, !isBusy, collectionView.bounds.height > 0 else { return }
        isLaidOut = true
        if let verse = waitingVerse {
            waitingVerse = nil
            follow(verse)
        }
        // After the verse: the landing is the row asked for, which may be
        // the second of two at that verse.
        guard let landing = waitingLanding else { return }
        waitingLanding = nil
        if scrollToRow(landing.rowID) {
            // The landed row isn't reported back: the reader went where it is.
            lastResolvedRowID = landing.rowID
            holdsLandingUntil = CACurrentMediaTime() + landingHold
            landedRowID = landing.rowID
        }
        // Rows size themselves as they come on screen, so the first offset
        // was worked out from estimates for those above: once more, laid out.
        DispatchQueue.main.async { [weak self] in
            guard let self, landedRowID == landing.rowID else { return }
            scrollToRow(landing.rowID)
        }
    }

    /// Whether there was such a row to scroll to.
    @discardableResult
    private func scrollToRow(_ id: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        isBusy = true
        collectionView.layoutIfNeeded()
        isBusy = false
        scrollToIndex(index, animated: false)
        return true
    }

    private func setupCollectionView() {
        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.showsSeparators = false
        config.backgroundColor = .clear
        let layout = UICollectionViewCompositionalLayout.list(using: config)

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // The panel's own ground, opaque: the bars over the list judge light
        // or dark from what is under them, and a clear list read as light.
        collectionView.backgroundColor = .lampPanelBackground
        collectionView.delegate = self
        collectionView.contentInsetAdjustmentBehavior = .automatic
        applyTopInset(to: collectionView)

        view.addSubview(collectionView)
    }

    private func setupDataSource() {
        let cellRegistration = UICollectionView.CellRegistration<UICollectionViewCell, VerseItem> { [weak self] cell, indexPath, item in
            guard let self = self,
                  let cellContent = self.cellContent,
                  indexPath.item < self.rawData.count else { return }

            let data = self.rawData[indexPath.item]
            cell.contentConfiguration = UIHostingConfiguration {
                cellContent(data)
            }
            .margins(.all, 0)
        }

        dataSource = UICollectionViewDiffableDataSource<Int, VerseItem>(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: cellRegistration, for: indexPath, item: item)
        }
    }

    /// What one update shows: the rows, and what they are drawn from,
    /// followed and numbered by. It is taken in whole or not at all.
    struct Rows {
        let items: [VerseItem]
        let data: [ItemData]
        let cellContent: (ItemData) -> CellContent
        let syncsWithReader: Bool
        let verseMapping: ReaderVerseMapping?
    }

    /// A row to land on, by its id, as later rows can take its place before
    /// the landing is made.
    struct Landing {
        let rowID: String
        /// Called a turn after the list is given it, made or not: a list that
        /// goes before it is laid out would leave it to be taken by another,
        /// whose rows can have the same IDs.
        let taken: () -> Void
    }

    /// The newest rows not shown yet, and the verse and row to scroll to
    /// once they are and the list is laid out.
    private var waiting: Rows?
    private var waitingVerse: Int?
    private var waitingLanding: Landing?

    /// Whether the list is taking in rows now, or laying them out.
    private var isBusy = false

    /// Takes in what a SwiftUI update shows. A row that goes with the focus
    /// in it, a note open in its editor or commentary words selected, makes
    /// UIKit look for the next view to take the focus, and that asks the
    /// SwiftUI views around the list, which are in the middle of the update:
    /// the app could go round in there for ever. So the rows then wait for
    /// the next turn of the main loop. Until it comes the list is wholly as
    /// it was, and a newer update takes the place of the one waiting.
    ///
    /// Nor is the list laid out or scrolled here (`makeWaitingScrolls`): that
    /// puts rows in sight, and a note's editor coming into sight can take the
    /// focus, which asks the same views. Taking rows in makes their views
    /// without putting them in the window.
    func update(_ rows: Rows, scrollingTo verse: Int?, landing: Landing?) {
        waiting = rows
        // A list just made starts at its first row.
        if let verse, isLaidOut { waitingVerse = verse }
        if let landing {
            waitingLanding = landing
            DispatchQueue.main.async { landing.taken() }
        }
        guard isBusy || losesFocus(to: rows.items) else { return showWaiting() }
        DispatchQueue.main.async { [weak self] in
            guard let self, let rows = waiting else { return }
            // Let go of before the rows change: asked for the next view,
            // SwiftUI can draw this list again there and then, and it can't
            // take rows in while it is taking in others.
            if losesFocus(to: rows.items) { collectionView.focusedView?.resignFirstResponder() }
            showWaiting()
        }
    }

    private func showWaiting() {
        guard let rows = waiting else { return }
        waiting = nil
        cellContent = rows.cellContent
        // Before the scrolls, which it may make nothing of.
        syncsWithReader = rows.syncsWithReader
        verseMapping = rows.verseMapping
        isBusy = true
        updateItems(rows.items, rawData: rows.data)
        isBusy = false
        if isAboutToScroll { view.setNeedsLayout() }
    }

    /// Whether the row with the focus in it isn't among `newItems`.
    private func losesFocus(to newItems: [VerseItem]) -> Bool {
        let kept = Set(newItems)
        guard items.contains(where: { !kept.contains($0) }),
              let focused = collectionView.subviews.first(where: { $0.focusedView != nil }) else { return false }
        guard let cell = focused as? UICollectionViewCell, let path = collectionView.indexPath(for: cell),
              path.item < items.count else { return true }
        return !kept.contains(items[path.item])
    }

    func updateItems(_ newItems: [VerseItem], rawData: [ItemData]) {
        let oldItems = self.items
        self.items = newItems
        self.rawData = rawData

        var snapshot = NSDiffableDataSourceSnapshot<Int, VerseItem>()
        snapshot.appendSections([0])
        snapshot.appendItems(newItems)

        // Find items that exist in both old and new (same id) - these need reconfiguring
        // because their underlying data may have changed (e.g., footnotes edited)
        let oldIds = Set(oldItems.map { $0.id })
        let itemsToReconfigure = newItems.filter { oldIds.contains($0.id) }
        if !itemsToReconfigure.isEmpty {
            snapshot.reconfigureItems(itemsToReconfigure)
        }

        dataSource.apply(snapshot, animatingDifferences: false)
    }

    func scrollToVerse(_ verse: Int, animated: Bool = false) {
        // For the rows on their way, not those they replace, and before a
        // landing that waits.
        guard waiting == nil, !isAboutToScroll else {
            waitingVerse = verse
            return
        }
        follow(verse, animated: animated)
    }

    private func follow(_ verse: Int, animated: Bool = false) {
        guard syncsWithReader else { return }
        // The reader's verse in the rows' numbering: all its counterparts,
        // or none, where it has none there.
        let wanted = verseMapping?.rowVerses(forReader: verse) ?? [verse]
        guard let first = wanted.min() else { return }
        // The row being read already starts at the verse: nothing to do. So
        // the reader settling on a verse leaves a row landed on there, the
        // second of two at the verse, rather than pull back to the first.
        if let reading = indexAtReadingLine(), wanted.contains(items[reading].verse) { return }
        // Just landed: the row asked for stands through the reader's jump.
        if CACurrentMediaTime() < holdsLandingUntil { return }
        guard let index = items.firstIndex(where: { wanted.contains($0.verse) }) else {
            // The closest preceding verse, the last row at it: by verse, not
            // row order, since covered chapters joined over a reading need
            // not run in order (Russian Romans 14–16 is English 14, 16, 15;
            // found by Codex).
            var closest: Int?
            for index in items.indices where items[index].verse < first {
                if let best = closest, items[best].verse > items[index].verse { continue }
                closest = index
            }
            if let closest {
                scrollToIndex(closest, animated: animated)
            }
            return
        }

        scrollToIndex(index, animated: animated)
    }

    /// The row under the reading line, just below the top of the visible
    /// list, where `scrollToIndex` puts a row: the verse being read.
    func indexAtReadingLine() -> Int? {
        guard let collectionView else { return nil }
        let readingLine = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
            + additionalTopOffset + ScrollSyncCoordinator.readingLineInset
        let point = CGPoint(x: collectionView.bounds.midX, y: readingLine)
        guard let indexPath = collectionView.indexPathForItem(at: point), indexPath.item < items.count else { return nil }
        return indexPath.item
    }

    private func isIndexVisibleNearTop(_ index: Int) -> Bool {
        let visible = collectionView.indexPathsForVisibleItems
        guard !visible.isEmpty else { return false }

        // Find the top-most visible index (smallest item).
        let topVisibleIndex = visible.map { $0.item }.min() ?? Int.max

        // Consider it "close enough" if we're already at or within 1 cell of the target.
        return abs(topVisibleIndex - index) <= 1
    }

    private func scrollToIndex(_ index: Int, animated: Bool) {
        isProgrammaticScroll = true

        // Use contentOffset - position item at top of visible area
        if let layoutAttributes = collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0)) {
            // Account for the insets plus any additional offset (collapsed header)
            let topInset = collectionView.adjustedContentInset.top + additionalTopOffset
            let targetY = layoutAttributes.frame.minY - topInset
            collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        } else {
            collectionView.scrollToItem(at: IndexPath(item: index, section: 0), at: .top, animated: animated)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.isProgrammaticScroll = false
        }
    }

    // MARK: - UIScrollViewDelegate (Direct coordinator sync - no SwiftUI)

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isProgrammaticScroll, !isAboutToScroll else { return collapseTracker.moved(scrollView) }

        if let onToolbarCollapseChange,
           let collapsed = collapseTracker.update(scrollView: scrollView) {
            onToolbarCollapseChange(collapsed)
        }

        if syncsWithReader, let index = indexAtReadingLine(), items[index].id != lastResolvedRowID {
            let item = items[index]
            lastResolvedRowID = item.id
            // In the reader's numbering, among the verses it has laid out; a
            // row with none there moves it nowhere, and is not recorded, so
            // the next row at its verse that resolves is reported (2:18–27
            // beside Brenton's Joel 3 goes nowhere, 2:18–32 to its 3:1;
            // found by Codex).
            let coordinator = scrollCoordinator
            let readerVerse = verseMapping == nil
                ? item.verse
                : verseMapping?.readerVerse(forRow: item.verse, through: item.endVerse, loaded: coordinator.readerHolds)
            if let readerVerse, readerVerse != lastReportedVerse, readerVerse > 0 {
                lastReportedVerse = readerVerse
                // Direct coordinator call - no SwiftUI state involved
                scrollCoordinator.toolPanelDidScrollToVerse(readerVerse)
            }
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        letLandingGo()
        // Nor to the reader's verse. With rows on their way it stays: they
        // are another list than the one under the finger.
        if waiting == nil { waitingVerse = nil }
        guard syncsWithReader else { return }
        scrollCoordinator.toolPanelBeganScrolling()
    }

    // Apart from the reader, the list never claimed the scroll, so it
    // leaves the reader's claim alone.
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate, syncsWithReader {
            scrollCoordinator.scrollEnded(from: .toolPanel)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard syncsWithReader else { return }
        scrollCoordinator.scrollEnded(from: .toolPanel)
    }
}

// MARK: - Commentary Panel Request

/// What the commentary panel shows. A load applies only while these are
/// still the ones asked for.
struct CommentaryPanelRequest: Equatable {
    var moduleID: LampExactID?
    var revision = 0
    let series: String
    /// The book asked for: the reader's, the away page's, or the first
    /// covered English chapter's (the front matter and "does not include"
    /// name it).
    let book: Int
    /// The reader's chapters, the English chapters they cover, or the page
    /// of a note the arrow landed on away from them (`CommentaryPanelAway`).
    let chapters: CommentaryPanelChapters
    /// The panel's text size, which a unit's blocks are set at as they are
    /// read; its typeface and spacing are the view's, and change no read.
    let fontSize: Double

    /// What the panel shows of `series` beside a reader at `reader`: the
    /// away page while `away` applies, else the chapters shown beside the
    /// reader (`CommentaryReaderPlace.panelChapters`): its own, or the
    /// English chapters they cover.
    static func shown(
        series: String, reader: CommentaryReaderPlace, away: CommentaryPanelAway?, fontSize: Double
    ) -> CommentaryPanelRequest {
        if let away, away.applies(series: series, reader: reader) {
            return CommentaryPanelRequest(series: series, book: away.book, chapters: away.chapters, fontSize: fontSize)
        }
        let shown = reader.panelChapters
        return CommentaryPanelRequest(series: series, book: shown.book, chapters: shown.chapters, fontSize: fontSize)
    }

    /// The page in an id: "43_1_3", "43_unfiled", or "16_c16.3_16.4" for
    /// covered chapters.
    var pageKey: String {
        switch chapters {
        case .numbered(let range): return "\(book)_\(range.lowerBound)_\(range.upperBound)"
        case .unfiled: return "\(book)_unfiled"
        case .covering(let covered): return "\(book)_c" + covered.map { "\($0.book).\($0.chapter)" }.joined(separator: "_")
        }
    }
}

/// What the commentary panel's away is settled on (`CommentaryPanelAway.settled`):
/// one key, so one handler sees every change.
private struct CommentaryAwayInputs: Equatable {
    let pending: Int?
    let series: String
    let reader: CommentaryReaderPlace
    /// Whether the reader's numbering is read, without which the chapters
    /// shown beside it aren't known.
    let numbered: Bool
}

/// The line over the commentary panel while it shows a note's own page
/// away from the reader's chapters, in the collapsed header's pill: it
/// names the page and the reader's place, and the whole capsule takes the
/// panel back to the reader's chapters.
struct CommentaryAwayBar: View {
    let title: String
    let onBack: () -> Void

    /// The room it takes over the list: the pill and its padding.
    static let height: CGFloat = 38

    var body: some View {
        Button(action: onBack) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.head)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(HeaderGlass(shape: Capsule()))
        .accessibilityHint("Shows the reader's chapter")
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }
}

/// The front matter the commentary panel's entry opens: a series' volume of
/// a book, on every chapter of the book.
struct CommentaryFrontMatterEntryRequest: Equatable {
    var moduleID: LampExactID?
    var revision = 0
    let series: String
    let book: Int
}

/// The panel's front-matter entry as read, for the request it answers: nil
/// contents where the series lacks the book.
struct CommentaryFrontMatterEntry {
    let request: CommentaryFrontMatterEntryRequest
    let contents: CommentaryFrontMatterContents?

    /// Use bundled sections when they match the selection. Otherwise an
    /// installed volume may have sections missing from the bundle.
    static func preferring(
        _ bundled: CommentaryFrontMatterContents?, moduleID: LampExactID? = nil,
        else user: () throws -> CommentaryFrontMatterContents?
    ) rethrows -> CommentaryFrontMatterContents? {
        if let bundled, !bundled.sections.isEmpty, moduleID == nil || moduleID == LampExactID(bundled.moduleID) {
            return bundled
        }
        return try user() ?? bundled
    }

    /// What a tap opens: the volume's only top-level section, or the list
    /// of them all where it has several.
    var place: CommentaryFrontMatterPlace? {
        guard let contents, contents.entryTitle != nil else { return nil }
        return CommentaryFrontMatterPlace(moduleID: contents.moduleID, bookNumber: contents.bookNumber, sectionID: contents.entrySectionID)
    }
}

/// How the notes stand with sync, as the pane's More menu says it.
struct NotesSyncState: Equatable {
    let text: String
    let symbol: String
    let color: Color
    /// A failure or a conflict. More carries a mark for these alone.
    var needsAttention = false

    static func conflicts(_ count: Int) -> Self {
        Self(text: "\(count) sync conflict\(count == 1 ? "" : "s")",
             symbol: "exclamationmark.triangle.fill", color: .orange, needsAttention: true)
    }

    /// `failed`: the last sync recorded an error, whatever the server says
    /// it holds. No status is one not answered yet.
    @MainActor
    init(_ status: ModuleSyncStatus?, backend: SyncBackend, conflicts: Int, failed: Bool = false) {
        if conflicts > 0 {
            self = .conflicts(conflicts)
        } else if backend == .none {
            // Sync is off by choice. The notes are safe on the device.
            self.init(text: "Saved on this \(UIDevice.current.kindName). Sync is off.",
                      symbol: UIDevice.current.kindSymbol, color: .secondary)
        } else if failed && status != .notAvailable {
            self.init(text: "The last sync failed", symbol: "exclamationmark.icloud.fill", color: .red, needsAttention: true)
        } else {
            switch status {
            case nil:
                self.init(text: "Checking sync…", symbol: "icloud", color: .secondary)
            case .synced:
                self.init(text: "Synced to \(backend.displayName)", symbol: "checkmark.icloud.fill", color: .green)
            case .syncing:
                self.init(text: "Syncing…", symbol: "arrow.triangle.2.circlepath.icloud", color: .secondary)
            case .notSynced:
                self.init(text: "Waiting to sync", symbol: "exclamationmark.icloud", color: .orange)
            case .notAvailable:
                self.init(text: "Sync unavailable", symbol: "xmark.icloud", color: .red, needsAttention: true)
            }
        }
    }

    private init(text: String, symbol: String, color: Color, needsAttention: Bool = false) {
        self.text = text
        self.symbol = symbol
        self.color = color
        self.needsAttention = needsAttention
    }
}

/// How the notes shown stand with sync, for whichever bar holds the pane's
/// More: its own, or the reader's when the two stand side by side.
@MainActor @Observable
final class NotesSyncStatus {
    /// The status asked for, and where from. An answer about another module
    /// or library is not taken.
    private struct Place: Equatable {
        var module: LampExactID
        var source: String?
    }

    private var place = Place(module: LampExactID(""))
    private var status: ModuleSyncStatus?
    private var backend = SyncBackend.none
    private var conflicts = 0
    private var failed = false
    private var asked = 0
    private var answered = 0

    var state: NotesSyncState {
        #if DEBUG && targetEnvironment(simulator)
        if let state = StudyUITestLibrary.current?.notesSync { return state }
        #endif
        return NotesSyncState(status, backend: backend, conflicts: conflicts, failed: failed)
    }

    func show(_ module: String) {
        guard place.module != LampExactID(module) else { return }
        place = Place(module: LampExactID(module))
        status = nil
    }

    func use(_ next: SyncBackend) {
        guard next != backend else { return }
        backend = next
        status = nil
        failed = false
    }

    func count(_ next: Int) {
        if next != conflicts { conflicts = next }
    }

    /// A sync running says nothing yet of the last one's failure, nor does
    /// one turned away because another was running.
    func follow(_ sync: SyncState) {
        let next: Bool
        switch sync {
        case .idle: next = false
        case .syncing, .error(.alreadyRunning), .error(.backendTransitionInProgress): return
        case .error: next = true
        }
        if next != failed { failed = next }
    }

    func check(
        storage: @MainActor () -> ModuleStorage? = { SyncCoordinator.shared.activeStorage },
        source: @MainActor (ModuleStorage) -> String? = { librarySource(for: $0) },
        unsent: @MainActor (_ module: String, _ source: String) async -> Bool = {
            await LibrarySyncPass.hasUnsentNotes(inModule: $0, source: $1)
        }
    ) async {
        guard !place.module.string.isEmpty else { return }
        let server = storage()
        let current = Place(module: place.module, source: server.flatMap(source))
        if place != current {
            place = current
            status = nil
        }
        asked += 1
        let ask = asked
        var answer = await server?.getSyncStatus(type: .notes, fileName: "\(current.module.string).lamp") ?? .notAvailable
        // The server can have the file without the last edits to it.
        if answer == .synced, let source = current.source, await unsent(current.module.string, source) { answer = .notSynced }
        guard place == current, storage().flatMap(source) == current.source, ask > answered else { return }
        answered = ask
        if status != answer { status = answer }
    }
}

/// Keeps `pane`'s sync status to the module shown and to what sync records.
private struct FollowsNotesSync: ViewModifier {
    let status: NotesSyncStatus
    let module: String

    func body(content: Content) -> some View {
        content
            .onChange(of: module, initial: true) { status.show(module) }
            .onReceive(SyncCoordinator.shared.$syncState) { status.follow($0) }
            .onReceive(SyncCoordinator.shared.$settings) { status.use($0.backend) }
            .onReceive(ModuleSyncManager.shared.$pendingConflicts) { status.count($0.count) }
    }
}

/// More's line on the notes' sync.
struct NotesSyncRow: View {
    let status: NotesSyncStatus

    var body: some View {
        let state = status.state
        Label {
            Text(state.text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: state.symbol).foregroundStyle(state.color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("lamp.study.sync")
        .task { await status.check() }
    }
}

/// The mark More carries while the notes' sync needs attention, said too.
struct SyncTroubleMark: ViewModifier {
    let trouble: NotesSyncState?

    func body(content: Content) -> some View {
        content
            .accessibilityValue(trouble?.text ?? "")
            .overlay(alignment: .topTrailing) {
                if let trouble {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption2.weight(.bold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, trouble.color)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// Cell view for displaying a commentary unit
struct CommentaryUnitCell: View {
    let row: CommentaryPanelRow
    /// The panel's text: its size, typeface and line spacing.
    let text: LampToolText
    let onScriptureTap: ((Int, Int?) -> Void)?
    let onStrongsTap: ((String) -> Void)?
    let onFootnoteTap: ((String, CommentaryFootnote) -> Void)?
    /// Called instead of `onScriptureTap` when set, with which reference in
    /// which unit was tapped.
    var onScriptureOccurrenceTap: ((Int, Int?, CommentaryItemOccurrence) -> Void)? = nil
    /// A passage tapped in the unit's blocks, with the translation its link
    /// names.
    var onPassageTap: ((Int, Int?, String?) -> Void)? = nil
    /// A commentary place tapped in the unit's blocks: a note, or front
    /// matter, as core's link names it.
    var onCommentaryPlace: ((LampApplicationLink) -> Void)? = nil
    /// A place in a book tapped in the unit's blocks.
    var onBookPlace: ((BookPlaceLink) -> Void)? = nil
    var onDictionaryPlace: ((LampApplicationLink) -> Void)? = nil
    var hostPlaces: ModulePlaceOpener? = nil
    /// The volume's front matter, as its entry names it: given only to the
    /// panel's first row, above its trail.
    var frontMatterTitle: String? = nil
    var onFrontMatterTap: (() -> Void)? = nil

    var body: some View {
        if let frontMatterTitle, let onFrontMatterTap {
            VStack(alignment: .leading, spacing: 10) {
                CommentaryFrontMatterEntryButton(title: frontMatterTitle, text: text, action: onFrontMatterTap)
                trailAndUnit
            }
        } else {
            trailAndUnit
        }
    }

    @ViewBuilder
    private var trailAndUnit: some View {
        if row.outlineTrail.isEmpty {
            unitView
        } else {
            VStack(alignment: .leading, spacing: 6) {
                // One small line for the outline, so the comment starts high
                // in the panel instead of under a stack of headings.
                Text(row.outlineTrail.joined(separator: "  ›  ").uppercased())
                    .font(.system(size: max(11, text.size - 5), weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(LampTheme.caption)
                    // Wrapped in full: a chapter's opening line names every
                    // section it sits in, and cut to two lines it lost the
                    // nearest one, named nowhere else (found by Codex).
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel(row.outlineTrail.joined(separator: ", "))
                    .accessibilityAddTraits(.isHeader)
                unitView
            }
        }
    }

    private var unitView: some View {
        CommentaryUnitView(
            unit: row.drawn,
            abbreviations: row.abbreviations,
            style: .tool(text),
            blockStyle: .tool(text),
            onScriptureTap: onScriptureTap,
            onStrongsTap: onStrongsTap,
            onFootnoteTap: onFootnoteTap,
            onScriptureOccurrenceTap: onScriptureOccurrenceTap.map { tap in
                let unitIndex = row.index
                return { sv, ev, occurrence in
                    tap(sv, ev, CommentaryItemOccurrence(unit: unitIndex, occurrence: occurrence))
                }
            },
            onPassageTap: onPassageTap,
            onCommentaryPlace: onCommentaryPlace,
            onBookPlace: onBookPlace,
            dictionaryLanding: onDictionaryPlace.map { land in { land } },
            hostPlaces: hostPlaces
        )
    }
}

/// The one line that opens a volume's front matter: "Introduction to
/// Genesis", or "Front Matter" where it has several top-level sections.
struct CommentaryFrontMatterEntryButton: View {
    let title: String
    let text: LampToolText
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "book.pages")
                    .imageScale(.small)
                Text(title)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.forward")
                    .imageScale(.small)
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: max(12, text.size - 3), weight: .semibold))
            .foregroundStyle(.tint)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the volume's front matter")
    }
}

/// A reference's place in a chapter's commentary: its row's index in the
/// panel's rows, and where in that row's unit it sits.
struct CommentaryItemOccurrence: Hashable {
    let unit: Int
    let occurrence: CommentaryScriptureOccurrence
}

// MARK: - Notes Cell Data

struct RescueNoticeBanner: View {
    let notice: LampRescueNotice
    let manager: ModuleSyncManager
    var show: ((Int) -> Void)?
    @Environment(AppNavigator.self) private var navigator: AppNavigator?
    /// The reader's own, in a full-screen book.
    @Environment(\.studyNavigator) private var studyNavigator
    @State private var bookNames: [Int: String] = [:]

    var message: String {
        Self.message(notice, phoneWorkspace: manager.phoneWorkspaceNoticeID == notice.id)
    }

    static func message(_ notice: LampRescueNotice, phoneWorkspace: Bool = false) -> String {
        var message = "“\(notice.moduleName)” was deleted on another device. "
        if notice.noteCount > 0 {
            message += notice.noteCount == 1
                ? "1 note you wrote here hadn’t synced, so it was kept in My Notes."
                : "\(notice.noteCount) notes you wrote here hadn’t synced, so they were kept in My Notes."
            if notice.appended {
                message += notice.noteCount == 1
                    ? " It was added under an existing note."
                    : " At least one was added under an existing note."
            }
        } else {
            let titles = notice.writingTitles.map { "“\($0.isEmpty ? "Untitled" : $0)”" }
            let one = titles.count == 1
            message += titles.formatted(.list(type: .and)) + " hadn’t synced, so "
                + (one ? "it was kept in My Writing." : "they were kept in My Writing.")
            if notice.workspaceStayedUnderOldID || phoneWorkspace {
                message += (one ? " Its" : " Their") + " documents, review marks, sources and chats stay with the deleted module."
            }
        }
        if notice.droppedPictures { message += " Some pictures could not be kept." }
        return message
    }

    /// The reader's own navigator shows only the pages of its path.
    @discardableResult
    static func showWriting(
        _ id: String, in window: AppNavigator?, orReaders reader: AppNavigator?, store: WritingStore = .shared
    ) -> Task<Void, Never>? {
        (window ?? reader)?.openWriting(asScreen: window == nil) { await LinkedWriting.load(id: id, store: store) }
    }

    private func label(_ reference: Int) -> String {
        let book = reference / 1_000_000
        let name = bookNames[book] ?? "Book \(book)"
        let chapter = reference / 1000 % 1000
        let verse = reference % 1000
        return verse == 0 ? "\(name) \(chapter) - Introduction" : "\(name) \(chapter):\(verse)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let text = Text(verbatim: message)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if show != nil {
                ViewThatFits(in: .vertical) {
                    text
                    ScrollView { text }
                }
                .frame(maxHeight: 100)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                text
            }
            HStack(spacing: 20) {
                if let first = notice.writingIDs.first {
                    Button("Show") { Self.showWriting(first, in: navigator, orReaders: studyNavigator) }
                } else if let show, let first = notice.noteReferences.first {
                    if notice.noteReferences.count == 1 {
                        Button("Show") { show(first) }
                    } else {
                        Menu("Show") {
                            ForEach(notice.noteReferences, id: \.self) { reference in
                                Button(label(reference)) { show(reference) }
                            }
                        }
                        .task { bookNames = await Task.detached { canonicalBookNames }.value }
                    }
                }
                Button("Dismiss") {
                    Task { await manager.dismissRescueNotice(id: notice.id) }
                }
            }
            .buttonStyle(.borderless)
        }
        .font(.footnote)
        .id(notice.id)
    }
}

/// A claimed launch can precede the first listing. Only a loaded picker
/// may replace a saved selection, using the selection at display time.
struct NotesModulePicker {
    let rows: [(id: String, name: String)]

    @concurrent static func load(from database: ModuleDatabase) async throws -> Self? {
        do {
            let modules = try database.registry.getAllModules(type: .notes)
            return Self(rows: modules.map { ($0.id, $0.name) })
        } catch PhoneLibrary.ReadError.notesNotLoaded {
            return nil
        }
    }

    func fallback(for selection: String) -> String? {
        rows.contains { LampExactID.same($0.id, selection) } ? nil : rows.first?.id
    }
}

/// Only a successful read supplies a base for edits. A failed load keeps
/// the last saved notes but leaves no chapter open for editing.
struct NotesLoad {
    private(set) var scope: NotesScope?
    private(set) var isReadOnly = false
    private(set) var source: NotesStore.DraftSource?
    /// What this device had ended before the chapter was read.
    private(set) var since = 0
    /// Tells one load from the next, for an editor drawn from an earlier one.
    private(set) var number = 0
    var savedSections: [NoteSection] = []

    var displaySections: [NoteSection] {
        savedSections.isEmpty && !isReadOnly ? [.general(content: "")] : savedSections
    }

    @concurrent static func read(
        _ scope: NotesScope, store: NotesStore
    ) async -> Result<NotesStore.Chapter, Error> {
        do {
            return .success(try await store.readChapter(scope))
        } catch {
            return .failure(error)
        }
    }

    mutating func apply(_ result: Result<NotesStore.Chapter, Error>, for asked: NotesScope) {
        number &+= 1
        switch result {
        case .success(let fresh):
            savedSections = fresh.sections
            isReadOnly = fresh.isReadOnly
            source = fresh.source
            since = fresh.since
            scope = asked
        case .failure(let error):
            print("[Notes] Failed to load notes: \(error)")
            scope = nil
            source = nil
            isReadOnly = false
        }
    }

    mutating func clear() {
        number &+= 1
        scope = nil
        source = nil
        isReadOnly = false
        savedSections = []
    }

    static func sections(_ entries: [NoteEntry]) -> [NoteSection] {
        entries.sorted { $0.verse < $1.verse }.map { entry in
            let end = entry.endVerse
            var section: NoteSection
            if entry.verse == 0 {
                section = .general(content: entry.content)
            } else if end > entry.verse {
                section = .verseRange(start: entry.verse, end: end, content: entry.content)
            } else {
                section = .verse(entry.verse, content: entry.content)
            }
            section.footnotes = entry.footnotes
            section.mediaJson = entry.mediaJson
            section.stored = .init(entry: entry)
            return section
        }
    }
}

/// What a chapter's notes say, to tell whether a synced copy differs, byte
/// for byte as the store does.
private func noteFingerprint(_ sections: [NoteSection]) -> [LampExactID] {
    sections.map { section in
        LampExactID([section.id, section.content, section.mediaJson ?? "", String(describing: section.footnotes ?? [])]
            .joined(separator: "\u{1F}"))
    }
}

extension NoteSection {
    /// This note without `part`, where it begins or ends with a whole copy of
    /// it, set off by a blank line, its footnotes unchanged. As it is where
    /// it doesn't.
    func without(_ part: NoteSection) -> NoteSection {
        guard !part.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return self }
        var note = self
        if content.hasPrefix(part.content + "\n\n") {
            note.content = String(content.dropFirst((part.content + "\n\n").count))
        } else if content.hasSuffix("\n\n" + part.content) {
            note.content = String(content.dropLast(("\n\n" + part.content).count))
        } else {
            return self
        }
        for footnote in part.footnotes ?? [] {
            guard let index = note.footnotes?.firstIndex(where: { $0.id == footnote.id && $0.plainText == footnote.plainText }) else {
                return self
            }
            if !note.content.contains("[^\(footnote.id)]") { note.footnotes?.remove(at: index) }
        }
        return note
    }

    /// This note with another pane's words for its verse under its own, and
    /// that one's footnotes numbered on from its own. Where one of the two
    /// only goes on from the other, it is the longer.
    func joined(with other: NoteSection) -> NoteSection {
        func holds(_ note: NoteSection, _ words: NoteSection) -> Bool {
            let footnotes = [words, note].map { ($0.footnotes ?? []).map { [$0.id, $0.plainText] } }
            return (footnotes[0].isEmpty || footnotes[0] == footnotes[1])
                && (note.content.hasPrefix(words.content) || note.content.hasSuffix("\n\n" + words.content))
        }
        var note = self
        note.mediaJson = ModuleSyncManager.combinedMedia(mediaJson, other.mediaJson)
        if holds(self, other) { return note }
        if holds(other, self) {
            (note.content, note.footnotes) = (other.content, other.footnotes)
            return note
        }
        let own = footnotes ?? []
        let first = max(own.count, own.compactMap { Int($0.id) }.max() ?? 0) + 1
        var numbers: [String: String] = [:]
        var added = other.footnotes ?? []
        for index in added.indices {
            let number = String(first + index)
            numbers[added[index].id] = number
            added[index].id = number
        }
        let words = other.content.replacing(#/\[\^([^\]]+)\]/#) { "[^\(numbers[String($0.1)] ?? String($0.1))]" }
        note.content = content + "\n\n" + words
        note.footnotes = own.isEmpty && added.isEmpty ? footnotes : own + added
        return note
    }
}

/// One pane's drafts and their last successful base. Enqueue on main in
/// the turn that asked for the save. Only the debounce belongs to the asker.
@MainActor @Observable
final class NotesPane {
    var sections: [NoteSection] = []
    var load = NotesLoad()
    private(set) var generation = 0
    private(set) var isLoading = true
    private var tail: Task<Void, Never>?
    private var revision = 0
    var isSaving: Bool { tail != nil }
    private(set) var saveTask: Task<Void, Never>? { didSet { noteUnsaved() } }
    /// The rest an edit waits for before it is saved.
    @ObservationIgnored var debounce: () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
    private(set) var hasUnsavedNotes = false { didSet { noteUnsaved() } }

    /// What a link asks about before it takes the reader's page. No view has
    /// it: what is unsaved here can outlive the panel, and the pane with it.
    @ObservationIgnored let form = AppNavigator.Form()
    @ObservationIgnored private var note: ((_ isUnsaved: Bool, _ isSaving: Bool) -> Void)?
    @ObservationIgnored private var noted = (isUnsaved: false, isSaving: false)
    /// Saves begun that haven't landed, and answers to discard words that
    /// aren't carried out yet.
    @ObservationIgnored private var underWay = 0 { didSet { noteUnsaved() } }

    /// Words here are unsaved until their save has landed. It is on its way
    /// while one is due, running or to be tried again; not once it's for the
    /// person to answer, or to try again. Once the panel has closed, only a
    /// question still to be answered is theirs to settle.
    private func noteUnsaved() {
        let isSaving = underWay > 0 || saveTask != nil || triesAgain
        let isAsking = questions.contains { !$0.isAnswered && !$0.notes.isEmpty }
        let holds = isSaving || isAsking || !isClosed && (hasUnsavedNotes || !pendingEditorEdits.isEmpty)
        guard noted != (holds, isSaving) else { return }
        noted = (holds, isSaving)
        note?(holds, isSaving)
    }

    /// Counts saves that left the store with a note this pane hasn't shown,
    /// its own or another window's, for the view to read the chapter again.
    private(set) var unseenNotes = 0

    /// The panes that have read notes. Two can have one chapter: another
    /// window's, or one that has taken this one's place, as when the panel
    /// moves beside the passage.
    private static let panes = NSHashTable<NotesPane>.weakObjects()
    /// Where this one read them: a save here is news only to panes there.
    @ObservationIgnored private weak var database: ModuleDatabase?
    private func others(on store: NotesStore) -> [NotesPane] {
        Self.panes.allObjects.filter { $0 !== self && $0.database === store.database }
    }
    private let id = UUID()
    /// What another pane has stored at a verse, in its own words. A note
    /// changed here too keeps them, until this pane has read them.
    private struct Elsewhere {
        let pane: UUID
        let scope: NotesScope
        let section: NoteSection
        /// `unseenNotes` once this was told.
        let order: Int
        /// The load that brought it. An editor drawn from an earlier one can
        /// still hand its last words back.
        var load: Int?
    }
    @ObservationIgnored private var elsewhere: [Elsewhere] = []
    /// A note put in My Notes when its module went, by any pane: each one's
    /// words in it, and the draft last written, which the next replaces.
    private struct Recovered {
        weak var database: ModuleDatabase?
        let scope: NotesScope
        let verse: Int
        var words: [(pane: UUID, section: NoteSection)]
        var written: LampVerseNote
    }
    private static var recovered: [Recovered] = []
    /// Notes deleted since the load. An editor that still held one has
    /// nothing to give back.
    @ObservationIgnored private var deleted: Set<UUID> = []
    /// The note whose deletion is being confirmed.
    var deletionAsked: NoteDeletion?
    /// The note whose verses are being changed, in a sheet.
    var versesAsked: NoteTarget?
    /// The chapter a note on verses is being added to, in a sheet.
    var addAsked: NotesScope?

    /// The note open in the editor.
    var openNoteID: String?
    /// A note opened from outside the list, for the list to scroll to: it can
    /// be out of sight. Each is numbered, to be shown once.
    var noteToShow: String?
    private(set) var notesShown = 0
    /// The notes are up in a sheet of their own, over the reader.
    var isMaximized = false

    /// A question about this chapter's notes is on screen.
    var isAsking: Bool { deletionAsked != nil || versesAsked != nil || addAsked != nil }

    /// The notes must stay as they are for now: what is on its way to the
    /// store, or asked about, is the note on screen.
    var holdsNotes: Bool { isLoading || hasUnsavedNotes || isSaving || deletionAsked != nil }

    /// Notes here that storage doesn't have, as after a save that failed:
    /// a synced copy would put the stored ones over them. Compared as a load
    /// leaves them, a chapter with none showing one empty general note.
    var hasEditsNotYetStored: Bool {
        // An empty note, as the chapter's blank general note or a verse note
        // opened and left untyped, isn't an edit. White space is as empty.
        func edits(_ sections: [NoteSection]) -> [LampExactID] {
            noteFingerprint(sections.filter { $0.holdsText || !($0.mediaJson ?? "").isEmpty }.map { section in
                var section = section
                if !section.holdsText { section.content = "" }
                return section
            })
        }
        return edits(sections) != edits(load.savedSections)
    }

    /// The chapter a load is on its way to.
    private var asked: NotesScope?

    /// The chapters whose notes this pane can still save, in any module: the
    /// notes of one deleted here are saved in My Notes, at the same verses.
    var openFiles: OpenFiles.Held {
        let scopes = [asked, load.scope].compactMap { $0 } + pendingEditorEdits.map(\.scope)
        return .init(chapters: Set(scopes.map(\.chapterKey)))
    }

    struct RecoveryNotice: Identifiable {
        let id = UUID()
        let scope: NotesScope
        let caption: String

        func belongs(to target: NotesScope) -> Bool {
            NoteMedia.isKeptByVerse(target.moduleId) && scope.book == target.book && scope.chapter == target.chapter
        }
    }
    private(set) var recovery: RecoveryNotice?

    /// The note a picture is asked for, as its picker opened. A photo can take
    /// long to come down from iCloud, and by then the note open under the same
    /// ID can be another chapter's.
    struct PictureRequest: Equatable {
        let id = UUID()
        let since: Int
        let scope: NotesScope
        let sectionID: String
    }
    private(set) var pictureAsked: PictureRequest?

    func askForPicture(in sectionID: String) {
        pictureAsked = load.scope.map { .init(since: load.since, scope: $0, sectionID: sectionID) }
    }

    /// Keeps a picture in the folder of the note it was asked for, and names
    /// it in the note's media: what the editor shows it by. Nil, with nothing
    /// kept, where that note isn't the one here now with its editor open
    /// (`open`), where another was asked for since, or for one there is no
    /// file to show.
    func addPicture(
        _ image: UIImage, for asked: PictureRequest, open: String?, store: NotesStore, in write: PersonalWriteDoor.Entry
    ) throws -> (id: String, media: NotePictureMap)? {
        guard asked == pictureAsked, asked.sectionID == open, asked.since == load.since, asked.scope == load.scope,
              let index = sections.firstIndex(where: { $0.id == asked.sectionID }) else { return nil }
        let moduleId = asked.scope.moduleId, verseId = asked.scope.verseId(sections[index].verseStart ?? 0)
        let ref = try store.savePicture(image, moduleId: moduleId, verseId: verseId, in: write)
        let json = try NoteMedia.appending(ref, to: sections[index].mediaJson)
        let media = try store.picturesAfterAdding(ref, to: json, moduleId: moduleId, verseId: verseId, in: write)
        sections[index].mediaJson = json
        return media[ref.id] == nil ? nil : (ref.id, media)
    }

    /// Why nothing can be written here: notes aren't set up yet, a wipe is
    /// unfinished, or the module was deleted here with words typed in it
    /// still to save.
    var stopped: String? { notReadyNotice ?? stop }
    private var stop: String?
    var isReadOnly: Bool { load.isReadOnly || stopped != nil }

    /// Notes were refused, read or saved, as not set up yet.
    private(set) var notReady: ModuleDatabase.KindNotReady?
    /// Asked as it is shown: an editor hands back its last words after the
    /// save that stopped it.
    private var notReadyNotice: String? {
        notReady?.notice(holdingText: !Self.typed(sections, over: load.savedSections).isEmpty || !pendingEditorEdits.isEmpty
            || questions.contains { !$0.isAnswered && !$0.notes.isEmpty })
    }
    /// What stands in the place of a chapter that isn't here.
    var loadFailure: String { notReadyNotice ?? "Couldn’t load notes." }

    func refused(_ why: Error, holdingText: Bool) {
        if let why = why as? ModuleDatabase.KindNotReady { notReady = why }
        guard why as? PersonalWriteEnded == .unfinished else { return }
        stop = PersonalWriteEnded.notice(holdingText: holdingText)
    }

    // MARK: Words that can't be stored

    /// Words with nowhere to go that are leaving the screen, or never were on
    /// it: to copy, or let go.
    struct Unstored {
        let message: String
        let text: String
        /// What this device had ended before they were typed.
        let since: Int
        /// Lets go of these words for good.
        let discard: @MainActor () -> Void
        /// They were copied: no longer a question, though not let go of.
        let copied: @MainActor () -> Void

        /// Nothing is copied once a wipe has taken what they were typed in.
        @MainActor func ask(through door: PersonalWriteDoor) {
            let asked = Asked(self)
            TopAlert(title: "Notes Couldn’t Be Saved", message: message, buttons: [
                ("Copy Text", .default, {
                    guard let words = asked.words else { return }
                    if door.count == words.since { UIPasteboard.general.string = words.text }
                    words.copied()
                }),
                ("Discard", .destructive, { asked.words?.discard() })
            ]).show()
        }

        /// What the alert holds of them, and so of their pane: nothing after
        /// a wipe, though it stays up until it's answered.
        @MainActor private final class Asked {
            private(set) var words: Unstored?
            private var wiped: AnyCancellable?

            init(_ words: Unstored) {
                self.words = words
                wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.words?.copied()
                        self?.words = nil
                    }
                }
            }
        }
    }
    @ObservationIgnored private var ask: ((Unstored) -> Void)?
    /// The draft some notes were typed in. A module made again under the same
    /// ID is another, and so is the chapter once it is read again.
    private struct Draft: Equatable {
        let scope: NotesScope
        let localDeletions: Int
        let since: Int
        let load: Int
    }
    /// What one question showed, and whether the answer was to discard it. An
    /// editor that hands the same words back as it closes doesn't ask again.
    private struct Question {
        let id = UUID()
        let draft: Draft
        /// Those not stored since.
        var notes: Set<LampExactID>
        var isDiscarded = false
        var isAnswered = false
    }
    @ObservationIgnored private var questions: [Question] = [] { didSet { noteUnsaved() } }
    /// The panel has gone, and its place may be another's: anything still
    /// handed back is saved at once, and what can't be is asked about.
    @ObservationIgnored private(set) var isClosed = false { didSet { noteUnsaved() } }
    /// How often the panel was shown or closed.
    @ObservationIgnored private var closings = 0
    /// Closed with a save under way, it has one more try to come: until that
    /// fails there is nothing to ask.
    @ObservationIgnored private var triesAgain = false { didSet { noteUnsaved() } }
    /// The last save begun of all the notes here. It has the words of any
    /// before it.
    @ObservationIgnored private var lastSave = 0
    /// The module chosen was deleted here, and stays chosen while the pane
    /// holds words typed in it.
    private(set) var pickerWaits = false

    /// The notes in a draft with words its base lacks.
    private static func typed(_ draft: [NoteSection], over base: [NoteSection]) -> [NoteSection] {
        let stored = Set(noteFingerprint(base))
        return zip(draft, noteFingerprint(draft)).filter { $0.holdsText && !stored.contains($1) }.map { $0.0 }
    }

    private static func text(of sections: [NoteSection]) -> String {
        sections.map { section in
            let footnotes = (section.footnotes ?? []).map { "[^\($0.id)]: \($0.plainText)" }.joined(separator: "\n")
            return [sections.count > 1 ? section.displayTitle : "", section.content, footnotes]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
        }.joined(separator: "\n\n")
    }

    /// What was typed here and can't be stored, while the pane is stopped.
    var textToCopy: String? {
        guard stopped != nil else { return nil }
        let typed = Self.typed(sections, over: load.savedSections)
        return typed.isEmpty ? nil : Self.text(of: typed)
    }

    /// The words on screen were typed in a module deleted here since.
    private func holdsWordsOfDeleted(in database: ModuleDatabase) -> Bool {
        guard let scope = load.scope, load.since == database.personalWrites.count,
              NotesStore.deletedHere(scope, since: load.source?.localDeletions ?? 0, in: database) else { return false }
        return !Self.typed(sections, over: load.savedSections).isEmpty
    }

    private func stopForDeletion() {
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedNotes = true
        stop = WritingSaveLine.Access.notice("This module was deleted here.")
    }

    private func askAbout(
        _ draft: [NoteSection], over base: [NoteSection], in scope: NotesScope, source: NotesStore.DraftSource?,
        since: Int, load number: Int, store: NotesStore, after error: Error? = nil
    ) {
        guard since == store.database.personalWrites.count else { return }
        let deletions = source?.localDeletions ?? 0
        let asked = Draft(scope: scope, localDeletions: deletions, since: since, load: number)
        let typed = Self.typed(draft, over: base).filter { section in
            !questions.contains {
                ($0.isDiscarded ? $0.draft == asked : $0.draft.scope == scope && $0.draft.localDeletions == deletions)
                    && $0.notes.contains(noteFingerprint([section])[0])
            }
        }
        guard !typed.isEmpty else { return }
        let module = source?.name.map { "“\($0)”" } ?? "This module"
        let why = if store.deletedHere(scope, since: deletions) {
            "\(module) was deleted here, so your last changes to its notes couldn’t be saved."
        } else if error as? PersonalWriteEnded == .unfinished {
            "Lamp hasn’t finished clearing this device, so your last changes couldn’t be saved."
        } else {
            "Your last changes couldn’t be saved."
        }
        let message = if let error = error as? ModuleDatabase.KindNotReady { error.notice(holdingText: true) }
            else { "\(why) You can still copy your text." }
        let question = Question(draft: asked, notes: Set(noteFingerprint(typed)), isAnswered: ask == nil)
        questions.append(question)
        // The question holds the pane, and so the words, until it's answered:
        // the panel may have gone, and another there be opened on them.
        ask?(.init(message: message, text: Self.text(of: typed), since: since, discard: {
            self.discard(question.id, store: store)
        }, copied: {
            self.answered(question.id)
        }))
    }

    private func answered(_ question: UUID) {
        guard let index = questions.firstIndex(where: { $0.id == question }) else { return }
        questions[index].isAnswered = true
    }

    /// In turn with the saves, so none begun after it takes the words.
    private func discard(_ question: UUID, store: NotesStore) {
        guard let index = questions.firstIndex(where: { $0.id == question }) else { return }
        underWay += 1
        questions[index].isDiscarded = true
        questions[index].isAnswered = true
        revision &+= 1
        let ticket = revision
        let earlier = ([self] + others(on: store)).compactMap(\.tail)
        tail = Task {
            for save in earlier { await save.value }
            await dropDiscarded(store: store)
            if ticket == revision { tail = nil }
            underWay -= 1
        }
    }

    private func isDiscarded(_ note: NoteSection, in draft: Draft) -> Bool {
        questions.contains { $0.isDiscarded && $0.draft == draft && $0.notes.contains(noteFingerprint([note])[0]) }
    }

    /// Puts the notes discarded back as they were read, those still as they
    /// were asked about. The store has them so, or newer: a note that is as it
    /// was read is never written, and the panel reads the chapter again.
    /// Where the store can't be read, the page doesn't answer, or another note
    /// has the place, they stay as typed, and can be asked about again.
    private func dropDiscarded(store: NotesStore) async {
        // Once the panel is shown again, the same words are typed anew. Those
        // of an earlier load can still only be handed back late.
        defer { if !isClosed { questions.removeAll { $0.isDiscarded && $0.draft.load == load.number } } }
        guard questions.contains(where: \.isDiscarded), let scope = load.scope else { return }
        let draft = Draft(scope: scope, localDeletions: load.source?.localDeletions ?? 0, since: load.since, load: load.number)
        func dropped() -> [NoteSection] {
            Self.typed(sections, over: load.savedSections).filter { isDiscarded($0, in: draft) }
        }
        guard !dropped().isEmpty else { return }
        // A module deleted here has nothing left to read, or to save to.
        if !store.deletedHere(scope, since: draft.localDeletions) {
            let stored = try? await store.readChapter(scope)
            guard let stored, stored.since == draft.since, (stored.source?.localDeletions ?? 0) == draft.localDeletions else {
                questions.removeAll { $0.isDiscarded && $0.draft == draft }
                return
            }
        }
        // Typed since the editor's last report: newer than the question.
        if !isClosed, await !TipTapPagePool.shared.reportTyping(where: { $0.hasPrefix(scope.editorKeyPrefix) }) {
            questions.removeAll { $0.isDiscarded && $0.draft == draft }
            return
        }
        guard load.scope == scope, load.number == draft.load else { return }
        let gone = dropped(), leaving = Set(noteFingerprint(gone))
        guard !gone.isEmpty else { return }
        let kept = sections.filter { !leaving.contains(noteFingerprint([$0])[0]) }
        // A note given other verses left its row at the ones it had.
        let verses = Set(gone.flatMap { [$0.verseStart ?? 0] + $0.movedFrom })
        let held = Set(noteFingerprint(kept))
        // One still here with newer words, at other verses, is another note.
        // One deleted is open to an editor again.
        let rows = load.savedSections.filter {
            verses.contains($0.verseStart ?? 0) && !held.contains(noteFingerprint([$0])[0])
        }.map { row in deleted.contains(row.identity) || kept.contains { $0.identity == row.identity } ? row.renewed() : row }
        // With another note in a row's place, which is its first verse, saving
        // that one would take the row, and only the note asked about still has
        // the words of it.
        let taken = Set(kept.map { $0.verseStart ?? 0 })
        guard !rows.contains(where: { taken.contains($0.verseStart ?? 0) }) else {
            questions.removeAll { $0.isDiscarded && $0.draft == draft }
            return
        }
        let left = (kept + rows).sorted { ($0.verseStart ?? 0) < ($1.verseStart ?? 0) }
        sections = left.isEmpty ? [.general(content: "")] : left
        hasUnsavedNotes = hasEditsNotYetStored
        unseenNotes += 1
    }

    /// `noting` hears whether something here is unsaved, and whether it is
    /// being saved, for as long as the pane is kept.
    func appeared(noting: ((Bool, Bool) -> Void)? = nil, asking: @escaping (Unstored) -> Void) {
        ask = asking
        isClosed = false
        closings += 1
        // The words are on screen again: one that fails is theirs to retry.
        triesAgain = false
        note = noting
        noting?(noted.isUnsaved, noted.isSaving)
        if !isSaving { questions.removeAll { $0.isDiscarded && $0.draft.load == load.number } }
    }

    /// The panel has gone. Another in its place reads the notes at once, so a
    /// save doesn't wait until it's due; what one has failed to store is tried
    /// once more, then asked about.
    func closed(store: NotesStore, didSave: @escaping @MainActor () -> Void = {}) {
        isClosed = true
        closings += 1
        let closing = closings
        // One under way can still fail.
        triesAgain = isSaving
        flushNotes(store: store, didSave: didSave)
        guard triesAgain else { return }
        Task {
            await waitForSaves()
            // Shown again since, or closed again, which tries for itself.
            guard closing == closings else { return }
            triesAgain = false
            flushNotes(store: store, didSave: didSave)
        }
    }

    /// A wipe took the notes. What was on its way to them goes too.
    func forget() {
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedNotes = false
        pendingEditorEdits = []
        deletionAsked = nil
        recovery = nil
        stop = nil
        notReady = nil
        pickerWaits = false
        questions = []
        elsewhere = []
        deleted = []
        sections = []
        load.clear()
    }

    private var notesPickerGeneration = 0
    private(set) var modules: [(id: String, name: String)] = []

    /// Load notes modules for the picker
    func loadModules(from moduleDatabase: ModuleDatabase, selection: Binding<String>) async {
        do {
            notesPickerGeneration &+= 1
            let generation = notesPickerGeneration
            let picker = try await NotesModulePicker.load(from: moduleDatabase)
            guard generation == notesPickerGeneration else { return }
            guard let picker else {
                // A failed launch listing may have no sync pass to retry it.
                // The first successful refresh posts .notes and reloads us.
                await moduleDatabase.refreshNotesList()
                return
            }
            modules = picker.rows
            guard picker.fallback(for: selection.wrappedValue) != nil else { return pickerWaits = false }
            if holdsWordsOfDeleted(in: moduleDatabase) {
                // A save on its way can have stored them before the deletion.
                await waitForSaves()
                guard generation == notesPickerGeneration else { return }
            }
            pickerWaits = holdsWordsOfDeleted(in: moduleDatabase)
                && LampExactID.same(load.scope?.moduleId, selection.wrappedValue)
            guard !pickerWaits else { return stopForDeletion() }
            if let fallback = picker.fallback(for: selection.wrappedValue) { selection.wrappedValue = fallback }
        } catch {
            print("Failed to load notes modules: \(error)")
        }
    }

    func takeInSyncedNotes(
        _ chapter: NotesStore.Chapter, for scope: NotesScope, told: Int = .max, beforeReplacing: () -> Void
    ) -> Bool {
        defer { hasRead(scope, told: told) }
        guard chapter.isReadOnly != load.isReadOnly ||
                chapter.source != load.source ||
                chapter.sections.map(\.stored) != load.savedSections.map(\.stored) ||
                noteFingerprint(chapter.sections) != noteFingerprint(load.savedSections) else { return false }
        beforeReplacing()
        load.apply(.success(chapter), for: scope)
        sections = load.displaySections
        deleted = []
        Self.forgetRecovered(in: scope, of: database)
        return true
    }

    /// The chapter was read once this pane had been told of `told` saves.
    private func hasRead(_ scope: NotesScope, told: Int) {
        for index in elsewhere.indices where elsewhere[index].load == nil && elsewhere[index].order <= told
            && elsewhere[index].scope == scope {
            elsewhere[index].load = load.number
        }
    }

    /// Tells the other panes on a chapter what this one has stored there.
    private func tellOthers(
        _ draft: [NoteSection], over base: [NoteSection], in scope: NotesScope, except kept: [Int], store: NotesStore
    ) {
        func verse(_ section: NoteSection) -> Int { section.verseStart ?? 0 }
        let before = Dictionary(base.map { (verse($0), noteFingerprint([$0])) }, uniquingKeysWith: { first, _ in first })
        let written = draft.filter { section in
            let was = before[verse(section)]
            return (section.holdsText || was != nil) && was != noteFingerprint([section])
                && !kept.contains(scope.verseId(verse(section)))
        }
        let changed = Set(written.map(verse)).union(Set(before.keys).subtracting(draft.map(verse)))
        guard !changed.isEmpty else { return }
        for pane in others(on: store) where pane.load.scope == scope || pane.asked == scope {
            pane.unseenNotes += 1
            pane.elsewhere.removeAll {
                $0.scope == scope && changed.contains(verse($0.section))
                    // Another's words, which this one had read and has changed.
                    && ($0.pane == id || before[verse($0.section)] == noteFingerprint([$0.section]))
            }
            pane.elsewhere += written.filter(\.holdsText).map {
                Elsewhere(pane: id, scope: scope, section: $0, order: pane.unseenNotes)
            }
        }
    }

    /// What this pane is to add to its own words for a verse, changed over
    /// `was`: what others have stored there that it hasn't read.
    private func missed(
        at verse: Int, over was: NoteSection?, in scope: NotesScope, load number: Int
    ) -> [(pane: UUID, section: NoteSection)] {
        elsewhere.filter {
            $0.scope == scope && ($0.load ?? .max) > number && ($0.section.verseStart ?? 0) == verse
        }.compactMap { other in
            guard let was else { return (other.pane, other.section) }
            // The base already has those words, so the draft was made from them.
            if noteFingerprint([was]) == noteFingerprint([other.section]) { return nil }
            // That pane can have read this one's last words, and gone on
            // under them. The draft has them as they are now.
            return (other.pane, other.section.without(was))
        }
    }

    /// The draft as it is stored: a note changed both here and in another
    /// pane, since the load `number` it was drawn from, has the words of both.
    /// `recovered`: of one that is in My Notes by now, whoever has words there.
    private func joined(
        _ draft: [NoteSection], over base: [NoteSection], in scope: NotesScope, load number: Int, recovered: Bool = false
    ) -> [NoteSection] {
        guard recovered || elsewhere.contains(where: { $0.scope == scope }) else { return draft }
        return draft.map { section in
            let was = base.first { $0.verseStart == section.verseStart }
            guard section.holdsText, was.map({ noteFingerprint([$0]) != noteFingerprint([section]) }) ?? true else {
                return section
            }
            // Just moved onto a note this pane hasn't read, which refuses it.
            if !recovered, was == nil, !section.movedFrom.isEmpty { return section }
            let verse = section.verseStart ?? 0
            let others = (recovered ? earlierRecovery(of: verse, in: scope).map { Self.recovered[$0].words } : nil)
                ?? missed(at: verse, over: was, in: scope, load: number)
            return others.filter { $0.pane != id }.reduce(section) { $0.joined(with: $1.section) }
        }
    }

    /// Each verse's note as this pane last knew its module to have it.
    private func held(over base: [NoteSection], in scope: NotesScope, load number: Int) -> [NoteSection] {
        let told = elsewhere.filter { $0.scope == scope && ($0.load ?? .max) > number }.map(\.section)
        return Array(Dictionary((base + told).map { ($0.verseStart ?? 0, $0) }, uniquingKeysWith: { $1 }).values)
    }

    private func earlierRecovery(of verse: Int, in scope: NotesScope) -> Int? {
        Self.recovered.firstIndex { $0.database === database && $0.scope == scope && $0.verse == verse }
    }

    private func earlierRecoveries(in scope: NotesScope) -> [Int: LampVerseNote] {
        Dictionary(uniqueKeysWithValues: Self.recovered.filter { $0.database === database && $0.scope == scope }
            .map { (scope.verseId($0.verse), $0.written) })
    }

    private func didRecover(
        _ note: LampVerseNote, of draft: [NoteSection], over base: [NoteSection], in scope: NotesScope, load number: Int
    ) {
        let verse = note.reference - scope.verseId(0)
        guard let own = draft.first(where: { ($0.verseStart ?? 0) == verse && $0.holdsText }) else { return }
        guard let index = earlierRecovery(of: verse, in: scope) else {
            let others = missed(at: verse, over: base.first { ($0.verseStart ?? 0) == verse }, in: scope, load: number)
            Self.recovered.append(.init(database: database, scope: scope, verse: verse,
                                        words: others.filter { $0.pane != id } + [(id, own)], written: note))
            return
        }
        Self.recovered[index].written = note
        if let mine = Self.recovered[index].words.firstIndex(where: { $0.pane == id }) {
            Self.recovered[index].words[mine].section = own
        } else {
            Self.recovered[index].words.append((id, own))
        }
    }

    static func remembersRecovered(of database: ModuleDatabase) -> Bool {
        recovered.contains { $0.database === database }
    }

    /// Once its module is here again, or a wipe has taken it all.
    static func forgetRecovered(in scope: NotesScope? = nil, of database: ModuleDatabase?) {
        recovered.removeAll {
            $0.database == nil || $0.database === database && (scope == nil || $0.scope == scope)
        }
    }

    /// The draft's notes as a save leaves the rows of those it changes.
    private static func asWritten(_ draft: [NoteSection], over base: [NoteSection]) -> [NoteSection] {
        let changed = changed(draft, over: base)
        return draft.map { section in
            guard changed.contains(section.identity) else { return section }
            var section = section
            section.stored?.wasWritten()
            return section
        }
    }

    /// The draft's notes that aren't in the base as they are: `same`, for a
    /// whole chapter at once.
    private static func changed(_ draft: [NoteSection], over base: [NoteSection]) -> Set<UUID> {
        func key(_ section: NoteSection) -> [LampExactID?] {
            noteFingerprint([section]) + [section.stored?.ownTitle.map { LampExactID($0) }]
        }
        let before = Set(base.map(key))
        return Set(draft.filter { !before.contains(key($0)) }.map(\.identity))
    }

    /// The section for a note on a verse, added if there is none. Verse 0, a
    /// psalm's title, has the chapter note: both are stored there.
    func section(forVerse verse: Int) -> String {
        if let existing = sections.first(where: { section in
            guard let start = section.verseStart else { return verse < 1 }
            return (start...(section.verseEnd ?? start)).contains(verse)
        }) {
            return existing.id
        }
        let section: NoteSection = verse < 1 ? .general(content: "") : .verse(verse, content: "")
        insert(section)
        return section.id
    }

    /// Where a note is in the list now; nil once the pane has another
    /// chapter's notes, or the note has gone.
    func index(of target: NoteTarget?) -> Int? {
        guard let target, target.scope == load.scope else { return nil }
        return sections.firstIndex { $0.id == target.sectionID }
    }

    /// The note these verses overlap, other than the one being changed.
    func section(overlapping start: Int, _ end: Int, besides target: NoteTarget? = nil) -> NoteSection? {
        let own = index(of: target)
        return sections.indices.first { index in
            guard index != own, let first = sections[index].verseStart else { return false }
            return start <= sections[index].verseEnd ?? first && end >= first
        }.map { sections[$0] }
    }

    /// Closes the sheet and opens the note its verses overlap, both at once:
    /// between them the place would be let go, and the notes with it.
    func editInstead(_ section: NoteSection) {
        addAsked = nil
        versesAsked = nil
        open(section.id)
    }

    func open(_ id: String) {
        openNoteID = id
        noteToShow = id
        notesShown += 1
    }

    /// The list is at a note it was asked for; another can have been since.
    func showed(_ serial: Int) {
        if serial == notesShown { noteToShow = nil }
    }

    func canAdd(_ start: Int, _ end: Int, in scope: NotesScope?) -> Bool {
        scope != nil && scope == load.scope && !isReadOnly && section(overlapping: start, end) == nil
    }

    func canChange(_ target: NoteTarget?) -> Bool { !isReadOnly && index(of: target) != nil }

    /// Adds a blank note on these verses to the chapter it was asked for in,
    /// and to no other.
    func addSection(_ start: Int, _ end: Int, in scope: NotesScope?) -> String? {
        guard canAdd(start, end, in: scope) else { return nil }
        let section: NoteSection = end > start
            ? .verseRange(start: start, end: end, content: "") : .verse(start, content: "")
        insert(section)
        return section.id
    }

    /// Moves a note to other verses, in the chapter it was opened in. Its
    /// pictures go with it, filed under the verse it starts at.
    func changeVerses(
        of target: NoteTarget?, to start: Int, _ end: Int, store: NotesStore, in write: PersonalWriteDoor.Entry
    ) -> Bool {
        guard canChange(target), let scope = target?.scope, let index = index(of: target),
              section(overlapping: start, end, besides: target) == nil else { return false }
        let section = sections[index]
        if let old = section.verseStart, old != start {
            do {
                try store.movePictures(
                    moduleId: scope.moduleId, from: scope.verseId(old), to: scope.verseId(start),
                    mediaJson: section.mediaJson, in: write
                )
            } catch {
                print("[Notes] Failed to move a note's pictures: \(error)")
                if error is ModuleDatabase.KindNotReady { refused(error, holdingText: hasEditsNotYetStored) }
                return false
            }
        }
        forgetPage(of: section.id)
        sections.remove(at: index)
        insert(section.changingVerses(start: start, end: end))
        return true
    }

    func delete(_ target: NoteTarget?) -> Bool {
        guard canChange(target), let index = index(of: target) else { return false }
        deleteSection(at: index)
        return true
    }

    /// Among the others by its first verse, after the chapter note.
    private func insert(_ section: NoteSection) {
        let start = section.verseStart ?? 0
        sections.insert(section, at: sections.firstIndex { ($0.verseStart ?? 0) > start } ?? sections.count)
    }

    /// Deletes a verse note; the chapter note is emptied, as it is always
    /// there. The last note leaves an empty chapter note, as a load shows a
    /// chapter with none. A warm editor page can still hold a deleted note's
    /// text, and gives none back.
    func deleteSection(at index: Int) {
        if !sections[index].isGeneral { deleted.insert(sections[index].identity) }
        if let scope = load.scope { TipTapPagePool.shared.discardDocument(scope.editorKey(sections[index].id)) }
        guard sections[index].isGeneral else {
            var kept = sections
            kept.remove(at: index)
            sections = kept.isEmpty ? [.general(content: "")] : kept
            return
        }
        sections[index].content = ""
        sections[index].footnotes = nil
        sections[index].mediaJson = nil
        sections[index].stored = nil
    }

    /// Changes a section's text from outside its editor. The section then
    /// loads afresh when it opens, not from a page still holding it as it was.
    func rewriteText(ofSectionAt index: Int, _ change: (inout String) -> Void) {
        let before = sections[index].content
        change(&sections[index].content)
        if sections[index].content != before { forgetPage(of: sections[index].id) }
    }

    func forgetPage(of sectionId: String) {
        guard let key = load.scope?.editorKey(sectionId) else { return }
        TipTapPagePool.shared.forgetDocuments { $0 == key }
    }

    /// Deletes a footnote and its markers, and numbers the rest again.
    func deleteFootnote(id: String, fromSectionAt index: Int) {
        let kept = (sections[index].footnotes ?? []).filter { $0.id != id }
        sections[index].footnotes = kept.isEmpty ? nil : kept.enumerated().map { i, footnote in
            UserNotesFootnote(id: String(i + 1), content: footnote.content, type: footnote.type)
        }
        rewriteText(ofSectionAt: index) { Self.removeFootnoteMarker(id, from: &$0) }
    }

    private static func removeFootnoteMarker(_ deletedId: String, from content: inout String) {
        // Remove the deleted footnote's marker
        content = content.replacingOccurrences(of: "[^\(deletedId)]", with: "")

        // Renumber remaining markers to match new footnote IDs
        // Old IDs that were higher than deleted get decremented
        if let deletedNum = Int(deletedId) {
            // Find all markers with numbers higher than deleted and decrement them
            let pattern = #"\[\^(\d+)\]"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let nsContent = content as NSString
                let matches = regex.matches(in: content, range: NSRange(location: 0, length: nsContent.length))

                // Process matches in reverse order to avoid range shifting issues
                for match in matches.reversed() {
                    if let numRange = Range(match.range(at: 1), in: content) {
                        if let num = Int(content[numRange]), num > deletedNum {
                            let newNum = num - 1
                            let fullRange = Range(match.range, in: content)!
                            content.replaceSubrange(fullRange, with: "[^\(newNum)]")
                        }
                    }
                }
            }
        }

        // Clean up double spaces
        while content.contains("  ") {
            content = content.replacingOccurrences(of: "  ", with: " ")
        }

        content = content.trimmingCharacters(in: .whitespaces)
    }

    // A closing editor may no longer have a visible draft. Keep its last edit
    // separate so retrying it cannot dirty a replacement with the same scope.
    struct PendingEditorEdit {
        let scope: NotesScope
        let source: NotesStore.DraftSource?
        let section: NoteSection
        let content: String
        /// The load its section was drawn from.
        let load: Int
        let since: Int
    }
    private(set) var pendingEditorEdits: [PendingEditorEdit] = [] { didSet { noteUnsaved() } }

    /// What a section's editor is given: the chapter it writes to, whose
    /// files it holds, and where its text goes.
    struct Editing {
        let scope: NotesScope?
        var wrote: (String) -> Void
    }

    func editing(
        _ section: NoteSection, store: NotesStore, didSave: @escaping @MainActor () -> Void = {}
    ) -> Editing {
        Editing(scope: load.scope) { [
            self, scope = load.scope, number = load.number, source = load.source, since = load.since
        ] in
            noteEditorWrote(
                $0, section: section, in: scope, load: number, source: source, store: store, since: since,
                didSave: didSave
            )
        }
    }

    /// What the person typed in a section, from the editor. The editor hands
    /// back its last few keystrokes as it lets go, which can be after the
    /// notes on screen have changed; those are saved to the notes they were
    /// typed in. `number` is the load the editor's section was drawn from.
    func noteEditorWrote(
        _ content: String, section: NoteSection, in scope: NotesScope?, load number: Int,
        source: NotesStore.DraftSource?, store: NotesStore, since: Int,
        didSave: @escaping @MainActor () -> Void = {}
    ) {
        guard let scope else { return }
        guard !deleted.contains(section.identity) else { return }
        var written = section
        written.content = content
        guard !isDiscarded(written, in: Draft(
            scope: scope, localDeletions: source?.localDeletions ?? 0, since: since, load: number
        )) else { return }
        // Moved since, and changed by another editor: newer words than these,
        // which are asked about. The view gives an editor the note as it is,
        // so one that goes on with its own words is never taken for another.
        if scope == load.scope, number == load.number, let moved = sections.first(where: { $0.identity == section.identity }),
           moved.verseStart != section.verseStart, moved.content != section.content {
            if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, content != moved.content {
                askAbout([written], over: [], in: scope, source: source, since: since, load: number, store: store)
            }
            return
        }
        if scope == load.scope, since == load.since, (source?.localDeletions ?? 0) == (load.source?.localDeletions ?? 0),
           let index = sections.firstIndex(where: { $0.identity == section.identity })
            ?? Self.index(of: section, in: sections) ?? sections.firstIndex(where: { moved in
               // Given other verses while its editor was open, not another
               // note that was once at the same verse.
               section.verseStart.map(moved.movedFrom.contains) == true && moved.content == section.content
           }),
           number == load.number || Self.same(sections[index], section) {
            guard sections[index].content != content else { return }
            sections[index].content = content
            scheduleSave(store: store, didSave: didSave)
        } else {
            save(in: scope, store: store, lateEdit: (section, content), load: number, heldSource: source, since: since,
                 didSave: didSave)
        }
    }

    func scheduleSave(store: NotesStore, didSave: @escaping @MainActor () -> Void = {}) {
        // A sheet can still call back after a failed load leaves no chapter to save.
        guard let scope = load.scope, !isReadOnly else {
            // New words, after those before them were discarded, or the last
            // of an editor closed by what stopped the pane.
            if isClosed || stopped != nil, load.scope != nil, hasEditsNotYetStored { hasUnsavedNotes = true }
            if isClosed { flushNotes(store: store, didSave: didSave) }
            return
        }
        saveTask?.cancel()
        hasUnsavedNotes = true
        // The editor can hand back its last keystrokes as the pane closes.
        // The load must see that save before it replaces the draft.
        if isLoading || isClosed {
            flushNotes(store: store, didSave: didSave)
            return
        }
        // A picture just added, or copied to the verse a note moved to, has
        // no row naming it yet, and the pane can close before the save.
        let files = OpenFiles.Hold(notes: scope)
        saveTask = Task {
            defer { files.end() }
            do { try await debounce() }
            catch { return }
            guard !Task.isCancelled else { return }
            saveTask = nil
            flushNotes(store: store, didSave: didSave)
        }
    }

    func flushNotes(store: NotesStore, didSave: @escaping @MainActor () -> Void = {}) {
        // Don't queue an older retry behind a newer edit already in flight.
        if !isSaving {
            for edit in pendingEditorEdits {
                save(in: edit.scope, store: store, lateEdit: (edit.section, edit.content), load: edit.load,
                     heldSource: edit.source, since: edit.since, didSave: didSave)
            }
        }
        guard hasUnsavedNotes, let scope = load.scope else { return }
        saveTask?.cancel()
        saveTask = nil
        hasUnsavedNotes = false
        save(in: scope, store: store, since: load.since, didSave: didSave)
    }

    /// `lateEdit`: an editor's last keystrokes, handed back after its section
    /// left the pane, with the section as the editor held it. They are saved
    /// against that, never against notes the editor didn't show. `number` is
    /// the load that section was drawn from.
    @discardableResult
    func save(
        in scope: NotesScope, store: NotesStore,
        lateEdit: (section: NoteSection, content: String)? = nil, load number: Int? = nil,
        heldSource: NotesStore.DraftSource? = nil,
        since: Int, didSave: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never> {
        revision &+= 1
        let ticket = revision
        if lateEdit == nil { lastSave = ticket }
        // Another pane's too: this one must know what that one stores.
        let earlier = ([self] + others(on: store)).compactMap(\.tail)
        let files = OpenFiles.Hold(notes: scope)
        underWay += 1
        let task = Task {
            var isUnderWay = true
            /// Stored, or not to be: publishing it is no longer the words' wait.
            @MainActor func landed() {
                if isUnderWay { underWay -= 1 }
                isUnderWay = false
            }
            defer {
                landed()
                files.end()
            }
            for save in earlier { await save.value }
            defer { if ticket == revision { tail = nil } }
            let source = lateEdit == nil ? load.source : heldSource
            let localDeletions = source?.localDeletions ?? 0
            let base: [NoteSection]
            let draft: [NoteSection]
            if let lateEdit {
                pendingEditorEdits.removeAll {
                    $0.scope == scope && $0.section.id == lateEdit.section.id &&
                    ($0.source?.localDeletions ?? 0) == localDeletions
                }
                guard lateEdit.section.content != lateEdit.content else { return }
                var edited = lateEdit.section
                edited.content = lateEdit.content
                base = [lateEdit.section]
                draft = [edited]
            } else {
                await dropDiscarded(store: store)
                guard scope == load.scope else { return }
                base = load.savedSections
                draft = sections
                // This draft also covers a failed write ahead of us.
                hasUnsavedNotes = false
            }
            var written = joined(draft, over: base, in: scope, load: number ?? load.number)
            do {
                var kept: [Int] = [], lost: [Int] = []
                do {
                    // The usual deleted-module decision. Recovery rethrows for
                    // one deleted here, whether or not another has its ID now.
                    if store.deletedHere(scope, since: localDeletions) {
                        throw ModuleSyncError.moduleNotEditable(scope.moduleId)
                    }
                    (kept, lost) = try await store.saveChapter(written, base: base, in: scope, localDeletions: localDeletions, since: since)
                    tellOthers(Self.asWritten(draft, over: base), over: base, in: scope, except: kept, store: store)
                    Self.forgetRecovered(in: scope, of: database)
                    if recovery != nil, scope == load.scope { recovery = nil }
                    if notReady != nil { notReady = nil }
                } catch where error is PersonalWriteEnded || error is ModuleDatabase.KindNotReady {
                    throw error
                } catch {
                    let from = number ?? load.number
                    let recovering = joined(draft, over: base, in: scope, load: from, recovered: true)
                    written = recovering
                    do {
                        if let result = try await store.recoverChapter(
                            recovering, base: base, in: scope, source: source,
                            held: held(over: base, in: scope, load: from), earlier: earlierRecoveries(in: scope),
                            after: error, since: since,
                            recovered: { didRecover($0, of: draft, over: base, in: scope, load: from) }
                        ) {
                            let notice = RecoveryNotice(scope: scope, caption: result.caption(source?.name))
                            if let current = load.scope, current == scope || notice.belongs(to: current) {
                                recovery = notice
                            }
                        }
                    } catch let ended as PersonalWriteEnded {
                        throw ended
                    } catch where store.deletedHere(scope, since: localDeletions) && Self.typed(draft, over: base).isEmpty {
                        // The module took all there was.
                    }
                    for pane in others(on: store) where pane.load.scope == scope || pane.asked == scope {
                        pane.unseenNotes += 1
                    }
                }
                // Stored after all, they are no longer a question's.
                for index in questions.indices
                where questions[index].draft.scope == scope && questions[index].draft.localDeletions == localDeletions {
                    questions[index].notes.subtract(noteFingerprint(draft))
                }
                // The chapter read again shows neither.
                askAbout(draft.filter { lost.contains(scope.verseId($0.verseStart ?? 0)) }, over: [], in: scope,
                         source: source, since: since, load: number ?? load.number, store: store)
                if scope == load.scope, localDeletions == (load.source?.localDeletions ?? 0) {
                    let saved = Self.saved(draft, over: base, in: scope)
                    var isUnseen = !kept.isEmpty || noteFingerprint(written) != noteFingerprint(draft)
                    if lateEdit == nil {
                        load.savedSections = saved
                    } else if let index = load.savedSections.firstIndex(where: { Self.same($0, base[0]) }) {
                        load.savedSections[index] = saved[0]
                    } else {
                        isUnseen = true
                    }
                    if isUnseen { unseenNotes += 1 }
                    let changed = Self.changed(draft, over: base)
                    for index in sections.indices where changed.contains(sections[index].identity) {
                        sections[index].stored?.wasWritten()
                    }
                }
            } catch PersonalWriteEnded.wiped {
                return
            } catch {
                refused(error, holdingText: true)
                let isDeleted = store.deletedHere(scope, since: localDeletions)
                if let lateEdit {
                    // A deletion under way can fail, and the words be saved.
                    if !isClosed, !isDeleted, store.database.moduleDeletions(scope.moduleId).pending > 0 {
                        pendingEditorEdits.append(.init(scope: scope, source: source, section: lateEdit.section,
                                                        content: lateEdit.content, load: number ?? load.number,
                                                        since: since))
                    } else {
                        // Never on screen, or not since. Tried again later,
                        // they could go over newer ones.
                        askAbout(draft, over: base, in: scope, source: source, since: since,
                                 load: number ?? load.number, store: store, after: error)
                    }
                } else if scope == load.scope {
                    hasUnsavedNotes = true
                    if isDeleted { stopForDeletion() }
                    if isClosed, !triesAgain, ticket == lastSave {
                        askAbout(sections, over: base, in: scope, source: source, since: since, load: load.number,
                                 store: store, after: error)
                    }
                }
                print("[Notes] Failed to save notes: \(error)")
                return
            }
            // Stored. The pass that publishing asks for can take what a
            // deleted note left.
            landed()
            files.end()
            do {
                try await store.publish(moduleId: scope.moduleId)
                didSave()
            } catch {
                print("[Notes] Failed to publish notes: \(error)")
            }
        }
        tail = task
        return task
    }

    /// The base after a save: a section with nothing in it has nothing behind
    /// it, whatever white space was typed there, unless it still stands for
    /// the row it came from.
    private static func saved(
        _ draft: [NoteSection], over base: [NoteSection], in scope: NotesScope
    ) -> [NoteSection] {
        let draft = asWritten(draft, over: base)
        // A note typed where an empty one was moved from has taken its row.
        let typed = Set(draft.filter(\.holdsText).map { scope.verseId($0.verseStart ?? 0) })
        return draft.map { section in
            var section = section
            if section.holdsText {
                let verseId = scope.verseId(section.verseStart ?? 0)
                section.stored?.reference = verseId
            } else if let reference = section.stored?.reference, !typed.contains(reference),
                      let row = section.emptyRow(in: base) {
                section.content = row.content
            } else {
                section.stored = nil
                section.content = ""
            }
            return section
        }
    }

    /// Whether two sections show the same note. A note typed or moved here
    /// names its stored row only once it is read back, so that isn't compared.
    private static func same(_ a: NoteSection, _ b: NoteSection) -> Bool {
        noteFingerprint([a]) == noteFingerprint([b]) && LampExactID.same(a.stored?.ownTitle, b.stored?.ownTitle)
    }

    /// The section by its ID, or by its first verse once its range has changed.
    private static func index(of section: NoteSection, in sections: [NoteSection]) -> Int? {
        sections.firstIndex { $0.id == section.id }
            ?? sections.firstIndex { $0.verseStart == section.verseStart }
    }

    func waitForSaves() async {
        while let tail { await tail.value }
    }

    /// Has every other pane on a chapter store what it holds of it.
    private func waitForOthers(on asked: NotesScope, store: NotesStore, didSave: @escaping @MainActor () -> Void) async {
        for pane in others(on: store) where pane.load.scope == asked || pane.pendingEditorEdits.contains(where: { $0.scope == asked }) {
            pane.flushNotes(store: store, didSave: didSave)
            await pane.waitForSaves()
        }
    }

    /// A later load supersedes this one. A save joining during the read
    /// makes it stale, so wait again before replacing the draft and base.
    func loadNote(
        _ asked: NotesScope, store: NotesStore, didSave: @escaping @MainActor () -> Void = {}
    ) async -> Bool {
        generation &+= 1
        let request = generation
        isLoading = true
        self.asked = asked
        database = store.database
        Self.panes.add(self)
        defer { if request == generation { self.asked = nil } }
        flushNotes(store: store, didSave: didSave)
        var retried = false
        while request == generation {
            await waitForOthers(on: asked, store: store, didSave: didSave)
            await waitForSaves()
            guard request == generation else { return false }
            // A write already in flight can fail after the switch was asked
            // for. Retry once, then keep the draft for the next explicit retry.
            // Words a deletion took the module from have no other try.
            if hasUnsavedNotes, !holdsWordsOfDeleted(in: store.database) {
                guard !retried else {
                    isLoading = false
                    return false
                }
                retried = true
                flushNotes(store: store, didSave: didSave)
                continue
            }
            let before = revision, told = unseenNotes, wasUnsaved = hasUnsavedNotes
            let result = await NotesLoad.read(asked, store: store)
            guard request == generation, before == revision else { continue }
            // An editor closed by what stopped the pane gave its last words
            // back meanwhile. They stay on screen, or are saved first.
            if hasUnsavedNotes, !wasUnsaved { continue }
            let door = store.database.personalWrites
            // Read before a wipe that has since committed.
            if case .success(let chapter) = result, chapter.since != door.count { continue }
            if let leaving = load.scope, holdsWordsOfDeleted(in: store.database) {
                askAbout(sections, over: load.savedSections, in: leaving, source: load.source, since: load.since,
                         load: load.number, store: store)
                hasUnsavedNotes = false
            }
            isLoading = false
            stop = door.isUnfinished ? PersonalWriteEnded.notice(holdingText: false) : nil
            if case .failure(let error) = result { notReady = error as? ModuleDatabase.KindNotReady } else { notReady = nil }
            let last = load.scope
            load.apply(result, for: asked)
            if let recovery, !recovery.belongs(to: asked) { self.recovery = nil }
            guard load.scope != nil else { return false }
            sections = load.displaySections
            deleted = []
            Self.forgetRecovered(in: asked, of: database)
            elsewhere.removeAll { $0.scope != asked && $0.scope != last }
            hasRead(asked, told: told)
            return true
        }
        return false
    }
}

/// Data for a single note section in the UIKit list
struct NoteSectionData: Equatable {
    let verse: Int  // verseStart or 0 for general section
    let section: NoteSection

    static func == (lhs: NoteSectionData, rhs: NoteSectionData) -> Bool {
        lhs.verse == rhs.verse &&
        lhs.section.id == rhs.section.id &&
        lhs.section.content == rhs.section.content &&
        lhs.section.mediaJson == rhs.section.mediaJson &&

        lhs.section.footnotes?.count == rhs.section.footnotes?.count &&
        lhs.section.footnotes?.map { $0.id } == rhs.section.footnotes?.map { $0.id } &&
        lhs.section.footnotes?.map { $0.content.plainText } == rhs.section.footnotes?.map { $0.content.plainText }
    }
}

/// A row of the notes list: the chapter's highlights, or a note.
enum NotesListItem: Equatable {
    case highlights([ChapterHighlightRow])
    case section(NoteSectionData)

    var rowID: String {
        switch self {
        case .highlights: "highlights"
        case .section(let data): data.section.id
        }
    }
}

/// A highlight of the chapter, as the notes list it: the words it marks,
/// cut short with an ellipsis where it starts or ends inside its verse, and
/// the name of its theme, if its colour and style have one.
struct ChapterHighlightRow: Identifiable, Equatable {
    let id: Int64
    let verseId: Int
    let color: HighlightColor
    let style: HighlightStyle
    let words: String
    let theme: String?

    var reference: String { "\((verseId / 1000) % 1000):\(verseId % 1000)" }

    /// The rows for a chapter's highlights, in verse order: reads their
    /// verses and their sets' themes, so off the main thread.
    nonisolated static func load(_ highlights: [HighlightEntry], translationId: String?) async -> [ChapterHighlightRow] {
        let sorted = highlights.sorted { ($0.ref, $0.sc) < ($1.ref, $1.sc) }
        var themes: [LampExactID: [HighlightTheme]] = [:]
        let store = HighlightStore(database: .shared)
        for id in Set(highlights.map({ LampExactID($0.setId) })) {
            themes[id] = (try? await store.themes(setID: id.string)) ?? []
        }
        var texts: [Int: [Character]] = [:]
        return sorted.compactMap { highlight in
            guard let id = highlight.id else { return nil }
            if texts[highlight.ref] == nil, let translationId,
               let text = try? TranslationDatabase.shared.getVerse(translationId: translationId, ref: highlight.ref)?.text {
                // As the reader shows it, which the offsets count into
                let shown = stripStrongsAnnotations(text)
                texts[highlight.ref] = Array(shown)
            }
            let text = texts[highlight.ref] ?? []
            let start = min(max(highlight.sc, 0), text.count)
            let end = min(max(highlight.ec, start), text.count)
            var words = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if start > 0 { words = "…" + words }
            if end < text.count { words += "…" }
            return ChapterHighlightRow(
                id: id,
                verseId: highlight.ref,
                color: highlight.highlightColor,
                style: highlight.highlightStyle,
                words: words,
                theme: themes[LampExactID(highlight.setId)]?.first {
                    $0.highlightColor == highlight.highlightColor && $0.highlightStyle == highlight.highlightStyle
                }?.name
            )
        }
    }
}

/// The chapter's highlights at the head of its notes, as the Mac's study
/// pane lists them, with the way to all of them in Search.
struct ChapterHighlightsSection: View {
    let title: String
    let rows: [ChapterHighlightRow]
    let currentVerse: Int
    let font: Font
    let onSelect: (Int) -> Void
    let onShowAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("All Highlights", action: onShowAll)
                    .font(.subheadline)
            }
            .padding(.bottom, 2)
            ForEach(rows) { row in
                Button {
                    onSelect(row.verseId)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(row.color.color)
                            .frame(width: 3, height: 16)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                        Text(row.reference)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            if let theme = row.theme {
                                Text(theme)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            Text(row.words)
                                .font(font)
                                .foregroundStyle(.primary)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .background(
                        row.verseId == currentVerse ? Color.accentColor.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(row.verseId == currentVerse ? .isSelected : [])
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
}

/// A note a sheet is about, by its chapter and its name there. Its place in
/// the list can be another note's by the time the sheet is answered.
struct NoteTarget: Equatable {
    let scope: NotesScope
    let sectionID: String
}

struct NoteDeletion: Equatable {
    let scope: NotesScope
    let sectionID: String
    let maximized: Bool

    func index(in sections: [NoteSection], scope current: NotesScope?) -> Int? {
        guard scope == current,
              let index = sections.firstIndex(where: { $0.id == sectionID }),
              sections[index].canDelete,
              !sections.dropFirst(index + 1).contains(where: { $0.id == sectionID }) else { return nil }
        return index
    }

    static func message(for section: NoteSection) -> String? {
        switch (section.hasFootnotes, pictureCount(in: section) > 0) {
        case (true, true): "Its footnotes and pictures go with it."
        case (true, false): "Its footnotes go with it."
        case (false, true): "Its pictures go with it."
        case (false, false): nil
        }
    }

    static func pictureCount(in section: NoteSection) -> Int {
        let images = DevotionalMediaReference.list(fromJSON: section.mediaJson).filter { $0.type == .image }
        guard !images.isEmpty else { return 0 }
        // Removing a picture in the editor can leave its entry in the media list.
        let paths = Set(images.map { LampExactID("media/" + $0.id) })
        var used = Set<LampExactID>()
        for line in NoteMarkdown.lines(LampProse.blocks(section.content, options: .note)) {
            switch line.content {
            case .picture(let path, _):
                used.insert(LampExactID(path))
            case .text(let text):
                for run in text.text.runs {
                    if let url = run.imageURL { used.insert(LampExactID(url.relativeString)) }
                }
            default: break
            }
        }
        return paths.intersection(used).count
    }
}

private extension NoteSection {
    var canDelete: Bool { !isGeneral || !content.isEmpty || hasFootnotes }
}

struct NoteSectionCell: View {
    let data: NoteSectionData
    let fontSize: Int
    let translationId: String
    /// The section across rebuilds of the list, for the editor.
    let editorKey: String
    /// This section is the one open in the editor.
    let isEditorOpen: Bool
    let noteEditor: NoteEditorHandle
    /// The passage the note is about, as its heading reads while it is
    /// written, when the reader may be out of sight.
    let passageReference: String?

    // Callbacks
    /// With where the section was tapped, for the caret.
    let onOpenEditor: ((CGPoint) -> Void)?
    let editing: NotesPane.Editing
    /// With the verse's whole reference: a note names verses of any book.
    let onNavigateToVerseId: ((Int) -> Void)?
    let onDictionary: (DictionaryArticlePlace) -> Void
    let onStrongs: (String) -> Void
    let onEditVerseRange: (() -> Void)?
    let onShowFootnotePicker: (() -> Void)?
    let onEditFootnote: ((UserNotesFootnote) -> Void)?
    @Binding var isDeleting: Bool
    let onDelete: () -> Void
    /// Opens the passage, with what surrounds it, in a sheet.
    let onShowPassage: (() -> Void)?
    /// Where the note's pictures are on this device, by id.
    var media: NotePictureMap = [:]
    /// Asks for a picture to put in the note open in the editor.
    var onAddPicture: (() -> Void)? = nil

    /// The editor's page sets its text this far in from the section's edges;
    /// the note drawn here does the same, so a tap on it carries over.
    private static let textInset = EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header

            if isEditorOpen {
                NoteSectionEditor(
                    key: editorKey,
                    content: data.section.content,
                    fontSize: CGFloat(fontSize),
                    handle: noteEditor,
                    onContent: editing.wrote,
                    notes: editing.scope,
                    onFootnote: { onShowFootnotePicker?() },
                    media: media,
                    onPicture: onAddPicture
                )
            } else if data.section.content.isEmpty && onOpenEditor != nil {
                Text(data.section.isGeneral ? "Add a note on this chapter…" : "Add a note…")
                    .font(.system(size: CGFloat(fontSize)))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(Self.textInset)
                    .contentShape(Rectangle())
                    .onTapGesture(coordinateSpace: .local) { point in onOpenEditor?(point) }
                    .accessibilityAddTraits(.isButton)
            } else if !data.section.content.isEmpty {
                // A tap on a verse it names opens the verse; anywhere else, the
                // note opens in the editor with the caret where the tap was.
                InteractiveNoteContentView(
                    content: data.section.content,
                    fontSize: fontSize,
                    translationId: translationId,
                    onNavigateToVerse: onNavigateToVerseId,
                    onPlainTap: onOpenEditor.map { open in
                        { point in open(CGPoint(x: point.x + Self.textInset.leading, y: point.y + Self.textInset.top)) }
                    },
                    media: media, onDictionary: onDictionary, onStrongs: onStrongs
                )
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(Self.textInset)
                .accessibilityHint(onOpenEditor == nil ? "" : "Double-tap to edit this note")
            }

            footnotes
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            if data.section.isGeneral {
                Text(data.section.displayTitle)
                    .font(.system(size: CGFloat(fontSize) * 0.85, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                // The verses the note is about, a tap away, in the blue every
                // verse reference has: open, while the reader may be out of
                // sight, it names them in full.
                Button {
                    onShowPassage?()
                } label: {
                    Text(isEditorOpen ? passageReference ?? data.section.displayTitle : data.section.displayTitle)
                        .font(.system(size: CGFloat(fontSize) * 0.85, weight: .medium))
                        .foregroundStyle(Color.lampLink)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the passage")
            }
            Spacer(minLength: 0)
            // An empty chapter note has nothing to change or delete.
            if onOpenEditor != nil, data.section.canDelete {
                Menu {
                    if !data.section.isGeneral {
                        Button {
                            onEditVerseRange?()
                        } label: {
                            Label("Change Verses…", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }
                        Divider()
                    }
                    Button(role: .destructive) {
                        isDeleting = true
                    } label: {
                        Label("Delete Note", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: CGFloat(fontSize) * 0.85))
                        .frame(width: 32, height: 24)
                        .contentShape(Rectangle())
                }
                .tint(.secondary)
                .accessibilityLabel("Note options")
                .accessibilityIdentifier("lamp.note.options.\(data.section.id)")
                .confirmationDialog("Delete this note?", isPresented: $isDeleting, titleVisibility: .visible) {
                    Button("Delete Note", role: .destructive, action: onDelete)
                } message: {
                    if isDeleting, let message = NoteDeletion.message(for: data.section) {
                        Text(message)
                    }
                }
                .onDisappear { isDeleting = false }
            }
        }
        .padding(.leading, Self.textInset.leading)
    }

    @ViewBuilder
    private var footnotes: some View {
        let footnotes = data.section.footnotes ?? []
        if !footnotes.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(footnotes) { footnote in
                    HStack(alignment: .top, spacing: 4) {
                        Text("[\(footnote.id)]")
                            .font(.system(size: CGFloat(fontSize) * 0.8))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .trailing)
                        text(of: footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onEditFootnote?(footnote)
                    }
                }
            }
            .padding(.horizontal, Self.textInset.leading)
            .padding(.top, 2)
        }
    }

    func text(of footnote: UserNotesFootnote) -> InteractiveNoteContentView {
        InteractiveNoteContentView(
            content: footnote.content.plainText,
            fontSize: Int(Double(fontSize) * 0.9),
            translationId: translationId,
            onNavigateToVerse: onNavigateToVerseId, onDictionary: onDictionary, onStrongs: onStrongs
        )
    }
}

enum ToolPanelMode {
    case notes, commentary, verse, lexicon, pinned

    var linksScroll: Bool { self == .notes || self == .commentary }
}

enum FootnoteInsertMode: String, CaseIterable {
    case createNew = "Create New"
    case useExisting = "Use Existing"
}

struct ToolPanelView: View {
    let verseSource: PhoneVerseSource
    /// The reader's, whose highlights of the chapter head its notes.
    @ObservedObject var highlightManager: HighlightManager
    let book: Int
    let chapter: Int
    let currentVerse: Int
    var startChapter: Int? = nil  // For multi-chapter plan readings (overrides chapter for commentary range)
    var endChapter: Int? = nil    // For multi-chapter plan readings
    /// The translation the reader shows in this window, which can differ from
    /// the saved default; the Chat panel sends it with each message.
    var readerTranslationId: String? = nil
    var onNavigateToVerse: ((Int) -> Void)?
    @Binding var toolbarsHidden: Bool
    /// Scroll-driven collapse, shared with the reader so both panes' headers
    /// collapse together.
    @Binding var toolbarsCollapsed: Bool
    var hideHeader: Bool = false  // Hide header when in horizontal split mode
    /// With the header hidden, the height of the reader's header, which
    /// spans this panel too: its content starts below it at rest and scrolls
    /// up under it.
    var sharedHeaderHeight: CGFloat = 0
    @Binding var requestAddNoteForVerse: Int?  // External trigger to add note for a specific verse, by its whole reference

    // Resolve the saved translation against the installed editions off main.
    @State private var savedTranslation: String?
    @State private var settingsRevision = 0
    @State private var lexiconRevision = 0
    private var panelTranslation: String {
        savedTranslation ?? readerTranslationId ?? UserSettings().readerTranslationId
    }

    // Direct coordinator reference for scroll sync
    private let scrollCoordinator = ScrollSyncCoordinator.shared

    var pane = PhoneStudyPane.shared
    @Environment(\.readerLexicon) private var readerLexicon
    @Environment(\.positions) private var positions
    @State private var sheetWord: PhoneWordLookup?
    @State private var maximizedWord: PhoneWordLookup?
    @State private var footnoteWord: PhoneWordLookup?

    private func wordSheet(_ lookup: PhoneWordLookup) -> some View {
        lookup.view(translationID: readerTranslationId ?? panelTranslation, navigate: onNavigateToVerse)
            .presentationDetents([.medium, .large])
            .presentationBackground(LampTheme.sheetBackground)
    }

    private var panelMode: ToolPanelMode {
        get { pane.mode }
        nonmutating set { pane.mode = newValue }
    }
    @AppStorage("notesPanelVisible") private var notesPanelVisible: Bool = false
    @AppStorage("toolPanelScrollLinked") private var isScrollLinked: Bool = true
    @AppStorage("bottomToolbarMode") private var bottomToolbarMode: BottomToolbarMode = .navigation
    @AppStorage("notesPanelOrientation") private var notesPanelOrientation: String = "bottom"
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    /// Current scroll position ID for each content type (verse number or index)
    @State private var scrollPosition: Int? = nil
    /// Last verse we reported to prevent duplicate callbacks
    @State private var lastReportedVerse: Int = 0
    @State var notesPane = NotesPane()
    @State private var addNoteBlocked = false
    private var sections: [NoteSection] {
        get { notesPane.sections }
        nonmutating set { notesPane.sections = newValue }
    }
    private var isLoading: Bool { notesPane.isLoading }
    private var showingAddVerseSheet: Binding<Bool> {
        Binding(get: { notesPane.addAsked != nil }, set: { if !$0 { notesPane.addAsked = nil } })
    }
    @State private var newVerseStart: Int = 1
    @State private var newVerseEnd: Int? = nil
    private var overlappingSection: NoteSection? {
        guard notesPane.addAsked == loadedNotes else { return nil }
        return notesPane.section(overlapping: newVerseStart, newVerseEnd ?? newVerseStart)
    }

    // Editing state
    private var showingEditVerseSheet: Binding<Bool> {
        Binding(get: { notesPane.versesAsked != nil }, set: { if !$0 { notesPane.versesAsked = nil } })
    }
    @State private var editVerseStart: Int = 1
    @State private var editVerseEnd: Int? = nil
    private var editOverlappingSection: NoteSection? {
        guard notesPane.versesAsked?.scope == loadedNotes else { return nil }
        return notesPane.section(overlapping: editVerseStart, editVerseEnd ?? editVerseStart, besides: notesPane.versesAsked)
    }

    // Footnote editing state
    @State private var showingFootnoteEditor: Bool = false
    @State private var editingFootnoteId: String? = nil
    /// The note it is in.
    @State private var footnoteNote: NoteTarget? = nil
    @State private var footnoteContent: String = ""

    // Footnote insert mode (create new vs use existing)
    @State private var footnoteInsertMode: FootnoteInsertMode = .createNew
    @State private var selectedExistingFootnoteId: String? = nil
    @State private var pendingFootnoteInsertCursor: Int? = nil
    /// The footnote picker is open over the section in the editor, so the
    /// reference goes in at the editor's caret.
    @State private var footnoteGoesThroughEditor = false

    // A picture being chosen for the note in the editor
    @State private var showingNotePicturePicker = false
    @State private var pictureInserted = false

    // The note editor: the section open in it, and whose notes are in memory
    @StateObject var panelNoteEditor = NoteEditorHandle()
    @StateObject var maximizedNoteEditor = NoteEditorHandle()
    /// The controls of the list in front: with the notes maximized, an open
    /// note has an editor there and another in the panel underneath.
    private var noteEditor: NoteEditorHandle { isMaximized ? maximizedNoteEditor : panelNoteEditor }
    private var editingNoteSectionId: String? {
        get { notesPane.openNoteID }
        nonmutating set { notesPane.openNoteID = newValue }
    }
    /// The place stays with the chapter whose notes are being written in,
    /// asked about in a sheet, or shown over the reader.
    private var holdsPlace: Bool {
        editingNoteSectionId != nil && panelMode == .notes && !pane.study.isChatOpen
            || notesPane.isAsking || showingFootnoteEditor || isMaximized
    }
    private var loadedNotes: NotesScope? { notesPane.load.scope }
    private var requestedNotes: NotesScope {
        NotesScope(moduleId: notesModuleId, book: book, chapter: chapter)
    }

    // Edit state
    @ObservedObject var noteEditorFocus = NoteEditorFocus.shared
    /// A note's passage, open in a sheet.
    @State private var passagePreview: PreviewSheetState? = nil
    @AppStorage("notesPassageContext") private var notesPassageContext: SearchContextAmount = .threeVerses
    private var noteToDelete: NoteDeletion? {
        get { notesPane.deletionAsked }
        nonmutating set { notesPane.deletionAsked = newValue }
    }

    private var deletionScope: NotesScope? {
        guard !isLoading, !notesPane.isReadOnly, loadedNotes == requestedNotes else { return nil }
        return loadedNotes
    }

    @State private var isProgrammaticScroll: Bool = false

    // Keyboard state (to disable scroll-linking while editing)
    @State private var isKeyboardVisible: Bool = false
    @State private var keyboardHeight: CGFloat = 0

    // UI state
    private var isMaximized: Bool {
        get { notesPane.isMaximized }
        nonmutating set { notesPane.isMaximized = newValue }
    }
    /// The header bar's height, for the UIKit lists that run on beneath it.
    @State private var headerBarHeight: CGFloat = 0
    @State private var showingOptionsMenu: Bool = false
    @AppStorage("toolFontSize") private var toolFontSize: Int = 16
    @AppStorage(LampTextScale.toolTypefaceKey) private var toolTypeface = LampProseTypeface.serif.rawValue
    @AppStorage(LampTextScale.toolLineSpacingKey) private var toolLineSpacing = LampTextScale.toolLineSpacing.defaultValue
    /// The panel's text as set: its size, typeface and line spacing.
    private var toolText: LampToolText {
        LampToolText(size: toolFontSize, typeface: toolTypeface, lineSpacing: toolLineSpacing)
    }
    /// What the lists are laid out for, in their ids, so a change of any of
    /// it lays them out again.
    private var toolTextKey: String { "\(toolFontSize)_\(toolTypeface)_\(toolLineSpacing)" }

    // Sync status
    @State private var syncCheckTask: Task<Void, Never>?

    // UIKit scroll target (verse to scroll to)
    @State private var scrollToVerseTarget: Int? = nil

    // The chapter's highlights, listed at the head of its notes
    @State private var chapterHighlights: [ChapterHighlightRow] = []

    // Module storage
    var moduleDatabase = ModuleDatabase.shared
    var notesStore = NotesStore.shared
    @ObservedObject private var moduleSyncManager = ModuleSyncManager.shared
    @NotesSelection private var notesModuleId
    private var notesModules: [(id: String, name: String)] { notesPane.modules }
    @State private var showingConflictSheet: Bool = false

    // Commentary state
    @State private var commentarySeries: [String] = []
    @State private var commentaryRevision = 0
    @State private var seriesGeneration = 0
    @State private var seriesFailed = false
    @State private var failedCommentaryRequest: CommentaryPanelRequest?
    @AppStorage("selectedCommentarySeries") private var selectedCommentarySeries: String = ""
    @State private var commentaryPreviewState: PreviewSheetState? = nil
    @State private var commentaryFootnote: CommentaryFootnote? = nil
    /// The note sheet a commentary link in the panel opened.
    @State private var commentaryLinkPage: CommentaryLinkPage? = nil
    @State private var commentaryArticle: DictionaryArticlePlace?
    @State private var noteArticle: DictionaryArticlePlace?
    @State private var maximizedArticle: DictionaryArticlePlace?
    @State private var commentaryPlaces = ModulePlaceOpener()
    /// A book a commentary's link opened, over the panel.
    @State private var commentaryLinkedBook: BookLinkedBook? = nil
    /// A commentary link's place that isn't here.
    @State private var commentaryPlaceAlert: BookPlaceAlert? = nil
    /// The front matter the panel's entry opens, for the series and book it
    /// was read for.
    @State private var commentaryFrontMatterEntry: CommentaryFrontMatterEntry? = nil

    // Commentary Data State
    @State private var commentaryRows: [CommentaryPanelRow] = []
    /// The request `commentaryRows` were read for: a landing is made only
    /// on the rows of the request the panel shows.
    @State private var commentaryRowsRequest: CommentaryPanelRequest?
    /// A row the note sheet's arrow asked the panel to scroll to.
    @ObservedObject private var commentaryLandings = CommentaryLandings.shared
    /// The note's own page the arrow opened, away from the reader's
    /// chapters, until the reader moves or the way back is taken.
    @State private var commentaryAway: CommentaryPanelAway?
    /// How the reader's translation numbers its verses, read off main; the
    /// panel shows the English chapters the reader's cover, and syncs
    /// verses across, by it (core-97).
    @State private var commentaryNumbering: CommentaryReaderNumbering?
    /// Bumped when translations change, so the numbering is read again.
    @State private var commentaryNumberingGeneration = 0
    @State private var commentarySeriesHasCoverage: Bool = false
    @State private var isCommentaryLoading: Bool = false
    @State private var allCommentaryItems: [PreviewItem] = []  // All tappable items for prev/next navigation
    /// Each reference in `allCommentaryItems` by where it sits, for a tap.
    @State private var commentaryItemByOccurrence: [CommentaryItemOccurrence: PreviewItem] = [:]

    var bookName: String {
        canonicalBookName(book) ?? "Unknown"
    }

    /// The header shows its compact form for either reason: the tap-driven
    /// immersive mode, or the scroll-driven collapse shared with the reader.
    private var isHeaderCollapsed: Bool {
        toolbarsHidden || toolbarsCollapsed
    }

    /// How much of the panel's bottom edge something else covers. A split runs
    /// the panel on beneath the reader's bottom toolbar and the home indicator,
    /// so anything centred in its full height can land out of sight. In
    /// horizontal split the toolbar sits under the reader alone.
    private var bottomObscuredHeight: CGFloat {
        let homeIndicator = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets.bottom ?? 0
        if hideHeader || isHeaderCollapsed { return homeIndicator }
        return max(homeIndicator, ReaderView.bottomBarObscuredHeight)
    }

    /// Display name for current panel mode - shows module/series name
    private var currentPanelModeDisplayName: String {
        switch panelMode {
        case .pinned: pane.study.pinned?.title ?? "Pin"
        case .commentary: selectedCommentarySeries.isEmpty ? "Commentary" : selectedCommentarySeries
        case .verse: "Verse"
        case .lexicon: "Lexicon"
        case .notes: notesModules.first(where: { LampExactID.same($0.id, notesModuleId) })?.name ?? "Notes"
        }
    }

    /// The chapter's verse count in the reader's translation, for the note
    /// verse pickers: counted off the main actor when the chapter or
    /// translation changes, not with each render of the pickers.
    @State private var maxVerseInChapter: Int = 1
    /// Notes a sync pass brought while the pane was busy with them, shown
    /// once it's free.
    @State private var syncedNotesWaiting = false
    /// Sections a synced copy added or removed, left out of the list's
    /// identity so taking it in doesn't scroll the pane as a new chapter.
    @State private var syncedSectionDrift = 0
    /// Counts pictures that came in by sync, so the notes draw again.
    @State private var notesMediaRevision = 0

    private struct VerseCountKey: Equatable {
        let translationId: String
        let book: Int
        let chapter: Int
    }

    private var verseCountKey: VerseCountKey {
        VerseCountKey(translationId: panelTranslation, book: book, chapter: chapter)
    }

    private func loadVerseCount() async {
        let key = verseCountKey
        let count = await Task.detached(priority: .utility) {
            (try? TranslationDatabase.shared.getVerseCount(translationId: key.translationId, book: key.book, chapter: key.chapter)) ?? 1
        }.value
        guard !Task.isCancelled else { return }
        maxVerseInChapter = max(1, count)
    }

    private func loadSavedTranslation() async {
        let translation = await Task.detached { UserDatabase.shared.getSettings().readerTranslation }.value
        guard !Task.isCancelled else { return }
        savedTranslation = translation
    }

    var body: some View {
        panelBody
            .holdsOpenFiles { [notesPane] in notesPane.openFiles }
            .onReceive(NotificationCenter.default.publisher(for: .userDatabaseDidChange)) { _ in
                settingsRevision &+= 1
            }
            // The default can be a translation that has only now arrived.
            .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in
                settingsRevision &+= 1
            }
            .task(id: settingsRevision) { await loadSavedTranslation() }
            .task(id: verseCountKey) { await loadVerseCount() }
            // Notes another device changed, taken in by a sync pass.
            .onReceive(NotificationCenter.default.publisher(for: .libraryModulesDidChange)) { notification in
                let changed = LibraryModulesChange.types(in: notification)
                if changed.contains(.commentary) { commentaryRevision &+= 1 }
                if DictionariesView.shouldRefresh(for: notification) { lexiconRevision &+= 1 }
                guard changed.contains(.notes) else { return }
                // The module in use may be the one deleted: the picker moves
                // to one still here, and that module's notes load.
                Task {
                    await loadNotesModules()
                    await takeInSyncedNotes()
                }
            }
            .onChange(of: notesAreBusy) { _, busy in
                guard !busy, syncedNotesWaiting else { return }
                Task { await takeInSyncedNotes() }
            }
            .onChange(of: notesPane.unseenNotes) {
                syncedNotesWaiting = true
                Task { await takeInSyncedNotes() }
            }
            .onAppear {
                // `notesDidSave` would hold this view, and it the pane.
                notesPane.form.save = { [weak notesPane, notesStore, sync = pane.notesSync] in
                    guard let notesPane, !notesPane.isClosed else { return }
                    notesPane.flushNotes(store: notesStore) { Task { await sync.check() } }
                }
                notesPane.appeared { [positions, form = notesPane.form] isUnsaved, isSaving in
                    for position in positions {
                        position.navigator?.note(form, isUnsaved: isUnsaved, isSaving: isSaving, at: position)
                    }
                } asking: { [door = notesStore.database.personalWrites] in
                    $0.ask(through: door)
                }
            }
            .onDisappear { notesPane.closed(store: notesStore, didSave: notesDidSave) }
    }

    /// The Mac's reader chats, each message sent with the verse in view.
    private var chatContent: some View {
        AgentRemotePanel(
            reading: LampAgentRemoteReading(
                verse: book * 1_000_000 + chapter * 1_000 + max(currentVerse, 1),
                chapter: book * 1_000_000 + chapter * 1_000,
                translationID: readerTranslationId ?? panelTranslation
            ),
            referenceLabel: "\(bookName) \(chapter):\(max(currentVerse, 1))",
            toolText: toolText,
            bottomObstruction: chatBottomObscured,
            focus: noteEditorFocus,
            besideReader: hideHeader,
            backLabel: pane.chatBackLabel,
            back: { pane.apply(.closeChat) }
        )
        .padding(.top, hideHeader ? sharedHeaderHeight + windowSafeArea.top : 0)
    }

    private var windowSafeArea: UIEdgeInsets {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets ?? .zero
    }

    /// What covers the Chat panel's bottom. Side by side, the reader's bottom
    /// bar keeps to the reader's column, so only the window's own inset.
    private var chatBottomObscured: CGFloat {
        guard hideHeader else { return bottomObscuredHeight }
        return windowSafeArea.bottom
    }

    private func pinnedContent(_ item: LampPinnedItem) -> some View {
        VStack(spacing: 0) {
            HStack {
                if let previous = pane.study.backSteps.first {
                    Button(previous.title, systemImage: "chevron.backward") { pane.apply(.back) }
                        .accessibilityLabel("Back to \(previous.title)")
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if item.kind == .writing {
                    Label("Writing · Read Only", systemImage: "pencil.line")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                } else {
                    Text("Doesn’t follow the passage").font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
            Group {
                if item.kind == .writing {
                    PhonePinnedWriting(item: item, pane: pane, text: toolText,
                                       translationID: panelTranslation, onNavigateToVerse: onNavigateToVerse)
                } else {
                    DictionaryArticleSheet(
                        root: .article(pane.landing ?? item.articlePlace),
                        translationID: panelTranslation, readerTranslationID: readerTranslationId,
                        onNavigateToVerse: onNavigateToVerse, pinned: item, text: toolText
                    )
                }
            }
            .id(item.id)
            .contentMargins(.top, 0, for: .scrollContent)
            // Keep the scroll view’s hit area above the reader’s floating bar.
            .padding(.bottom, bottomObscuredHeight)
        }
        .padding(.top, hideHeader ? sharedHeaderHeight + windowSafeArea.top : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var lexiconContent: some View {
        VStack(spacing: 0) {
            switch pane.lexicon {
            case .word(let lookup):
                lookup.view(translationID: readerTranslationId ?? panelTranslation, inPane: true, navigate: onNavigateToVerse)
                    .id(lookup.id)
                    .id(lexiconRevision)
            case .entry(let id, let place):
                DictionaryArticleSheet(root: .article(place), translationID: panelTranslation,
                                       readerTranslationID: readerTranslationId, onNavigateToVerse: onNavigateToVerse,
                                       lexiconID: id, text: toolText)
                    .id(place)
            case nil:
                Text("Tap a word in the reader to see its lexicon entry.")
                    .font(toolText.font()).foregroundStyle(.secondary).padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentMargins(.top, 0, for: .scrollContent)
        .padding(.top, hideHeader ? sharedHeaderHeight + windowSafeArea.top : 0)
        .padding(.bottom, bottomObscuredHeight)
    }

    private var coveredPanel: some View {
        ZStack(alignment: .top) {
            // Content layer
            VStack(spacing: 0) {
                if panelMode == .pinned, let item = pane.study.pinned {
                    pinnedContent(item)
                } else if panelMode == .lexicon {
                    lexiconContent
                } else if panelMode == .verse {
                    PhoneVerseTool(
                        source: verseSource, visible: book * 1_000_000 + chapter * 1_000 + currentVerse,
                        text: toolText, openWord: { lookup in
                            readerLexicon.open(lookup) { sheetWord = lookup }
                        },
                        openPassage: { verseSource.destination = $0 }
                    )
                } else if panelMode == .notes {
                    notesContent(maximized: false)
                        .dictionaryArticleSheet($noteArticle, translationID: panelTranslation,
                                                readerTranslationID: readerTranslationId, onNavigateToVerse: onNavigateToVerse)
                } else {
                    commentaryContent
                }
            }
            // In horizontal split, add content margins so content starts below toolbar but scrolls under it
            .contentMargins(.top, hideHeader ? sharedHeaderHeight : 0, for: .scrollContent)
            .environment(\.panelObscuredBottom, bottomObscuredHeight)
            // The header is a bar the content runs on beneath, as the reader's
            // is: a list starts below it at rest and scrolls up under its
            // glass, and everything else is laid out clear of it. Reserving a
            // strip for it instead left the panel's own background showing
            // behind the controls. Horizontal split has no header of its own;
            // the reader's toolbar holds its controls there. A bar on iOS 26,
            // as the reader's header is, so a note scrolled beneath it fades
            // under the controls rather than showing plainly through them.
            .toolPanelHeaderBar {
            if !hideHeader {
            VStack(spacing: 0) {
                if isHeaderCollapsed {
                    // The same one-line pill the reader's header shrinks to,
                    // so the two panes collapse alike and either brings the
                    // toolbars back.
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            toolbarsHidden = false
                            toolbarsCollapsed = false
                        }
                    } label: {
                        Text(currentPanelModeDisplayName)
                            .font(.caption)
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .modifier(HeaderGlass(shape: Capsule()))
                    .accessibilityHint("Shows the toolbars")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                } else {
                HStack {
                    StudyHeader(pane: pane, toolName: currentPanelModeDisplayName, notes: notesModules,
                                commentary: commentarySeries)

                if panelMode == .notes {
                    // Add/Edit note button (always visible)
                    notesHeaderButton
                }

                // Options menu
                Button {
                    showingOptionsMenu = true
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .accessibilityLabel("More")
                .accessibilityIdentifier("lamp.study.options")
                .buttonBorderShape(.circle)
                .modifier(ConditionalGlassButtonStyle())
                .modifier(SyncTroubleMark(trouble: pane.syncTrouble))
                .popover(isPresented: $showingOptionsMenu) {
                    ViewThatFits(in: .vertical) {
                        panelOptionsMenu
                        ScrollView { panelOptionsMenu }
                    }
                    .font(.body)
                    .fontWeight(.regular)
                    .padding(12)
                    .background(Color(UIColor.systemGroupedBackground))
                    .presentationCompactAdaptation(.popover)
                }
                }
                // Compact controls: the panel is short, and its header was
                // taking a good share of it.
                .controlSize(.small)
                .padding(.horizontal)
                .padding(.top, 2)
                .padding(.bottom, 6)
                }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                headerBarHeight = height
            }
            } // end if !hideHeader
            }
            // Keep the mounted tool or pin and its scroll position under Chat.
            .opacity(pane.study.isChatOpen ? 0 : 1)
            .allowsHitTesting(!pane.study.isChatOpen)
            .accessibilityHidden(pane.study.isChatOpen)
            .onChange(of: pane.study.isChatOpen) { _, covered in
                if covered, editingNoteSectionId != nil { noteEditor.dismissKeyboard() }
            }

            if pane.study.isChatOpen {
                chatContent
            }
        }
        // In horizontal split mode, extend to top of screen so content scrolls under the shared toolbar
        .ignoresSafeArea(edges: hideHeader ? .top : [])
        .onChange(of: holdsPlace) { _, isOpen in verseSource.isNoteOpen = isOpen }
        .onDisappear { verseSource.isNoteOpen = false }
    }

    private var panelWithSheets: some View {
        coveredPanel
        // The commentary's away, settled whichever tool shows: a reader
        // that leaves its chapter while Notes or Chat is up, and comes back,
        // has still left it (found by Codex). One handler for every input,
        // so a clear and a take can't race.
        .onChange(
            of: CommentaryAwayInputs(
                pending: commentaryLandings.pending?.serial, series: selectedCommentarySeries, reader: commentaryReaderPlace,
                numbered: currentCommentaryNumbering != nil
            ),
            initial: true
        ) { settleCommentaryAway() }
        .task(id: "\(commentaryNumberingGeneration)|\(commentaryReaderTranslationID)") {
            await loadCommentaryNumbering(commentaryReaderTranslationID)
        }
        // A translation installed, replaced or removed: its numbering may
        // have changed, or arrived after the setting naming it.
        .onReceive(NotificationCenter.default.publisher(for: .translationsDidChange)) { _ in
            commentaryNumbering = nil
            commentaryNumberingGeneration += 1
            settingsRevision &+= 1
        }
        .lampSheet(item: $sheetWord, content: wordSheet)
        .lampSheet(isPresented: Binding(get: { isMaximized }, set: { isMaximized = $0 })) {
            maximizedNotesSheet
                .lampSheet(item: $maximizedWord, content: wordSheet)
                .dictionaryArticleSheet($maximizedArticle, translationID: panelTranslation,
                                        readerTranslationID: readerTranslationId, onNavigateToVerse: onNavigateToVerse)
                .environment(\.leaveStudySheet, StudySheetExit { isMaximized = false })
        }
        .lampSheet(isPresented: Binding(
            get: { !isMaximized && showingAddVerseSheet.wrappedValue },
            set: { showingAddVerseSheet.wrappedValue = $0 }
        )) {
            addVerseSheet
        }
        .lampSheet(isPresented: Binding(
            get: { !isMaximized && showingEditVerseSheet.wrappedValue },
            set: { showingEditVerseSheet.wrappedValue = $0 }
        )) {
            editVerseSheet
        }
        .lampSheet(isPresented: Binding(
            get: { !isMaximized && showingFootnoteEditor },
            set: { showingFootnoteEditor = $0 }
        )) {
            footnoteEditorSheet
        }
        // The picture picker, as the maximized notes present their own.
        .lampSheet(isPresented: Binding(
            get: { !isMaximized && showingNotePicturePicker },
            set: { showingNotePicturePicker = $0 }
        ), onDismiss: {
            if !pictureInserted, editingNoteSectionId != nil { noteEditor.resumeTyping() }
        }) {
            notePicturePicker
        }
        .lampSheet(isPresented: $showingConflictSheet) {
            NoteConflictView()
        }
        .lampSheet(item: Binding(
            get: { isMaximized ? nil : passagePreview },
            set: { passagePreview = $0 }
        ), onDismiss: {
            if editingNoteSectionId != nil { noteEditor.resumeTyping() }
        }) { _ in
            notePassageSheet
        }
    }

    private var panelBody: some View {
        panelWithSheets
        .onAppear {
            panelNoteEditor.other = maximizedNoteEditor
            maximizedNoteEditor.other = panelNoteEditor
            panelNoteEditor.focus = noteEditorFocus
            maximizedNoteEditor.focus = noteEditorFocus
        }
        .modifier(FollowsNotesSync(status: pane.notesSync, module: notesModuleId))
        .task { await loadNote() }
        .onReceive(NotificationCenter.default.publisher(for: .personalDataWiped)) { _ in
            notesPane.forget()
            notesPane.versesAsked = nil
            showingFootnoteEditor = false
            notesPane.addAsked = nil
            showingNotePicturePicker = false
            showingConflictSheet = false
            Task { await loadNote() }
        }
        .onChange(of: noteToDelete != nil && noteToDelete?.index(in: sections, scope: deletionScope) == nil) { _, invalid in
            if invalid { noteToDelete = nil }
        }
        .onChange(of: isMaximized) { noteToDelete = nil }
        .onChange(of: scenePhase) { _, phase in
            // Notes edited a moment ago are saved as the app leaves the
            // foreground, not after the pause: one closed from the switcher
            // while suspended never comes back to make the save.
            guard phase == .background,
                  notesPane.hasUnsavedNotes || notesPane.isSaving || !notesPane.pendingEditorEdits.isEmpty
            else { return }
            notesPane.flushNotes(store: notesStore, didSave: notesDidSave)
            UIApplication.shared.finishing("SaveNotes") {
                await notesPane.waitForSaves()
            }
        }
        .task {
            // Periodically check sync status while panel is visible
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000) // 5 seconds
                guard !Task.isCancelled else { break }
                await checkSyncStatus()
            }
        }
        .onChange(of: book) { _, _ in
            lastReportedVerse = 0
            scrollPosition = nil
            Task {
                await loadNote()
            }
            // Scroll to current verse after content loads
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                scrollPosition = currentVerse
            }
        }
        .onChange(of: chapter) { _, _ in
            lastReportedVerse = 0
            scrollPosition = nil
            Task {
                await loadNote()
            }
            // Scroll to current verse after content loads
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                scrollPosition = currentVerse
            }
        }
        .onChange(of: passagePreview != nil || showingFootnoteEditor || showingNotePicturePicker) { _, sheetIsUp in
            noteEditorFocus.isAwaitingSheet = sheetIsUp && editingNoteSectionId != nil
        }
        .onChange(of: noteEditorFocus.isEditing) { _, editing in
            // Done typing: the note goes back to being drawn, unless a sheet
            // opened from it took the focus and will hand it back, or the
            // note that stopped is not this one but the last, handing over.
            if !editing && !showingFootnoteEditor && !showingNotePicturePicker && passagePreview == nil,
               let open = editingNoteSectionId,
               noteEditorFocus.lastBlurredKey == editorKey(for: open) {
                editingNoteSectionId = nil
            }
        }
        .onChange(of: notesModuleId) { _, _ in
            // Reload notes when module changes
            Task {
                await loadNote()
            }
        }
        .onChange(of: notesPane.recovery?.id) {
            guard let recovery = notesPane.recovery else { return }
            if LampExactID.same(notesModuleId, recovery.scope.moduleId) {
                notesModuleId = LampSyncLocalDeletion.notesCollectionID
            } else if NoteMedia.isKeptByVerse(notesModuleId) {
                // A final keystroke can arrive after the picker fell back.
                Task { await takeInSyncedNotes() }
            }
        }
        .onChange(of: moduleSyncManager.noteConflictState) { previous, current in
            if current.shouldPresent(after: previous) && panelMode == .notes && !pane.study.isChatOpen {
                showingConflictSheet = true
            }
        }
        .onChange(of: requestAddNoteForVerse, initial: true) { _, newValue in
            // Add Note on a verse in the passage: straight into its note. The
            // panel may only now be opening, with the request already made.
            if newValue != nil {
                panelMode = .notes
                openRequestedNote()
            }
        }
        .toolbar {
            // Hide keyboard toolbar when bottom toolbar is in search mode
            if bottomToolbarMode != .search {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notification in
            isKeyboardVisible = true
            if let keyboardFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                keyboardHeight = keyboardFrame.height
            }
            // Pause scroll sync to prevent keyboard push-up from triggering sync
            scrollCoordinator.isPaused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isKeyboardVisible = false
            keyboardHeight = 0
            // Resume scroll sync
            scrollCoordinator.isPaused = false
        }
        .task {
            await loadNotesModules()
        }
        .task(id: commentaryRevision) {
            await loadCommentarySeriesOnly()
        }
        .onChange(of: panelMode) {
            // Reset scroll state when switching modes
            lastReportedVerse = 0
            scrollPosition = nil
            // Scroll tool pane to match Bible pane's current verse
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                scrollPosition = currentVerse
            }
        }
    }

    /// Adding a note. Notes are written where they are shown; this is for
    /// one that isn't there yet.
    @ViewBuilder
    private var notesHeaderButton: some View {
        Menu {
            // A psalm's title has the chapter note, offered below.
            if currentVerse > 0 {
                Button {
                    openNote(forVerse: currentVerse)
                } label: {
                    Label("Note on Verse \(currentVerse)", systemImage: "text.badge.plus")
                }
            }
            Button {
                newVerseStart = max(currentVerse, 1)
                newVerseEnd = nil
                notesPane.addAsked = loadedNotes
            } label: {
                Label("Note on Verses…", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button {
                openChapterNote()
            } label: {
                Label("Chapter Note", systemImage: "doc.text")
            }
        } label: {
            Image(systemName: "plus")
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .disabled(isLoading || loadedNotes != requestedNotes || notesPane.isReadOnly)
        .accessibilityLabel("Add a note")
        .buttonBorderShape(.circle)
        .modifier(ConditionalGlassButtonStyle())
    }

    private var maximizedNotesSheet: some View {
        NavigationStack {
            notesContent(maximized: true)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Text("\(bookName) \(chapter)")
                            .font(.headline)
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            isMaximized = false
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                        }
                        .accessibilityIdentifier("lamp.study.minimize")
                    }
                }
                .lampSheet(isPresented: showingAddVerseSheet) {
                    addVerseSheet
                }
                .lampSheet(item: $passagePreview, onDismiss: {
                    if editingNoteSectionId != nil { noteEditor.resumeTyping() }
                }) { _ in
                    notePassageSheet
                }
                .lampSheet(isPresented: showingEditVerseSheet) {
                    editVerseSheet
                }
                .lampSheet(isPresented: $showingFootnoteEditor) {
                    footnoteEditorSheet
                }
                .lampSheet(isPresented: $showingNotePicturePicker, onDismiss: {
                    // Put in, the picture left the caret after it; only a
                    // sheet closed without one goes back to where it was.
                    if !pictureInserted, editingNoteSectionId != nil { noteEditor.resumeTyping() }
                }) {
                    notePicturePicker
                }
        }
    }

    @ViewBuilder
    private func notesContent(maximized: Bool) -> some View {
        if isLoading {
            Spacer()
            ProgressView()
            Spacer()
        } else if loadedNotes != requestedNotes {
            VStack {
                Text(verbatim: notesPane.loadFailure)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                // Of another chapter, kept by a save that was refused.
                if notesPane.notReady != nil, let text = notesPane.textToCopy {
                    Button("Copy Text") { UIPasteboard.general.string = text }
                }
                Button("Retry") {
                    Task { await loadNote() }
                }
            }
            .centeredInVisibleSpace()
        } else {
            let items = notesListItems
            let readOnly = notesPane.isReadOnly

            let caption = notesPane.stopped ?? (readOnly
                ? (addNoteBlocked ? "Can’t add a note. This module is read-only." : "Read-only")
                : (NoteMedia.isKeptByVerse(notesModuleId) ? notesPane.recovery?.caption : nil))
            let rescue = moduleSyncManager.rescueNotice
            VStack(spacing: 0) {
                if let caption {
                    HStack {
                        Text(verbatim: caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let text = notesPane.textToCopy {
                            Button("Copy Text") { UIPasteboard.general.string = text }
                                .fixedSize()
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .padding(.top, hideHeader ? sharedHeaderHeight : 0)
                }

                if let rescue {
                    RescueNoticeBanner(notice: rescue, manager: moduleSyncManager) { reference in
                        notesModuleId = LampSyncLocalDeletion.notesCollectionID
                        if isMaximized { isMaximized = false }
                        onNavigateToVerse?(reference)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, caption == nil && hideHeader ? sharedHeaderHeight + 8 : 8)
                    .padding(.bottom, 6)
                }

                // Conflict banner (above the list)
                if !moduleSyncManager.pendingConflicts.isEmpty {
                    Button {
                        showingConflictSheet = true
                    } label: {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(NotesSyncState.conflicts(moduleSyncManager.pendingConflicts.count).text)
                                .fontWeight(.medium)
                            Spacer()
                            Text("Resolve")
                                .foregroundColor(.accentColor)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding()
                        .background(Color.orange.opacity(0.15))
                        .cornerRadius(8)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }

                // Main content. Read here so a picture arriving on its own
                // draws the rows again.
                let _ = notesMediaRevision
                if readOnly && items.isEmpty {
                    Text("No notes in this chapter.")
                        .foregroundStyle(.secondary)
                        .centeredInVisibleSpace()
                } else if !readOnly && sections.isEmpty {
                    ProgressView().centeredInVisibleSpace()
                } else {
                    // UIKit-based notes list for performance and scroll sync
                    UIKitVerseList(
                        items: items,
                        cellContent: { item in notesListCell(item, maximized: maximized) },
                        listId: "notes_\(book)_\(chapter)_\(toolTextKey)_\(sections.count - syncedSectionDrift)",
                        rowID: \.rowID,
                        additionalTopOffset: 0,
                        topInset: caption != nil || rescue != nil ? 0 : (hideHeader ? sharedHeaderHeight : headerBarHeight),
                        // Notes are written here: scrolling them keeps the
                        // headers, as scrolling the passage does not.
                        onToolbarCollapseChange: nil,
                        toolbarsCollapsed: toolbarsCollapsed,
                        landing: maximized == isMaximized ? noteLanding(in: items) : nil,
                        onLanded: { notesPane.showed($0) }
                    )
                    .ignoresSafeArea(.container, edges: hideHeader ? [] : .top)

                }
            }
            .task(id: chapterHighlightsKey) { await loadChapterHighlights() }
        }
    }


    // MARK: - Commentary Content

    @ViewBuilder
    private var commentaryContent: some View {
        VStack(spacing: 0) {
            if seriesFailed && failedCommentaryRequest != commentaryRequest {
                HStack {
                    Text("Couldn’t load all commentary series")
                    Button("Retry") { commentaryRevision &+= 1 }
                }
                .padding(.vertical, 6)
            }
            if failedCommentaryRequest == commentaryRequest {
                VStack {
                    Text("Couldn’t load commentary")
                    Button("Retry") { commentaryRevision &+= 1 }
                }
                .centeredInVisibleSpace()
            } else if selectedCommentarySeries.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "text.book.closed")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("Select a commentary series")
                        .font(toolText.font())
                        .foregroundStyle(.tertiary)
                }
                .centeredInVisibleSpace()
            } else if isCommentaryLoading || commentaryRowsRequest != commentaryRequest || currentCommentaryNumbering == nil {
                VStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .centeredInVisibleSpace()
            } else if !commentarySeriesHasCoverage {
                VStack(spacing: 12) {
                    Image(systemName: "book.closed")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("\(selectedCommentarySeries) does not include \(canonicalBookName(commentaryRequest.book) ?? bookName)")
                        .font(toolText.font())
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .centeredInVisibleSpace()
            } else if commentaryRows.isEmpty {
                VStack(spacing: 12) {
                    Text("No commentary for this chapter")
                        .font(toolText.font())
                        .foregroundStyle(.tertiary)
                    if let entry = currentFrontMatterEntry, let title = entry.contents?.entryTitle {
                        CommentaryFrontMatterEntryButton(title: title, text: toolText) { openFrontMatter(entry) }
                    }
                }
                .centeredInVisibleSpace()
            } else {
                commentaryScrollView(rows: commentaryRows)
                    .id("commentaryScroll_\(commentaryRequest.pageKey)")
            }
        }
        // Over the loading and empty states too, so the way back is always
        // there while away.
        .overlay(alignment: .top) {
            if let title = commentaryAwayBarTitle {
                CommentaryAwayBar(title: title, onBack: leaveCommentaryAway)
                    .padding(.top, commentaryAwayBarTop)
            }
        }
        .id("commentary_\(book)_\(startChapter ?? chapter)_\(endChapter ?? chapter)_\(selectedCommentarySeries)")
        // Once the reader's numbering is read: before, the chapters shown
        // beside it aren't known, and its own numbers would be read.
        .task(id: currentCommentaryNumbering == nil ? nil : commentaryRequest) {
            await loadCommentaryContent(currentCommentaryNumbering == nil ? nil : commentaryRequest)
        }
        .task(id: commentaryFrontMatterEntryRequest) { await loadCommentaryFrontMatterEntry(commentaryFrontMatterEntryRequest) }
        .lampSheet(item: $commentaryPreviewState) { _ in
            PreviewSheet(
                state: $commentaryPreviewState,
                translationId: panelTranslation,
                onNavigateToVerse: onNavigateToVerse,
                // A commentary cites in the English scheme; its arrow moves
                // this window's reader, in the translation it shows.
                namedByLamp: true,
                readerTranslationId: readerTranslationId
            )
        }
        .lampSheet(item: $commentaryFootnote) { footnote in
            commentaryFootnoteSheetContent(footnote: footnote)
                .lampSheet(item: $footnoteWord, content: wordSheet)
                .environment(\.leaveStudySheet, StudySheetExit { commentaryFootnote = nil })
        }
        .onChange(of: commentaryRequest) { commentaryPlaces.cancelDictionary() }
        .onDisappear { commentaryPlaces.cancel() }
        .dictionaryArticleSheet(
            $commentaryArticle, translationID: panelTranslation,
            readerTranslationID: readerTranslationId, onNavigateToVerse: onNavigateToVerse
        )
        .lampSheet(item: $commentaryLinkPage) { page in
            CommentaryLinkSheet(
                root: page,
                translationID: panelTranslation,
                readerTranslationID: readerTranslationId,
                onNavigateToVerse: onNavigateToVerse
            )
            .environment(\.leaveStudySheet, StudySheetExit { commentaryLinkPage = nil })
        }
        // As the library opens a book.
        .lampCover(item: $commentaryLinkedBook) { linked in
            BookModuleView(moduleId: linked.moduleID, initialPlace: linked.place)
                .environment(\.leaveStudySheet, StudySheetExit { commentaryLinkedBook = nil })
        }
        .bookPlaceAlert($commentaryPlaceAlert)
    }

    @ViewBuilder
    private func commentaryScrollView(rows: [CommentaryPanelRow]) -> some View {
        UIKitVerseList(
            items: rows.map { (verse: $0.unit.startReference, data: $0) },
            cellContent: { row in
                CommentaryUnitCell(
                    row: row,
                    text: toolText,
                    onScriptureTap: { sv, ev in
                        openCommentaryReference(sv: sv, ev: ev, at: nil)
                    },
                    onStrongsTap: { strongsKey in
                        let lookup = PhoneWordLookup.strongs(strongsKey, translationID: panelTranslation)
                        readerLexicon.open(lookup) { sheetWord = lookup }
                    },
                    onFootnoteTap: { _, footnote in
                        commentaryFootnote = footnote
                    },
                    onScriptureOccurrenceTap: { sv, ev, occurrence in
                        openCommentaryReference(sv: sv, ev: ev, at: occurrence)
                    },
                    onPassageTap: { sv, ev, translationID in
                        openCommentaryReference(sv: sv, ev: ev, at: nil, translationID: translationID)
                    },
                    onCommentaryPlace: openCommentaryPlace,
                    onBookPlace: openCommentaryBookPlace,
                    onDictionaryPlace: { commentaryArticle = DictionaryArticlePlace($0) },
                    hostPlaces: commentaryPlaces,
                    frontMatterTitle: row.index == 0 ? currentFrontMatterEntry?.contents?.entryTitle : nil,
                    onFrontMatterTap: row.index == 0 ? currentFrontMatterEntry.map { entry in { openFrontMatter(entry) } } : nil
                )
                .padding(.horizontal, 20)
                // A heading with nothing under it sits close to the next, so
                // a run of outline headings doesn't fill the panel.
                .padding(.top, row.drawn.isSpacedAsHeading ? 6 : 10)
                .padding(.bottom, row.drawn.isSpacedAsHeading ? 0 : 10)
                // Copied and looked up from, as the note sheet's text is.
                .textSelection(.enabled)
            },
            listId: "commentary_\(commentaryRequest.pageKey)_\(selectedCommentarySeries)_\(toolTextKey)",
            additionalTopOffset: 0,
                        topInset: (hideHeader ? sharedHeaderHeight : headerBarHeight)
                            + (isCommentaryAway ? CommentaryAwayBar.height : 0),
                        onToolbarCollapseChange: { collapsed in
                            withAnimation(.easeInOut(duration: 0.25)) {
                                toolbarsCollapsed = collapsed
                                if !collapsed { toolbarsHidden = false }
                            }
                        },
                        toolbarsCollapsed: toolbarsHidden || toolbarsCollapsed,
            landing: commentaryLanding(in: rows),
            onLanded: { commentaryLandings.done($0) },
            // A note's own page is in its commentary's numbering, which the
            // reader's verse can't be compared with.
            syncsWithReader: !isCommentaryAway,
            // Beside the reader, its verses cross into the rows' English
            // numbering.
            verseMapping: commentaryVerseMapping,
            endVerse: { $0.unit.endReference }
        )
        // Under the panel's header bar, which its automatic inset then clears.
        .ignoresSafeArea(.container, edges: hideHeader ? [] : .top)
    }

    /// The row the note sheet's arrow asked for, among `rows`, once they are
    /// the rows of the request shown, and its reader has arrived
    /// (`CommentaryLanding.rowToLand`): in the reader's chapters, or on the
    /// note's own page.
    private func commentaryLanding(in rows: [CommentaryPanelRow]) -> VerseListLanding? {
        guard commentaryRowsRequest == commentaryRequest,
              let row = CommentaryLanding.rowToLand(
                  pending: commentaryLandings.pending, away: commentaryAway,
                  series: commentaryRequest.series, reader: commentaryReaderPlace, now: Date()
              ),
              let index = CommentaryPanelPages.rowIndex(holding: row.unitID, in: rows) else { return nil }
        return VerseListLanding(index: index, serial: row.serial)
    }

    /// Whether the panel shows a note's own page, away from its reader's
    /// chapters.
    private var isCommentaryAway: Bool {
        commentaryAway?.applies(series: selectedCommentarySeries, reader: commentaryReaderPlace) == true
    }

    /// What the away bar says, while away: "Malachi 4 · Back to Malachi 3".
    private var commentaryAwayBarTitle: String? {
        guard isCommentaryAway, let away = commentaryAway else { return nil }
        return away.barTitle { canonicalBookName($0) ?? "Unknown" }
    }

    /// Where the away bar sits: under the panel's header bar, which the
    /// content is laid out below, or beside the reader under the shared
    /// header, which the panel runs on beneath to the window's top.
    private var commentaryAwayBarTop: CGFloat {
        hideHeader ? sharedHeaderHeight + windowSafeArea.top : 0
    }

    /// Takes in the pending landing and the reader's place: a landing taken
    /// away opens the note's page; the reader moving, the series changing
    /// or a newer landing here ends it. A landing taken away is given up at
    /// once, the away holding it from there, so a panel made anew doesn't
    /// take it again (found by Codex); an away ended gives its landing up,
    /// so coming back soon after doesn't take it either.
    private func settleCommentaryAway() {
        // Until the reader's numbering is read, the chapters shown beside
        // it aren't known: a landing on a covered chapter would go away.
        guard currentCommentaryNumbering != nil else { return }
        let held = commentaryAway
        let settled = CommentaryPanelAway.settled(
            held, pending: commentaryLandings.pending,
            series: selectedCommentarySeries, reader: commentaryReaderPlace, now: Date()
        )
        if settled != held { commentaryAway = settled }
        for serial in CommentaryPanelAway.landingsGivenUp(held: held, settled: settled) {
            commentaryLandings.done(serial)
        }
    }

    /// The away bar tapped: the panel back on the reader's chapters, where
    /// the list follows the reader again.
    private func leaveCommentaryAway() {
        if let away = commentaryAway { commentaryLandings.done(away.serial) }
        commentaryAway = nil
    }

    /// The reader's chapters, in its own numbering.
    private var commentaryReaderChapters: ClosedRange<Int> {
        let first = startChapter ?? chapter
        return first...max(first, endChapter ?? chapter)
    }

    /// The reader's book and chapters, which the panel follows, with the
    /// English chapters it shows beside them; its own numbers until its
    /// numbering is read.
    private var commentaryReaderPlace: CommentaryReaderPlace {
        currentCommentaryNumbering?.place(book: book, chapters: commentaryReaderChapters)
            ?? CommentaryReaderPlace(book: book, chapters: commentaryReaderChapters)
    }

    /// The translation the reader beside the panel shows.
    private var commentaryReaderTranslationID: String {
        readerTranslationId ?? panelTranslation
    }

    /// The reader's numbering, once read for the translation it shows, by
    /// this panel or an earlier one, since translations last changed.
    private var currentCommentaryNumbering: CommentaryReaderNumbering? {
        commentaryNumbering.flatMap { $0.translationID == commentaryReaderTranslationID && $0.isCurrent ? $0 : nil }
            ?? CommentaryReaderNumbering.known(commentaryReaderTranslationID)
    }

    /// How the list's verse sync crosses into the reader's numbering; nil
    /// where its chapters are numbered as English.
    private var commentaryVerseMapping: ReaderVerseMapping? {
        currentCommentaryNumbering?.verseMapping(book: book, chapters: commentaryReaderChapters)
    }

    /// Reads the reader translation's numbering off main, and keeps it if
    /// the reader still shows that translation.
    private func loadCommentaryNumbering(_ translationID: String) async {
        guard commentaryNumbering?.translationID != translationID || commentaryNumbering?.isCurrent == false else { return }
        if let known = CommentaryReaderNumbering.known(translationID) {
            commentaryNumbering = known
            return
        }
        let numbering = await Self.readCommentaryNumbering(translationID)
        // A read that began before a translation changed is not kept, though
        // its ID matches: the replacement's task would take it as read and
        // skip its own (found by Codex).
        guard !Task.isCancelled, translationID == commentaryReaderTranslationID, numbering.isCurrent else { return }
        commentaryNumbering = numbering
    }

    @concurrent nonisolated private static func readCommentaryNumbering(_ translationID: String) async -> CommentaryReaderNumbering {
        CommentaryReaderNumbering.read(translationID: translationID)
    }

    /// The series, book and chapters the commentary panel is showing.
    private var commentaryRequest: CommentaryPanelRequest {
        var request = CommentaryPanelRequest.shown(
            series: selectedCommentarySeries, reader: commentaryReaderPlace, away: commentaryAway, fontSize: Double(toolFontSize)
        )
        request.moduleID = pane.commentaryModuleID
        request.revision = commentaryRevision
        return request
    }

    /// Read and draw pages off the main actor. A later request can finish
    /// first, so the panel only applies rows for its current request.
    @concurrent nonisolated static func readCommentaryRows(
        _ request: CommentaryPanelRequest,
        bundled: BundledModuleDatabase,
        user: ModuleDatabase
    ) async -> (Bool, [CommentaryPanelRow])? {
        CommentaryPanelPages.read(request, bundled: bundled, user: user)
    }

    /// The series and book the panel's front-matter entry is for: the
    /// book shown, which on a note's own page may not be the reader's.
    private var commentaryFrontMatterEntryRequest: CommentaryFrontMatterEntryRequest {
        CommentaryFrontMatterEntryRequest(moduleID: commentaryRequest.moduleID, revision: commentaryRevision,
                                          series: selectedCommentarySeries, book: commentaryRequest.book)
    }

    /// The entry read for what the panel shows now; nil while another
    /// series' or book's is the one held.
    private var currentFrontMatterEntry: CommentaryFrontMatterEntry? {
        commentaryFrontMatterEntry.flatMap { $0.request == commentaryFrontMatterEntryRequest ? $0 : nil }
    }

    /// A volume's front-matter sections for the entry, bundled series
    /// first, as the rows are read (`readCommentaryRows`); nil only when
    /// cancelled. Off the main actor.
    @concurrent nonisolated static func readCommentaryFrontMatterEntry(
        _ request: CommentaryFrontMatterEntryRequest,
        bundled: BundledModuleDatabase,
        user: ModuleDatabase
    ) async -> CommentaryFrontMatterEntry? {
        let fromBundle = try? bundled.commentaryFrontMatterContents(
            seriesFull: request.series, bookNumber: request.book, moduleID: request.moduleID
        )
        if Task.isCancelled { return nil }
        // The bundle holds no front matter: a volume installed under its
        // series' name may (found by Codex).
        let contents = try? CommentaryFrontMatterEntry.preferring(fromBundle, moduleID: request.moduleID) {
            try user.commentaries.commentaryFrontMatterContents(
                seriesFull: request.series, bookNumber: request.book, moduleID: request.moduleID
            )
        }
        if Task.isCancelled { return nil }
        return CommentaryFrontMatterEntry(request: request, contents: contents)
    }

    /// Reads the entry for `request` as a child of the view's task, so a
    /// book changed under it cancels the read, and applies it only if the
    /// panel still asks for it. A chapter change in the same book reads
    /// nothing: the entry is the book's.
    private func loadCommentaryFrontMatterEntry(_ request: CommentaryFrontMatterEntryRequest) async {
        guard commentaryFrontMatterEntry?.request != request else { return }
        guard !request.series.isEmpty else { return }
        guard let entry = await Self.readCommentaryFrontMatterEntry(
            request, bundled: BundledModuleDatabase.shared, user: moduleDatabase
        ) else { return }
        guard !Task.isCancelled, request == commentaryFrontMatterEntryRequest else { return }
        commentaryFrontMatterEntry = entry
    }

    /// The entry tapped: the front matter in the link sheet, where its
    /// pages' links push onto it.
    private func openFrontMatter(_ entry: CommentaryFrontMatterEntry) {
        guard let place = entry.place else { return }
        commentaryPlaces.cancel()
        commentaryLinkPage = .frontMatter(place)
    }

    /// Reads and applies the rows of `request`; nil, while the reader's
    /// numbering is read, waits.
    private func loadCommentaryContent(_ request: CommentaryPanelRequest?) async {
        guard let request else {
            isCommentaryLoading = !selectedCommentarySeries.isEmpty
            return
        }
        guard !request.series.isEmpty else {
            isCommentaryLoading = false
            return
        }

        isCommentaryLoading = true
        let userDatabase = moduleDatabase
        let bundledDb = BundledModuleDatabase.shared

        // A child of this task, not a detached one, so the chapter change
        // that cancels this task cancels the read too.
        failedCommentaryRequest = nil
        guard let (coverage, rows) = await Self.readCommentaryRows(request, bundled: bundledDb, user: userDatabase) else {
            guard !Task.isCancelled, request == commentaryRequest else { return }
            failedCommentaryRequest = request
            isCommentaryLoading = false
            return
        }

        // A chapter change cancels this task, but `commentaryRequest` here
        // still reads the inputs it was started with, so the comparison
        // alone let a superseded load publish over the new chapter (found
        // by Codex).
        guard !Task.isCancelled, request == commentaryRequest else { return }
        commentarySeriesHasCoverage = coverage
        commentaryRows = rows
        commentaryRowsRequest = request
        // One the panel couldn't make in time is given up.
        if let landing = commentaryLandings.pending, landing.isStale(at: Date()) {
            commentaryLandings.done(landing.serial)
        }

        // Parse all tappable items for prev/next navigation
        let parsed = parseCommentaryItems(from: rows)
        allCommentaryItems = parsed.items
        commentaryItemByOccurrence = parsed.byOccurrence
        isCommentaryLoading = false
    }

    /// A commentary place tapped in the panel: its note, or a section of
    /// front matter, in the link sheet, or a section not there said to be
    /// missing;
    /// its passage, where no unit is there or the commentary isn't
    /// installed, in the panel's preview, stepping through the chapter's
    /// citations, in Lamp's numbering (the preview's `namedByLamp`).
    private func openCommentaryPlace(_ link: LampApplicationLink) {
        commentaryPlaces.commentaries.open(link, fontSize: Double(toolFontSize)) { opening in
            if let page = opening.page {
                commentaryLinkPage = page
            } else if let alert = opening.alert {
                commentaryPlaceAlert = alert
            } else if case .passage(let reference, let endReference) = opening {
                openCommentaryReference(sv: reference, ev: endReference, at: nil)
            }
        }
    }

    /// A place in a book a commentary links to: the book over the panel, or
    /// the alert saying what isn't there.
    private func openCommentaryBookPlace(_ place: BookPlaceLink) {
        commentaryPlaces.books.open(place) { opening in
            switch opening {
            case .book(let linked): commentaryLinkedBook = linked
            case .alert(let alert): commentaryPlaceAlert = alert
            }
        }
    }

    /// Parse all tappable items (verse refs, strongs) from commentary units for prev/next navigation
    /// Opens the preview for a tapped reference, with prev/next running
    /// through the chapter's references from that one. The tap's place
    /// finds it; without one (or if the units changed under it) the first
    /// reference to the same passage stands in.
    private func openCommentaryReference(
        sv: Int, ev: Int?, at occurrence: CommentaryItemOccurrence?, translationID: String? = nil
    ) {
        // A link naming its translation opens there, on its own, as the book
        // reader opens one: the chapter's citations are in the reader's.
        if let translationID {
            let item = PreviewItem.verse(
                index: 0, verseId: sv, endVerseId: ev,
                displayText: formatVerseRangeReference(sv, endVerseId: ev), translationId: translationID
            )
            commentaryPreviewState = PreviewSheetState(currentItem: item, allItems: [item])
            return
        }
        let tapped = occurrence.flatMap { commentaryItemByOccurrence[$0] }
            .flatMap { item -> PreviewItem? in
                if case .verse(let itemSv, let itemEv, _, _) = item.type, itemSv == sv, itemEv == ev {
                    return item
                }
                return nil
            }
        let matchingItem = tapped ?? allCommentaryItems.first(where: {
            if case .verse(let itemSv, let itemEv, _, _) = $0.type {
                return itemSv == sv && itemEv == ev
            }
            return false
        })
        if let matchingItem {
            let verseItems = allCommentaryItems.filter {
                if case .verse = $0.type { return true }
                return false
            }
            commentaryPreviewState = PreviewSheetState(currentItem: matchingItem, allItems: verseItems.isEmpty ? [matchingItem] : verseItems)
        } else {
            let displayText = formatVerseRangeReference(sv, endVerseId: ev)
            let item = PreviewItem.verse(index: 0, verseId: sv, endVerseId: ev, displayText: displayText)
            commentaryPreviewState = PreviewSheetState(currentItem: item, allItems: [item])
        }
    }

    /// Every tappable item in the chapter's commentary, in reading order,
    /// and where each reference sits, so a tap opens the one tapped rather
    /// than the first reference anywhere in the chapter to the same passage.
    private func parseCommentaryItems(
        from rows: [CommentaryPanelRow]
    ) -> (items: [PreviewItem], byOccurrence: [CommentaryItemOccurrence: PreviewItem]) {
        var items: [PreviewItem] = []
        var byOccurrence: [CommentaryItemOccurrence: PreviewItem] = [:]
        var index = 0

        for row in rows {
            for part in row.drawn.parts {
                switch part {
                case .text(let field, let text):
                    for (item, start) in parseAnnotatedTextItems(text, startIndex: &index) {
                        items.append(item)
                        if case .verse = item.type {
                            let key = CommentaryItemOccurrence(
                                unit: row.index,
                                occurrence: CommentaryScriptureOccurrence(field: field, start: start)
                            )
                            byOccurrence[key] = item
                        }
                    }
                case .blocks(_, let citations):
                    // Gathered in the read. A tap in blocks names no place
                    // in them, so it opens at the first citation of its
                    // passage, with the rest still to step through.
                    for citation in citations {
                        items.append(.verse(
                            index: index, verseId: citation.reference, endVerseId: citation.endReference,
                            displayText: citation.text
                        ))
                        index += 1
                    }
                }
            }
        }

        return (items, byOccurrence)
    }

    /// Parse tappable items from annotated text, each with its annotation's
    /// start offset.
    private func parseAnnotatedTextItems(_ annotatedText: AnnotatedText, startIndex: inout Int) -> [(PreviewItem, Int)] {
        guard let annotations = annotatedText.annotations else { return [] }

        var items: [(PreviewItem, Int)] = []
        let text = annotatedText.text

        for annotation in annotations {
            // Get display text from annotation range
            let scalars = text.unicodeScalars
            guard annotation.start >= 0, annotation.end > annotation.start,
                  annotation.start < scalars.count, annotation.end <= scalars.count else { continue }

            let startIdx = scalars.index(scalars.startIndex, offsetBy: annotation.start)
            let endIdx = scalars.index(scalars.startIndex, offsetBy: annotation.end)
            let startStringIdx = startIdx.samePosition(in: text) ?? text.startIndex
            let endStringIdx = endIdx.samePosition(in: text) ?? text.endIndex
            let displayText = String(text[startStringIdx..<endStringIdx])

            switch annotation.type {
            // A cross-reference that names its passage opens as a reference
            // does (see CommentaryRenderer), so it takes its place in the
            // run too.
            case .scripture, .crossref:
                if let sv = annotation.data?.sv {
                    let ev = annotation.data?.ev
                    items.append((PreviewItem.verse(index: startIndex, verseId: sv, endVerseId: ev, displayText: displayText), annotation.start))
                    startIndex += 1
                }
            case .strongs:
                if let key = annotation.data?.strongs ?? annotation.id {
                    items.append((PreviewItem.strongs(index: startIndex, key: key, displayText: displayText), annotation.start))
                    startIndex += 1
                }
            default:
                break
            }
        }

        return items
    }

    private func loadNotesModules() async {
        await notesPane.loadModules(from: notesStore.database, selection: $notesModuleId)
    }

    struct SeriesList: Sendable {
        let names: [String]
        let failed: Bool

        nonisolated func replacement(for selection: String, preferred: String?, lockedModule: LampExactID? = nil) -> String? {
            // A single volume's own title need not be a picker choice.
            guard lockedModule == nil, !failed, let first = names.first,
                  !names.contains(where: { LampExactID.same($0, selection) }) else { return nil }
            return names.first { LampExactID.same($0, preferred) } ?? first
        }
    }

    @concurrent nonisolated static func commentarySeriesList(
        bundled: BundledModuleDatabase, user: ModuleDatabase
    ) async -> SeriesList {
        var failed = !bundled.isReady
        var names: [String] = []
        do { names = try bundled.getBundledCommentarySeriesNames() }
        catch { failed = true }
        var seen = Set(names.map(LampExactID.init))
        do {
            let installed = try user.commentaries.getCommentarySeriesNames(onUnavailable: { failed = true })
            for name in installed where seen.insert(LampExactID(name)).inserted {
                names.append(name)
            }
        } catch { failed = true }
        return SeriesList(names: names, failed: failed)
    }

    @concurrent nonisolated private static func hasCommentary(_ id: LampExactID, user: ModuleDatabase) async -> Bool? {
        do {
            if try BundledModuleDatabase.shared.getAllBundledCommentaryModules().contains(where: { LampExactID($0.id) == id }) {
                return true
            }
            return try user.commentaries.commentaryIDs().contains { LampExactID($0) == id }
        } catch { return nil }
    }

    private func loadCommentarySeriesOnly() async {
        seriesGeneration &+= 1
        let generation = seriesGeneration
        let preferred = await Task.detached { UserDatabase.shared.getSettings().defaultCommentarySeries }.value
        guard !Task.isCancelled, generation == seriesGeneration else { return }
        let list = await Self.commentarySeriesList(bundled: .shared, user: moduleDatabase)
        guard !Task.isCancelled, generation == seriesGeneration else { return }
        seriesFailed = list.failed
        commentarySeries = list.names
        if let id = pane.commentaryModuleID {
            guard !list.failed else { return }
            let installed = await Self.hasCommentary(id, user: moduleDatabase)
            guard !Task.isCancelled, generation == seriesGeneration, id == pane.commentaryModuleID else { return }
            if installed == false { pane.followCommentarySeries() }
        }
        if let replacement = list.replacement(for: selectedCommentarySeries, preferred: preferred,
                                              lockedModule: pane.commentaryModuleID) {
            selectedCommentarySeries = replacement
        }
    }

    /// Format verse ID to display string (e.g., 40001001 -> "Matt 1:1")
    private func formatVerseReference(_ verseId: Int) -> String {
        let bookId = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000

        let bookName = canonicalBookName(bookId) ?? "?"
        return "\(bookName) \(chapter):\(verse)"
    }

    /// Format verse range reference (e.g., "Matt 1:1-5" or "Matt 1:1" or "Matt 1" for whole chapter)
    private func formatVerseRangeReference(_ verseId: Int, endVerseId: Int?) -> String {
        let bookId = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000

        let bookName = canonicalBookName(bookId) ?? "?"

        if let ev = endVerseId {
            let endChapter = (ev % 1000000) / 1000
            let endVerse = ev % 1000

            // Handle cross-chapter ranges
            if endChapter != chapter {
                // Cross-chapter: show "Book ch1:v1-ch2:v2" or "Book ch1-ch2" for whole chapters
                if verse == 1 && endVerse >= 900 {
                    return "\(bookName) \(chapter)-\(endChapter)"
                }
                return "\(bookName) \(chapter):\(verse)-\(endChapter):\(endVerse)"
            }

            // Same chapter
            if endVerse >= 900 {
                // Whole chapter sentinel (999) - show "Book chapter" without verse
                if verse == 1 {
                    return "\(bookName) \(chapter)"
                }
                // Partial chapter from verse N to end - just show start
                return "\(bookName) \(chapter):\(verse)+"
            }

            if endVerse != verse {
                return "\(bookName) \(chapter):\(verse)-\(endVerse)"
            }
        }
        return "\(bookName) \(chapter):\(verse)"
    }

    @ViewBuilder
    private func commentaryFootnoteSheetContent(footnote: CommentaryFootnote) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Render the footnote content with annotation support
                    AnnotatedTextView(
                        footnote.content,
                        style: .tool(toolText),
                        onScriptureTap: { sv, ev in
                            commentaryFootnote = nil
                            // A footnote's references aren't in the chapter's
                            // run, so the passage opens on its own: matching
                            // it to the first reference elsewhere to the same
                            // verse would start prev/next from that one.
                            let displayText = formatVerseRangeReference(sv, endVerseId: ev)
                            let item = PreviewItem.verse(index: 0, verseId: sv, endVerseId: ev, displayText: displayText)
                            commentaryPreviewState = PreviewSheetState(currentItem: item, allItems: [item])
                        },
                        onStrongsTap: { strongsKey in
                            let lookup = PhoneWordLookup.strongs(strongsKey, translationID: panelTranslation)
                            readerLexicon.open(lookup, leaving: StudySheetExit { commentaryFootnote = nil }) {
                                footnoteWord = lookup
                            }
                        }
                    )
                }
                .padding()
            }
            .navigationTitle("Footnote \(footnote.id)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        commentaryFootnote = nil
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
        }
        .presentationDetents([.fraction(0.325), .medium, .large])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
    }

    private var addVerseSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Start verse", selection: $newVerseStart) {
                        ForEach(1...maxVerseInChapter, id: \.self) { verse in
                            Text("\(verse)").tag(verse)
                        }
                    }

                    Picker("End verse", selection: $newVerseEnd) {
                        Text("Single verse").tag(nil as Int?)
                        ForEach((newVerseStart + 1)...max(newVerseStart + 1, maxVerseInChapter), id: \.self) { verse in
                            Text("\(verse)").tag(verse as Int?)
                        }
                    }
                } header: {
                    Text("Verse")
                } footer: {
                    if let overlap = overlappingSection {
                        Text("This overlaps with existing note: \(overlap.displayTitle)")
                            .foregroundColor(.orange)
                    } else {
                        Text("Select a single verse or a range")
                    }
                }

                if let overlappingSection {
                    Section {
                        Button {
                            noteEditor.focusOnOpen = Self.afterLastWord
                            notesPane.editInstead(overlappingSection)
                        } label: {
                            Label("Edit existing note instead", systemImage: "square.and.pencil")
                        }
                    }
                }
            }
            .navigationTitle("Add Verse Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        notesPane.addAsked = nil
                        resetAddVerseForm()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    // Off too while the panel has another chapter's notes:
                    // the sheet keeps the verses chosen until it's back.
                    Button("Add") {
                        addVerseSection()
                    }
                    .disabled(!notesPane.canAdd(newVerseStart, newVerseEnd ?? newVerseStart, in: notesPane.addAsked))
                }
            }
            .onChange(of: newVerseStart) { _, _ in
                // Reset end verse if it's now invalid
                if let end = newVerseEnd, end <= newVerseStart {
                    newVerseEnd = nil
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func findSectionId(forVerse verse: Int) -> String? {
        // First look for exact match (verse is within a section's range)
        for section in sections {
            if let start = section.verseStart, let end = section.verseEnd {
                if verse >= start && verse <= end {
                    return section.id
                }
            } else if let start = section.verseStart, start == verse {
                return section.id
            }
        }

        // No exact match - find the closest verse section
        let verseSections = sections.filter { !$0.isGeneral && $0.verseStart != nil }
        guard !verseSections.isEmpty else { return nil }

        var closestSection: NoteSection? = nil
        var closestDistance = Int.max

        for section in verseSections {
            guard let start = section.verseStart else { continue }
            let end = section.verseEnd ?? start

            // Calculate distance to this section
            let distance: Int
            if verse < start {
                distance = start - verse
            } else if verse > end {
                distance = verse - end
            } else {
                distance = 0 // Should have been caught above, but just in case
            }

            if distance < closestDistance {
                closestDistance = distance
                closestSection = section
            }
        }

        return closestSection?.id
    }

    private func loadNote() async {
        editingNoteSectionId = nil
        addNoteBlocked = false
        let asked = requestedNotes
        let isLoaded = await notesPane.loadNote(asked, store: notesStore, didSave: notesDidSave)
        // The words that kept a deleted module chosen have been asked about.
        if notesPane.pickerWaits { await loadNotesModules() }
        guard isLoaded else { return }
        forgetPooledNotes(in: asked)
        syncedSectionDrift = 0
        openRequestedNote()
        await checkSyncStatus()
    }

    /// Shows the chapter's notes as a sync pass left them, when another
    /// device changed them. Quietly: no spinner, and the pane keeps its
    /// place. A note being edited, or edits not yet saved, are left as they
    /// are; their save, and the pass it starts, bring the two together.
    private func takeInSyncedNotes() async {
        // Sync may have supplied the collection the failed load needed.
        // Consume the notification before retrying, even if it fails again.
        if loadedNotes == nil && !isLoading {
            syncedNotesWaiting = false
            await loadNote()
            return
        }
        // Busy first: the first load, before it names its chapter, is busy
        // too, and takes the notes once it lands.
        guard !notesAreBusy, !notesPane.hasEditsNotYetStored else {
            syncedNotesWaiting = true
            return
        }
        guard let scope = loadedNotes else { return }
        syncedNotesWaiting = false
        let generation = notesPane.generation
        // The notes as they stand now: a save or deletion made while the
        // read runs leaves them otherwise, and the read is older than it.
        let before = (noteFingerprint(sections), noteFingerprint(notesPane.load.savedSections)), told = notesPane.unseenNotes
        guard let chapter = try? await notesStore.readChapter(scope) else {
            syncedNotesWaiting = true
            return
        }
        // Another chapter or a load since owns the pane; an edit or a sheet
        // opened meanwhile takes the notes once it's done.
        guard generation == notesPane.generation, loadedNotes == scope else { return }
        guard before == (noteFingerprint(sections), noteFingerprint(notesPane.load.savedSections)) else {
            // Changed here meanwhile; read again once the pane is free.
            syncedNotesWaiting = true
            if !notesAreBusy { Task { await takeInSyncedNotes() } }
            return
        }
        guard !notesAreBusy, !notesPane.hasEditsNotYetStored else {
            syncedNotesWaiting = true
            return
        }
        let previousCount = sections.count
        if notesPane.takeInSyncedNotes(chapter, for: scope, told: told, beforeReplacing: { forgetPooledNotes(in: scope) }) {
            if !chapter.isReadOnly { addNoteBlocked = false }
            syncedSectionDrift += sections.count - previousCount
        } else {
            // The same notes may have received a picture on its own.
            notesMediaRevision &+= 1
        }
    }

    /// Something in the pane holds the notes as they are: one being typed,
    /// edits not yet saved, a deletion being confirmed, or a sheet that is
    /// about a note, which a synced copy could take away.
    private var notesAreBusy: Bool {
        // A load in flight may have read before the pass: what it brought is
        // read again once the load lands.
        notesPane.holdsNotes || editingNoteSectionId != nil || notesPane.isAsking
            || showingFootnoteEditor || showingNotePicturePicker
            || showingConflictSheet
    }

    /// The chapter's notes were read again from storage: a warm editor page
    /// still holding one of them must load it afresh, not carry its older
    /// text back as an edit.
    private func forgetPooledNotes(in scope: NotesScope) {
        TipTapPagePool.shared.forgetDocuments { $0.hasPrefix(scope.editorKeyPrefix) }
    }

    private func checkSyncStatus() async {
        pane.notesSync.show(notesModuleId)
        await pane.notesSync.check()
    }

    private func scheduleSave() {
        notesPane.scheduleSave(store: notesStore, didSave: notesDidSave)
    }

    private func notesDidSave() {
        Task { await checkSyncStatus() }
    }

    /// The notes list: the chapter's highlights first, at their own place
    /// before verse 1, then each note.
    private var notesListItems: [(verse: Int, data: NotesListItem)] {
        var items: [(verse: Int, data: NotesListItem)] = sections.map { section in
            let verseNum = section.verseStart ?? 0
            let verse = book * 1000000 + chapter * 1000 + verseNum
            return (verse: verse, data: .section(NoteSectionData(verse: verseNum, section: section)))
        }
        if !chapterHighlights.isEmpty {
            items.insert((verse: book * 1000000 + chapter * 1000, data: .highlights(chapterHighlights)), at: 0)
        }
        return items
    }

    @ViewBuilder
    private func notesListCell(_ item: NotesListItem, maximized: Bool) -> some View {
        switch item {
        case .highlights(let rows):
            ChapterHighlightsSection(
                title: "Highlights in \(bookName) \(chapter)",
                rows: rows,
                currentVerse: book * 1000000 + chapter * 1000 + currentVerse,
                font: toolText.font(),
                onSelect: { verseId in
                    if isMaximized { isMaximized = false }
                    onNavigateToVerse?(verseId)
                },
                onShowAll: {
                    // The reader opens Search, which the maximized notes'
                    // sheet would stand in front of: closed first.
                    if isMaximized {
                        isMaximized = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            SearchStateManager.shared.showsAllHighlights = true
                        }
                    } else {
                        SearchStateManager.shared.showsAllHighlights = true
                    }
                }
            )
        case .section(let data):
            noteSectionCell(data, maximized: maximized)
        }
    }

    /// What the chapter's highlights are, to read their rows again when it changes.
    private var chapterHighlightsKey: String {
        let chapterStart = book * 1000000 + chapter * 1000
        let marks = highlightManager.highlightsByVerse
            .filter { $0.key >= chapterStart && $0.key < chapterStart + 1000 }
            .values.joined()
            .map { "\($0.id ?? 0):\($0.sc)-\($0.ec):\($0.style):\($0.color ?? "")" }
            .sorted()
        return "\(chapterStart)|\(highlightManager.highlightsHidden)|\(highlightManager.themesRevision)|" + marks.joined(separator: ",")
    }

    private func loadChapterHighlights() async {
        let chapterStart = book * 1000000 + chapter * 1000
        let highlights = highlightManager.highlightsHidden ? [] : highlightManager.highlightsByVerse
            .filter { $0.key >= chapterStart && $0.key < chapterStart + 1000 }
            .values.flatMap { $0 }
        let translationId = highlightManager.currentTranslationId
        // The revision changes as soon as a theme draws, before its save.
        await highlightManager.writeTail?.value
        guard !Task.isCancelled else { return }
        let rows = await Task.detached(priority: .userInitiated) {
            await ChapterHighlightRow.load(highlights, translationId: translationId)
        }.value
        guard !Task.isCancelled else { return }
        chapterHighlights = rows
    }

    private func noteSectionCell(_ data: NoteSectionData, maximized: Bool) -> NoteSectionCell {
        let scope = loadedNotes
        let sectionId = data.section.id
        let readOnly = notesPane.isReadOnly
        let target = NoteDeletion(scope: requestedNotes, sectionID: sectionId, maximized: maximized)
        let note = NoteTarget(scope: requestedNotes, sectionID: sectionId)
        return NoteSectionCell(
            data: data,
            fontSize: toolFontSize,
            translationId: panelTranslation,
            editorKey: editorKey(for: sectionId),
            isEditorOpen: !readOnly && editingNoteSectionId == sectionId,
            noteEditor: maximized ? maximizedNoteEditor : panelNoteEditor,
            passageReference: passageReference(for: data.section),
            onOpenEditor: readOnly ? nil : { point in
                noteEditor.focusOnOpen = point
                editingNoteSectionId = sectionId
            },
            editing: notesPane.editing(data.section, store: notesStore, didSave: notesDidSave),
            onNavigateToVerseId: { verseId in
                if isMaximized { isMaximized = false }
                onNavigateToVerse?(verseId)
            },
            onDictionary: { place in
                if isMaximized { maximizedArticle = place }
                else { noteArticle = place }
            },
            onStrongs: { key in
                let lookup = PhoneWordLookup.strongs(key, translationID: panelTranslation)
                readerLexicon.open(lookup, leaving: StudySheetExit { isMaximized = false }) {
                    if isMaximized { maximizedWord = lookup }
                    else { sheetWord = lookup }
                }
            },
            onEditVerseRange: { startChangingVerses(of: note) },
            onShowFootnotePicker: { showFootnotePicker(for: note) },
            onEditFootnote: readOnly ? nil : { editFootnote($0, in: note) },
            isDeleting: Binding(
                get: { noteToDelete == target },
                set: { presented in
                    if presented {
                        guard maximized == isMaximized, target.index(in: sections, scope: deletionScope) != nil else { return }
                        noteToDelete = target
                    } else if noteToDelete == target {
                        noteToDelete = nil
                    }
                }
            ),
            onDelete: { deleteNote(target) },
            onShowPassage: { showPassage(of: note) },
            media: scope.map {
                notesStore.pictures(data.section.mediaJson, moduleId: $0.moduleId, verseId: $0.verseId(data.section.verseStart ?? 0))
            } ?? [:],
            onAddPicture: {
                guard notesPane.index(of: note) != nil else { return }
                notesPane.askForPicture(in: sectionId)
                pictureInserted = false
                showingNotePicturePicker = true
            }
        )
    }

    private var notePicturePicker: some View {
        // The picker holds on to what it was opened for.
        let asked = notesPane.pictureAsked
        return ImagePickerSheet(isPresented: $showingNotePicturePicker) { image in
            guard let asked else { return }
            writeFiles(since: asked.since) { addPicture(image, for: asked, in: $0) }
        }
    }

    /// Runs a change to the notes' pictures, once a wipe under way has let
    /// it in.
    private func writeFiles(since: Int, _ body: @escaping (PersonalWriteDoor.Entry) -> Void) {
        let door = notesStore.database.personalWrites
        switch door.enter(since: since) {
        case .enter(let write):
            defer { write.end() }
            body(write)
        case .refused(let why):
            notesPane.refused(why, holdingText: notesPane.hasEditsNotYetStored)
        case .wait:
            Task {
                do {
                    let write = try await door.entry(since: since)
                    defer { write.end() }
                    body(write)
                } catch {
                    notesPane.refused(error, holdingText: notesPane.hasEditsNotYetStored)
                }
            }
        }
    }

    /// Puts a picture in the note open in the editor, at its caret.
    private func addPicture(_ image: UIImage, for asked: NotesPane.PictureRequest, in write: PersonalWriteDoor.Entry) {
        do {
            guard let added = try notesPane.addPicture(
                image, for: asked, open: editingNoteSectionId, store: notesStore, in: write
            ) else { return }
            pictureInserted = true
            noteEditor.insertPicture(id: added.id, media: added.media)
            scheduleSave()
        } catch {
            print("[Notes] Failed to add a picture: \(error)")
            if error is ModuleDatabase.KindNotReady {
                notesPane.refused(error, holdingText: notesPane.hasEditsNotYetStored)
            }
        }
    }

    private var notePassageSheet: some View {
        PreviewSheet(
            state: $passagePreview,
            translationId: panelTranslation,
            onNavigateToVerse: { verseId in
                if isMaximized { isMaximized = false }
                onNavigateToVerse?(verseId)
            },
            contextChoice: $notesPassageContext
        )
    }

    private func passageReference(for section: NoteSection) -> String? {
        guard let start = section.verseStart else { return nil }
        let end = section.verseEnd ?? start
        return start == end ? "\(bookName) \(chapter):\(start)" : "\(bookName) \(chapter):\(start)–\(end)"
    }

    /// The verses a note is about, with what surrounds them, in a sheet. The
    /// note keeps its caret, and typing carries on when the sheet closes.
    private func showPassage(of note: NoteTarget) {
        guard let index = notesPane.index(of: note), let start = sections[index].verseStart else { return }
        let end = sections[index].verseEnd ?? start
        let first = book * 1_000_000 + chapter * 1000 + start
        let last = book * 1_000_000 + chapter * 1000 + end
        if sections[index].id == editingNoteSectionId { noteEditor.saveSelection() }
        let item = PreviewItem.verse(
            index: 0, verseId: first, endVerseId: last == first ? nil : last,
            displayText: passageReference(for: sections[index]) ?? ""
        )
        passagePreview = PreviewSheetState(currentItem: item, allItems: [item])
    }

    /// Opens the note Add Note asked for, once this chapter's notes are in:
    /// opened before, it would be cleared by the load.
    private func openRequestedNote() {
        guard let asked = requestAddNoteForVerse, !isLoading,
              loadedNotes == requestedNotes, let verse = loadedNotes?.verse(asked) else { return }
        requestAddNoteForVerse = nil
        addNoteBlocked = notesPane.isReadOnly
        guard !addNoteBlocked else { return }
        openNote(forVerse: verse)
    }

    /// Opens the note on a verse in the editor, the keyboard up and the caret
    /// at its end, adding one if there is none.
    private func openNote(forVerse verse: Int) {
        openEditor(on: notesPane.section(forVerse: verse))
    }

    private func openChapterNote() {
        openEditor(on: notesPane.section(forVerse: 0))
    }

    /// Past the end of any text, for the caret to go after the last word.
    private static let afterLastWord = CGPoint(x: 100_000, y: 100_000)

    private func openEditor(on sectionId: String) {
        noteEditor.focusOnOpen = Self.afterLastWord
        notesPane.open(sectionId)
    }

    private func deleteNote(_ target: NoteDeletion) {
        noteToDelete = nil
        guard target.maximized == isMaximized,
              let index = target.index(in: sections, scope: deletionScope) else { return }
        if sections[index].id == editingNoteSectionId { editingNoteSectionId = nil }
        notesPane.deleteSection(at: index)
        scheduleSave()
    }

    /// Names a section to the editor, across rebuilds of the list.
    private func editorKey(for sectionId: String) -> String {
        loadedNotes?.editorKey(sectionId) ?? sectionId
    }

    private func addVerseSection() {
        guard let id = notesPane.addSection(newVerseStart, newVerseEnd ?? newVerseStart, in: notesPane.addAsked) else { return }
        notesPane.addAsked = nil
        resetAddVerseForm()
        openEditor(on: id)
    }

    private func resetAddVerseForm() {
        newVerseStart = 1
        newVerseEnd = nil
    }

    private func noteLanding(in items: [(verse: Int, data: NotesListItem)]) -> VerseListLanding? {
        guard let id = notesPane.noteToShow, let index = items.firstIndex(where: { $0.data.rowID == id }) else { return nil }
        return VerseListLanding(index: index, serial: notesPane.notesShown)
    }

    /// The panel's own More menu.
    private var panelOptionsMenu: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Panel options (combined container)
            VStack(alignment: .leading, spacing: 0) {
                StudyMoreActions(pane: pane, notes: notesModules, commentary: commentarySeries) {
                    showingOptionsMenu = false
                }
                Divider()

                // The notes' sync, and Maximize (notes mode only)
                if panelMode == .notes {
                    NotesSyncRow(status: pane.notesSync)

                    Divider()

                    Button {
                        showingOptionsMenu = false
                        isMaximized = true
                    } label: {
                        Label("Maximize", systemImage: "arrow.down.left.and.arrow.up.right")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    Divider()
                }

                // Scroll link toggle
                if panelMode.linksScroll {
                    Button {
                        isScrollLinked.toggle()
                        showingOptionsMenu = false
                    } label: {
                        Label(
                            isScrollLinked ? "Unlink Scroll" : "Link Scroll",
                            systemImage: isScrollLinked ? "link.circle.fill" : "link.circle"
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                // Split direction toggle (iPad only)
                if horizontalSizeClass != .compact {
                    if panelMode.linksScroll { Divider() }

                    Button {
                        notesPanelOrientation = notesPanelOrientation == "right" ? "bottom" : "right"
                        showingOptionsMenu = false
                    } label: {
                        Label(
                            notesPanelOrientation == "right" ? "Split Below" : "Split Right",
                            systemImage: notesPanelOrientation == "right" ? "rectangle.split.1x2" : "rectangle.split.2x1"
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                if panelMode.linksScroll || horizontalSizeClass != .compact { Divider() }

                // Hide Tools
                Button {
                    showingOptionsMenu = false
                    if panelMode == .notes {
                        editingNoteSectionId = nil
                    }
                    notesPanelVisible = false
                } label: {
                    Label("Hide Tools", systemImage: "rectangle.portrait")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(14)

            ToolTextSettingsCard(toolFontSize: $toolFontSize)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(14)
        }
    }

    // MARK: - Editing

    private var editVerseSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Start verse", selection: $editVerseStart) {
                        ForEach(1...maxVerseInChapter, id: \.self) { verse in
                            Text("\(verse)").tag(verse)
                        }
                    }

                    Picker("End verse", selection: $editVerseEnd) {
                        Text("Single verse").tag(nil as Int?)
                        ForEach((editVerseStart + 1)...max(editVerseStart + 1, maxVerseInChapter), id: \.self) { verse in
                            Text("\(verse)").tag(verse as Int?)
                        }
                    }
                } header: {
                    Text("Verse")
                } footer: {
                    if let overlap = editOverlappingSection {
                        Text("This overlaps with existing note: \(overlap.displayTitle)")
                            .foregroundColor(.orange)
                    } else {
                        Text("Select a single verse or a range")
                    }
                }

                if let editOverlappingSection {
                    Section {
                        Button {
                            noteEditor.focusOnOpen = Self.afterLastWord
                            notesPane.editInstead(editOverlappingSection)
                        } label: {
                            Label("Edit existing note instead", systemImage: "square.and.pencil")
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        deleteEditingSection()
                    } label: {
                        Label("Delete this verse note", systemImage: "trash")
                    }
                    .disabled(!notesPane.canChange(notesPane.versesAsked))
                }
            }
            .navigationTitle("Edit Verse Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        notesPane.versesAsked = nil
                        resetEditVerseForm()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    // As Delete is, off too while the panel hasn't the note:
                    // the sheet keeps the verses chosen until it's back.
                    Button("Save") {
                        saveEditedVerseRange()
                    }
                    .disabled(!notesPane.canChange(notesPane.versesAsked) || editOverlappingSection != nil)
                }
            }
            .onChange(of: editVerseStart) { _, _ in
                // Reset end verse if it's now invalid
                if let end = editVerseEnd, end <= editVerseStart {
                    editVerseEnd = nil
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func startChangingVerses(of note: NoteTarget) {
        guard let index = notesPane.index(of: note), let start = sections[index].verseStart else { return }
        editVerseStart = start
        editVerseEnd = sections[index].verseEnd != start ? sections[index].verseEnd : nil
        notesPane.versesAsked = note
    }

    private func resetEditVerseForm() {
        editVerseStart = 1
        editVerseEnd = nil
    }

    private func saveEditedVerseRange() {
        let note = notesPane.versesAsked, start = editVerseStart, end = editVerseEnd ?? editVerseStart
        writeFiles(since: notesPane.load.since) { write in
            // A wipe can keep it waiting, and the sheet be closed meanwhile.
            guard notesPane.versesAsked == note,
                  notesPane.changeVerses(of: note, to: start, end, store: notesStore, in: write) else { return }
            // Its verses are its name, so no note has the old one now.
            if note?.sectionID == editingNoteSectionId { editingNoteSectionId = nil }
            scheduleSave()

            notesPane.versesAsked = nil
            resetEditVerseForm()
        }
    }

    private func deleteEditingSection() {
        let note = notesPane.versesAsked
        guard notesPane.delete(note) else { return }
        if note?.sectionID == editingNoteSectionId { editingNoteSectionId = nil }
        scheduleSave()

        notesPane.versesAsked = nil
        resetEditVerseForm()
    }

    // MARK: - Footnote Editing

    private var footnoteEditorSheet: some View {
        // Check if we're editing an existing footnote (vs inserting new)
        let isEditingExisting: Bool = {
            guard let sectionIndex = notesPane.index(of: footnoteNote),
                  let footnoteId = editingFootnoteId,
                  let footnotes = sections[sectionIndex].footnotes,
                  let footnote = footnotes.first(where: { $0.id == footnoteId }) else {
                return false
            }
            // It's existing if it has non-empty content (not just created)
            return !footnote.content.plainText.isEmpty
        }()

        // Get existing footnotes for the picker
        let existingFootnotes: [UserNotesFootnote] = {
            guard let sectionIndex = notesPane.index(of: footnoteNote) else { return [] }
            return sections[sectionIndex].footnotes ?? []
        }()

        return NavigationStack {
            Form {
                // Show mode picker only when inserting (not editing existing)
                if !isEditingExisting && !existingFootnotes.isEmpty {
                    Picker("", selection: $footnoteInsertMode) {
                        ForEach(FootnoteInsertMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                if footnoteInsertMode == .useExisting && !isEditingExisting && !existingFootnotes.isEmpty {
                    // Use existing footnote picker
                    Section {
                        Picker("Select Footnote", selection: $selectedExistingFootnoteId) {
                            Text("Select...").tag(nil as String?)
                            ForEach(existingFootnotes, id: \.id) { footnote in
                                let preview = footnote.content.plainText.prefix(40)
                                let truncated = footnote.content.plainText.count > 40
                                Text("[\(footnote.id)] \(preview)\(truncated ? "..." : "")")
                                    .tag(footnote.id as String?)
                            }
                        }
                        .pickerStyle(.menu)
                    } footer: {
                        Text("Insert a reference to an existing footnote.")
                    }
                } else {
                    // Create new footnote editor
                    Section {
                        TextEditor(text: $footnoteContent)
                            .frame(minHeight: 100)
                    } header: {
                        if isEditingExisting, let id = editingFootnoteId {
                            Text("Footnote [\(id)]")
                        } else {
                            Text("New Footnote")
                        }
                    } footer: {
                        Text("Enter the footnote content.")
                    }

                    // Delete button for existing footnotes
                    if isEditingExisting, let footnoteId = editingFootnoteId {
                        Section {
                            Button(role: .destructive) {
                                guard notesPane.canChange(footnoteNote), let index = notesPane.index(of: footnoteNote) else { return }
                                deleteFootnote(id: footnoteId, fromSectionAt: index)
                                showingFootnoteEditor = false
                                resetFootnoteForm()
                            } label: {
                                HStack {
                                    Spacer()
                                    Text("Delete Footnote")
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(isEditingExisting ? "Edit Footnote" : "Insert Footnote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelFootnoteEditor()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(footnoteInsertMode == .useExisting && !isEditingExisting ? "Insert" : "Save") {
                        if footnoteInsertMode == .useExisting && !isEditingExisting {
                            insertSelectedExistingFootnote()
                        } else {
                            saveFootnote()
                        }
                    }
                    // Off too while the panel hasn't the note, so what was
                    // typed stays here until it's back.
                    .disabled(!notesPane.canChange(footnoteNote) || (footnoteInsertMode == .useExisting && !isEditingExisting
                              ? selectedExistingFootnoteId == nil
                              : footnoteContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
        .staysForLinks()
        .presentationDetents([.medium])
    }

    private func insertSelectedExistingFootnote() {
        guard notesPane.canChange(footnoteNote), let sectionIndex = notesPane.index(of: footnoteNote),
              let footnoteId = selectedExistingFootnoteId else { return }

        let marker = "[^\(footnoteId)]"

        // Insert marker at cursor position or end of content
        if footnoteGoesThroughEditor {
            noteEditor.insertFootnoteRef(footnoteId)
        } else if let cursor = pendingFootnoteInsertCursor {
            notesPane.rewriteText(ofSectionAt: sectionIndex) { content in
                let insertIndex = content.index(content.startIndex, offsetBy: min(cursor, content.count))
                content.insert(contentsOf: marker, at: insertIndex)
            }
        } else {
            // Append to end
            notesPane.rewriteText(ofSectionAt: sectionIndex) { content in
                if !content.isEmpty && !content.hasSuffix(" ") { content += " " }
                content += marker
            }
        }

        scheduleSave()
        showingFootnoteEditor = false
        resetFootnoteForm()
    }

    private func cancelFootnoteEditor() {
        // If we created an empty footnote (from long-press), delete it and its marker
        if let sectionIndex = notesPane.index(of: footnoteNote),
           let footnoteId = editingFootnoteId {
            // Check if this footnote is empty (just created)
            if let footnotes = sections[sectionIndex].footnotes,
               let footnote = footnotes.first(where: { $0.id == footnoteId }),
               footnote.content.plainText.isEmpty {
                // Delete the empty footnote
                deleteFootnote(id: footnoteId, fromSectionAt: sectionIndex)
            }
        }

        showingFootnoteEditor = false
        resetFootnoteForm()
    }

    /// Show footnote editor to insert existing or create new footnote
    private func showFootnotePicker(for note: NoteTarget, cursorPosition: Int? = nil) {
        guard notesPane.index(of: note) != nil else { return }
        // The section in the editor takes the reference at its caret, kept
        // while the sheet has the focus; any other has it added at its end.
        footnoteGoesThroughEditor = note.sectionID == editingNoteSectionId
        if footnoteGoesThroughEditor { noteEditor.saveSelection() }
        footnoteNote = note
        editingFootnoteId = nil
        footnoteContent = ""
        footnoteInsertMode = .createNew
        selectedExistingFootnoteId = nil
        pendingFootnoteInsertCursor = cursorPosition
        showingFootnoteEditor = true
    }

    private func editFootnote(_ footnote: UserNotesFootnote, in note: NoteTarget) {
        footnoteNote = note
        editingFootnoteId = footnote.id
        footnoteContent = footnote.content.plainText
        showingFootnoteEditor = true
    }

    private func deleteFootnote(id: String, fromSectionAt index: Int) {
        guard index < sections.count else { return }
        notesPane.deleteFootnote(id: id, fromSectionAt: index)
        scheduleSave()
    }

    private func saveFootnote() {
        guard notesPane.canChange(footnoteNote), let sectionIndex = notesPane.index(of: footnoteNote) else { return }

        let trimmedContent = footnoteContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty else { return }

        var footnotes = sections[sectionIndex].footnotes ?? []

        if let existingId = editingFootnoteId {
            // Update existing footnote
            if let idx = footnotes.firstIndex(where: { $0.id == existingId }) {
                footnotes[idx] = UserNotesFootnote(id: existingId, content: .text(trimmedContent), type: footnotes[idx].type)
            }
        } else {
            // Add new footnote
            let newId = String(footnotes.count + 1)
            let newFootnote = UserNotesFootnote(id: newId, content: .text(trimmedContent))
            footnotes.append(newFootnote)

            // Insert footnote marker at cursor position or end of content
            let marker = "[^\(newId)]"
            if footnoteGoesThroughEditor {
                noteEditor.insertFootnoteRef(newId)
            } else if let cursor = pendingFootnoteInsertCursor {
                notesPane.rewriteText(ofSectionAt: sectionIndex) { content in
                    let insertIndex = content.index(content.startIndex, offsetBy: min(cursor, content.count))
                    content.insert(contentsOf: marker, at: insertIndex)
                }
            } else {
                notesPane.rewriteText(ofSectionAt: sectionIndex) { content in
                    if !content.isEmpty && !content.hasSuffix(" ") { content += " " }
                    content += marker
                }
            }
        }

        sections[sectionIndex].footnotes = footnotes

        showingFootnoteEditor = false
        resetFootnoteForm()
        scheduleSave()
    }

    private func resetFootnoteForm() {
        footnoteNote = nil
        editingFootnoteId = nil
        footnoteContent = ""
        footnoteInsertMode = .createNew
        selectedExistingFootnoteId = nil
        pendingFootnoteInsertCursor = nil
        footnoteGoesThroughEditor = false
    }

    // MARK: - Gap Calculation

    private func verseGaps() -> [(after: Int?, gapStart: Int, gapEnd: Int)] {
        let verseSections = sections.filter { !$0.isGeneral }.sorted { ($0.verseStart ?? 0) < ($1.verseStart ?? 0) }

        var gaps: [(after: Int?, gapStart: Int, gapEnd: Int)] = []

        // Check gap before first verse section
        if let first = verseSections.first, let firstStart = first.verseStart, firstStart > 1 {
            gaps.append((after: nil, gapStart: 1, gapEnd: firstStart - 1))
        } else if verseSections.isEmpty && maxVerseInChapter > 0 {
            // No verse sections at all - entire chapter is a gap
            gaps.append((after: nil, gapStart: 1, gapEnd: maxVerseInChapter))
        }

        // Check gaps between sections
        for i in 0..<verseSections.count {
            let current = verseSections[i]
            let currentEnd = current.verseEnd ?? current.verseStart ?? 0

            if i + 1 < verseSections.count {
                let next = verseSections[i + 1]
                let nextStart = next.verseStart ?? 0

                if nextStart > currentEnd + 1 {
                    gaps.append((after: currentEnd, gapStart: currentEnd + 1, gapEnd: nextStart - 1))
                }
            } else {
                // After last section - check if there's a gap to end of chapter
                if currentEnd < maxVerseInChapter {
                    gaps.append((after: currentEnd, gapStart: currentEnd + 1, gapEnd: maxVerseInChapter))
                }
            }
        }

        return gaps
    }

    private func addVerseSectionWithRange(start: Int, end: Int?) {
        newVerseStart = start
        newVerseEnd = end
        notesPane.addAsked = loadedNotes
    }
}

// MARK: - Verse Reference Parser

struct ParsedVerseReference: Identifiable {
    let id = UUID()
    let range: Range<String.Index>
    let displayText: String
    let bookId: Int
    let chapter: Int
    let startVerse: Int
    let endVerse: Int?

    var verseId: Int {
        bookId * 1000000 + chapter * 1000 + startVerse
    }

    var endVerseId: Int? {
        guard let end = endVerse else { return nil }
        return bookId * 1000000 + chapter * 1000 + end
    }
}

class VerseReferenceParser {
    static let shared = VerseReferenceParser()

    private var bookNameToId: [String: Int] = [:]
    private var bookAbbrevToId: [String: Int] = [:]

    private init() {
        // Build lookup tables from realm
        let books = (try? BundledModuleDatabase.shared.getAllBooks()) ?? []
        for book in books {
            // Full name (case insensitive)
            bookNameToId[book.name.lowercased()] = book.id
            // OSIS ID (e.g., "Gen", "Matt")
            bookAbbrevToId[book.osisId.lowercased()] = book.id
            // Paratext abbreviation
            if !book.osisParatextAbbreviation.isEmpty {
                bookAbbrevToId[book.osisParatextAbbreviation.lowercased()] = book.id
            }
        }
        // Add common abbreviations
        // OT
        bookAbbrevToId["1sam"] = bookNameToId["1 samuel"]
        bookAbbrevToId["2sam"] = bookNameToId["2 samuel"]
        bookAbbrevToId["1ki"] = bookNameToId["1 kings"]
        bookAbbrevToId["2ki"] = bookNameToId["2 kings"]
        bookAbbrevToId["1kgs"] = bookNameToId["1 kings"]
        bookAbbrevToId["2kgs"] = bookNameToId["2 kings"]
        bookAbbrevToId["1chr"] = bookNameToId["1 chronicles"]
        bookAbbrevToId["2chr"] = bookNameToId["2 chronicles"]
        bookAbbrevToId["prov"] = bookNameToId["proverbs"]
        bookAbbrevToId["eccl"] = bookNameToId["ecclesiastes"]
        bookAbbrevToId["ecc"] = bookNameToId["ecclesiastes"]
        bookAbbrevToId["song"] = bookNameToId["song of solomon"]
        bookAbbrevToId["sos"] = bookNameToId["song of solomon"]
        bookAbbrevToId["lam"] = bookNameToId["lamentations"]
        bookAbbrevToId["ezek"] = bookNameToId["ezekiel"]
        bookAbbrevToId["eze"] = bookNameToId["ezekiel"]
        bookAbbrevToId["dan"] = bookNameToId["daniel"]
        bookAbbrevToId["hos"] = bookNameToId["hosea"]
        bookAbbrevToId["mic"] = bookNameToId["micah"]
        bookAbbrevToId["nah"] = bookNameToId["nahum"]
        bookAbbrevToId["hab"] = bookNameToId["habakkuk"]
        bookAbbrevToId["zeph"] = bookNameToId["zephaniah"]
        bookAbbrevToId["hag"] = bookNameToId["haggai"]
        bookAbbrevToId["zech"] = bookNameToId["zechariah"]
        bookAbbrevToId["mal"] = bookNameToId["malachi"]
        // NT
        bookAbbrevToId["mk"] = bookNameToId["mark"]
        bookAbbrevToId["lk"] = bookNameToId["luke"]
        bookAbbrevToId["jn"] = bookNameToId["john"]
        bookAbbrevToId["rom"] = bookNameToId["romans"]
        bookAbbrevToId["1cor"] = bookNameToId["1 corinthians"]
        bookAbbrevToId["2cor"] = bookNameToId["2 corinthians"]
        bookAbbrevToId["gal"] = bookNameToId["galatians"]
        bookAbbrevToId["eph"] = bookNameToId["ephesians"]
        bookAbbrevToId["phil"] = bookNameToId["philippians"]
        bookAbbrevToId["col"] = bookNameToId["colossians"]
        bookAbbrevToId["1thess"] = bookNameToId["1 thessalonians"]
        bookAbbrevToId["2thess"] = bookNameToId["2 thessalonians"]
        bookAbbrevToId["1tim"] = bookNameToId["1 timothy"]
        bookAbbrevToId["2tim"] = bookNameToId["2 timothy"]
        bookAbbrevToId["tit"] = bookNameToId["titus"]
        bookAbbrevToId["phm"] = bookNameToId["philemon"]
        bookAbbrevToId["heb"] = bookNameToId["hebrews"]
        bookAbbrevToId["jas"] = bookNameToId["james"]
        bookAbbrevToId["1pet"] = bookNameToId["1 peter"]
        bookAbbrevToId["2pet"] = bookNameToId["2 peter"]
        bookAbbrevToId["1jn"] = bookNameToId["1 john"]
        bookAbbrevToId["2jn"] = bookNameToId["2 john"]
        bookAbbrevToId["3jn"] = bookNameToId["3 john"]
        bookAbbrevToId["rev"] = bookNameToId["revelation"]
    }

    /// Parse all verse references from text
    /// Supports both bracketed [John 3:16] and unbracketed "John 3:16" formats
    func parse(_ text: String) -> [ParsedVerseReference] {
        var references: [ParsedVerseReference] = []

        // First, try bracketed format [Book Chapter:Verse]
        references.append(contentsOf: parseBracketed(text))

        // Then, try unbracketed format "Book Chapter:Verse"
        references.append(contentsOf: parseUnbracketed(text))

        // Remove duplicates (same range) and sort by position
        var seen = Set<String>()
        return references
            .sorted { $0.range.lowerBound < $1.range.lowerBound }
            .filter { ref in
                let key = "\(ref.range.lowerBound)-\(ref.range.upperBound)"
                if seen.contains(key) { return false }
                seen.insert(key)
                return true
            }
    }

    /// Parse bracketed references like [John 3:16]
    private func parseBracketed(_ text: String) -> [ParsedVerseReference] {
        var references: [ParsedVerseReference] = []

        // Pattern: [Book Chapter:Verse] or [Book Chapter:Verse-EndVerse]
        let pattern = #"\[([1-3]?\s?[A-Za-z]+)\s+(\d+):(\d+)(?:-(\d+))?\]"#

        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return references
        }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        for match in matches {
            guard match.numberOfRanges >= 4,
                  let fullRange = Range(match.range, in: text),
                  let bookRange = Range(match.range(at: 1), in: text),
                  let chapterRange = Range(match.range(at: 2), in: text),
                  let verseRange = Range(match.range(at: 3), in: text) else {
                continue
            }

            let bookStr = String(text[bookRange]).trimmingCharacters(in: .whitespaces)
            let chapterStr = String(text[chapterRange])
            let verseStr = String(text[verseRange])

            var endVerse: Int? = nil
            if match.numberOfRanges >= 5, match.range(at: 4).location != NSNotFound,
               let endVerseRange = Range(match.range(at: 4), in: text) {
                endVerse = Int(String(text[endVerseRange]))
            }

            guard let chapter = Int(chapterStr),
                  let startVerse = Int(verseStr),
                  let bookId = resolveBookId(bookStr) else {
                continue
            }

            // Validate that the verse exists (using any translation)
            let verseId = bookId * 1000000 + chapter * 1000 + startVerse
            let translationId = UserDatabase.shared.getSettings().readerTranslation
            let exists = (try? TranslationDatabase.shared.verseExists(translationId: translationId, ref: verseId)) ?? false

            if exists {
                let displayText = String(text[fullRange])
                    .dropFirst() // Remove [
                    .dropLast()  // Remove ]
                references.append(ParsedVerseReference(
                    range: fullRange,
                    displayText: String(displayText),
                    bookId: bookId,
                    chapter: chapter,
                    startVerse: startVerse,
                    endVerse: endVerse
                ))
            }
        }

        return references
    }

    /// Parse unbracketed references like "John 3:16" or "1 Cor 13:4-7"
    private func parseUnbracketed(_ text: String) -> [ParsedVerseReference] {
        var references: [ParsedVerseReference] = []

        // Build pattern from known book names and abbreviations
        // Match: BookName Chapter:Verse or BookName Chapter:Verse-EndVerse
        // Book names can be: Genesis, Gen, 1 John, 1John, 1 Jn, etc.

        // Pattern explanation:
        // - Optional number prefix (1, 2, 3) with optional space
        // - Book name (letters only, at least 2 chars)
        // - Optional period after abbreviation
        // - Required space
        // - Chapter number
        // - Colon
        // - Verse number
        // - Optional dash and end verse
        let pattern = #"(?<!\[)(?<!\w)([1-3]?\s?[A-Za-z]{2,})\.?\s+(\d{1,3}):(\d{1,3})(?:-(\d{1,3}))?(?!\])(?!\w)"#

        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return references
        }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        for match in matches {
            guard match.numberOfRanges >= 4,
                  let fullRange = Range(match.range, in: text),
                  let bookRange = Range(match.range(at: 1), in: text),
                  let chapterRange = Range(match.range(at: 2), in: text),
                  let verseRange = Range(match.range(at: 3), in: text) else {
                continue
            }

            let bookStr = String(text[bookRange]).trimmingCharacters(in: .whitespaces)
            let chapterStr = String(text[chapterRange])
            let verseStr = String(text[verseRange])

            var endVerse: Int? = nil
            if match.numberOfRanges >= 5, match.range(at: 4).location != NSNotFound,
               let endVerseRange = Range(match.range(at: 4), in: text) {
                endVerse = Int(String(text[endVerseRange]))
            }

            guard let chapter = Int(chapterStr),
                  let startVerse = Int(verseStr),
                  let bookId = resolveBookId(bookStr) else {
                continue
            }

            // Validate that the verse exists (helps filter false positives)
            let verseId = bookId * 1000000 + chapter * 1000 + startVerse
            let translationId = UserDatabase.shared.getSettings().readerTranslation
            let exists = (try? TranslationDatabase.shared.verseExists(translationId: translationId, ref: verseId)) ?? false

            if exists {
                let displayText = String(text[fullRange])
                references.append(ParsedVerseReference(
                    range: fullRange,
                    displayText: displayText,
                    bookId: bookId,
                    chapter: chapter,
                    startVerse: startVerse,
                    endVerse: endVerse
                ))
            }
        }

        return references
    }

    /// The books and verse counts the notes editor finds references by
    /// (`tiptap-editor/src/verse-references.js`), so it marks the ones this
    /// parser finds where a note is drawn: the same names and abbreviations,
    /// and each chapter's verses in the translation, for the same check that
    /// a verse exists.
    func editorCatalog(translationId: String) -> [String: Any] {
        var verses: [String: [Int]] = [:]
        for bookId in Set(bookNameToId.values) {
            let chapters = (try? TranslationDatabase.shared.getChapterCount(translationId: translationId, book: bookId)) ?? 0
            guard chapters > 0 else { continue }
            verses[String(bookId)] = (1...chapters).map {
                (try? TranslationDatabase.shared.getVerseCount(translationId: translationId, book: bookId, chapter: $0)) ?? 0
            }
        }
        return ["names": bookNameToId, "abbreviations": bookAbbrevToId, "verses": verses]
    }

    private func resolveBookId(_ bookStr: String) -> Int? {
        let normalized = bookStr.lowercased()

        // Try exact match first
        if let id = bookNameToId[normalized] {
            return id
        }

        // Try abbreviations
        if let id = bookAbbrevToId[normalized] {
            return id
        }

        // Try partial match (for things like "1 Jn" -> "1 John")
        for (name, id) in bookNameToId {
            if name.hasPrefix(normalized) {
                return id
            }
        }

        return nil
    }
}

// MARK: - Note Content Renderer (UIKit-based for performance)

/// Custom attribute key for note tap actions (avoids iOS URL resolution delay)
private let NoteTappableIndexKey = NSAttributedString.Key("noteTappableIndex")

/// Renders note content to NSAttributedString with tappable verse references and styled footnotes
@MainActor struct NoteContentRenderer {
    static let dictionaryKey = NSAttributedString.Key("noteDictionaryPlace")
    static let strongsKey = NSAttributedString.Key("noteStrongs")

    struct RenderResult {
        let attributedString: NSAttributedString
        let previewItems: [PreviewItem]
    }

    private static let cache = NSCache<NSString, Box>()
    private final class Box { let result: RenderResult; init(_ r: RenderResult) { result = r } }

    /// The note as the reader sees it, worked out once for each text, size
    /// and set of pictures here: the text view and the preview sheet read
    /// the same references.
    static func cached(_ content: String, fontSize: CGFloat, media: NotePictureMap = [:]) -> RenderResult {
        let pictures = media.cacheKey
        // The panel's typeface and spacing are part of what a note looks
        // like, so of what is cached for it.
        let text = TipTapPagePool.shared.toolText()
        let key = "\(fontSize)|\(text.typeface.rawValue)|\(text.lineSpacing)|\(pictures)|\(content)" as NSString
        if let hit = cache.object(forKey: key) { return hit.result }
        let result = render(content, fontSize: fontSize, media: media)
        cache.setObject(Box(result), forKey: key)
        return result
    }

    /// Render note content: its Markdown, then every verse it refers to as a
    /// tappable reference, whether written out ("John 3:16") or linked, and
    /// footnote markers as superscript.
    static func render(_ content: String, fontSize: CGFloat, media: NotePictureMap = [:]) -> RenderResult {
        // In the panel's typeface, at its line spacing, as the rest of it is.
        let toolText = TipTapPagePool.shared.toolText()
        let rendered = NoteMarkdown.render(
            content, fontSize: fontSize, serif: toolText.isSerif, lineSpacing: toolText.lineSpacing, media: media, linksTapped: true
        )
        let text = rendered.text
        let plain = text.string
        let whole = NSRange(location: 0, length: text.length)
        var linkRanges: [NSRange] = []
        text.enumerateAttribute(.link, in: whole) { value, range, _ in
            guard let url = value as? URL else { return }
            switch ModuleTextLink(url) {
            case .dictionaryPlace(let link):
                guard let place = DictionaryArticlePlace(link) else { return }
                text.addAttribute(dictionaryKey, value: place, range: range)
            case .strongs(let key):
                text.addAttribute(strongsKey, value: key, range: range)
                text.addAttribute(.foregroundColor, value: UIColor.lampOriginalLanguage, range: range)
            default: return
            }
            linkRanges.append(range)
        }
        text.removeAttribute(.link, range: whole)

        struct Tappable { let range: NSRange; let verseId: Int; let endVerseId: Int?; let displayText: String?; let shown: String }
        var tappables = rendered.verseLinks.map {
            Tappable(range: $0.range, verseId: $0.verseId, endVerseId: $0.endVerseId, displayText: nil,
                     shown: (plain as NSString).substring(with: $0.range))
        }
        for ref in VerseReferenceParser.shared.parse(plain) {
            let range = NSRange(ref.range, in: plain)
            guard !linkRanges.contains(where: { NSIntersectionRange($0, range).length > 0 }),
                  !tappables.contains(where: { NSIntersectionRange($0.range, range).length > 0 }) else { continue }
            tappables.append(Tappable(range: range, verseId: ref.verseId, endVerseId: ref.endVerseId,
                                      displayText: ref.displayText, shown: ref.displayText))
        }
        tappables.sort { $0.range.location < $1.range.location }

        // From the end, so a reference written out in its reading form leaves
        // the ranges before it where they were.
        for (index, tappable) in tappables.enumerated().reversed() {
            var range = tappable.range
            if let display = tappable.displayText {
                let attributes = text.attributes(at: range.location, effectiveRange: nil)
                text.replaceCharacters(in: range, with: NSAttributedString(string: display, attributes: attributes))
                range.length = (display as NSString).length
            }
            text.addAttribute(.foregroundColor, value: UIColor.lampLink, range: range)
            text.addAttribute(NoteTappableIndexKey, value: index, range: range)
        }
        let previewItems = tappables.enumerated().map { index, tappable in
            PreviewItem.verse(
                index: index,
                verseId: tappable.verseId,
                endVerseId: tappable.endVerseId,
                displayText: tappable.shown
            )
        }

        styleFootnotes(in: text, fontSize: fontSize)
        return RenderResult(attributedString: text, previewItems: previewItems)
    }

    /// Footnote markers [^n] as a superscript [n]
    private static func styleFootnotes(in result: NSMutableAttributedString, fontSize: CGFloat) {
        let text = result.string

        let pattern = "\\[\\^(\\d+)\\]"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        // Process in reverse to maintain range validity
        for match in matches.reversed() {
            guard match.numberOfRanges > 1 else { continue }

            let fullRange = match.range
            let numberRange = match.range(at: 1)
            let number = nsText.substring(with: numberRange)

            // Create styled footnote reference
            let styledRef = NSMutableAttributedString(string: "[\(number)]")
            let refRange = NSRange(location: 0, length: styledRef.length)
            styledRef.addAttribute(.font, value: UIFont.systemFont(ofSize: fontSize * 0.7), range: refRange)
            styledRef.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: refRange)
            styledRef.addAttribute(.baselineOffset, value: fontSize * 0.35, range: refRange)

            result.replaceCharacters(in: fullRange, with: styledRef)
        }
    }
}

/// Custom UITextView that uses tap gestures for note content
private class TappableNoteTextView: UITextView {
    var onTappableIndexTap: ((Int) -> Void)?
    var onDictionary: ((DictionaryArticlePlace) -> Void)?
    var onStrongs: ((String) -> Void)?
    var onPlainTap: ((CGPoint) -> Void)?

    // Use TextKit 1 for reliable character index calculation
    private let textKit1LayoutManager = NSLayoutManager()
    private let textKit1TextContainer = NSTextContainer()
    private let textKit1TextStorage = NSTextStorage()

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        textKit1TextStorage.addLayoutManager(textKit1LayoutManager)
        textKit1LayoutManager.addTextContainer(textKit1TextContainer)
        textKit1TextContainer.widthTracksTextView = true
        textKit1TextContainer.heightTracksTextView = false

        super.init(frame: frame, textContainer: textKit1TextContainer)

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tapGesture.cancelsTouchesInView = false
        addGestureRecognizer(tapGesture)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: self)
        let textContainerOffset = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
        let locationInTextContainer = CGPoint(
            x: location.x - textContainerOffset.x,
            y: location.y - textContainerOffset.y
        )

        let characterIndex = textKit1LayoutManager.characterIndex(
            tappedAt: locationInTextContainer,
            in: textKit1TextContainer
        )

        guard characterIndex < textKit1TextStorage.length else {
            onPlainTap?(location)
            return
        }

        let attributes = textKit1TextStorage.attributes(at: characterIndex, effectiveRange: nil)
        if let place = attributes[NoteContentRenderer.dictionaryKey] as? DictionaryArticlePlace {
            onDictionary?(place)
        } else if let key = attributes[NoteContentRenderer.strongsKey] as? String {
            onStrongs?(key)
        } else if let tappableIndex = attributes[NoteTappableIndexKey] as? Int {
            onTappableIndexTap?(tappableIndex)
        } else {
            onPlainTap?(location)
        }
    }

    override var attributedText: NSAttributedString! {
        didSet {
            textKit1TextStorage.setAttributedString(attributedText ?? NSAttributedString())
        }
    }
}

/// UIViewRepresentable for note content with caching
private struct NoteContentTextViewRepresentable: UIViewRepresentable {
    let content: String
    let fontSize: CGFloat
    let rendered: NoteContentRenderer.RenderResult
    let onDictionary: (DictionaryArticlePlace) -> Void
    let onStrongs: (String) -> Void
    /// Off where a tap means something to the view around it, as on a note
    /// section that opens in the editor when tapped.
    var interactive: Bool = true
    var onPlainTap: ((CGPoint) -> Void)? = nil
    let onTap: (Int) -> Void

    func makeUIView(context: Context) -> TappableNoteTextView {
        let textView = TappableNoteTextView()
        textView.isEditable = false
        textView.isSelectable = false
        textView.isUserInteractionEnabled = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.linkTextAttributes = [:]
        textView.dataDetectorTypes = []
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultHigh, for: .vertical)
        textView.layer.drawsAsynchronously = true
        return textView
    }

    func updateUIView(_ textView: TappableNoteTextView, context: Context) {
        textView.onTappableIndexTap = onTap
        textView.onDictionary = onDictionary
        textView.onStrongs = onStrongs
        textView.onPlainTap = onPlainTap
        textView.isUserInteractionEnabled = interactive

        // Only when the drawing changed: its text, its size, or a picture
        // that has since arrived.
        if context.coordinator.shown !== rendered.attributedString {
            context.coordinator.shown = rendered.attributedString
            context.coordinator.cachedSize = nil

            textView.attributedText = rendered.attributedString
            textView.invalidateIntrinsicContentSize()
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TappableNoteTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIView.layoutFittingExpandedSize.width

        if let cached = context.coordinator.cachedSize, abs(cached.width - width) < 1 {
            return cached
        }

        let containerWidth = width - uiView.textContainerInset.left - uiView.textContainerInset.right
        if uiView.textContainer.size.width != containerWidth {
            uiView.textContainer.size = CGSize(width: containerWidth, height: .greatestFiniteMagnitude)
        }

        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let result = CGSize(width: width, height: size.height)
        context.coordinator.cachedSize = result
        return result
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    class Coordinator {
        var shown: NSAttributedString?
        var cachedSize: CGSize?
    }
}

// MARK: - Interactive Note Content View

struct InteractiveNoteContentView: View {
    let content: String
    let fontSize: Int
    let translationId: String
    var onNavigateToVerse: ((Int) -> Void)?
    /// Off on a note section that opens in the editor when tapped.
    var interactive: Bool = true
    /// A tap anywhere but on a verse, with where it was in the text.
    var onPlainTap: ((CGPoint) -> Void)? = nil
    /// Where the note's pictures are on this device, by id.
    var media: NotePictureMap = [:]
    let onDictionary: (DictionaryArticlePlace) -> Void
    let onStrongs: (String) -> Void

    @State private var previewState: PreviewSheetState? = nil

    var body: some View {
        let rendered = NoteContentRenderer.cached(content, fontSize: CGFloat(fontSize), media: media)
        NoteContentTextViewRepresentable(
            content: content,
            fontSize: CGFloat(fontSize),
            rendered: rendered,
            onDictionary: onDictionary, onStrongs: onStrongs,
            interactive: interactive,
            onPlainTap: onPlainTap,
            onTap: { index in
                let items = rendered.previewItems
                if index < items.count {
                    previewState = PreviewSheetState(
                        currentItem: items[index],
                        allItems: items
                    )
                }
            }
        )
        .lampSheet(item: $previewState) { _ in
            PreviewSheet(
                state: $previewState,
                translationId: translationId,
                onNavigateToVerse: onNavigateToVerse
            )
        }
    }

    /// Count the number of verse references in this content
    var referenceCount: Int {
        NoteContentRenderer.cached(content, fontSize: CGFloat(fontSize), media: media).previewItems.count
    }
}

// Simple flow layout for comma-separated items
// Uses caching to avoid recalculating positions during height changes
struct FlowLayout: Layout {
    var spacing: CGFloat = 4
    var lineSpacing: CGFloat? = nil  // Vertical spacing between lines (defaults to spacing)

    // Cache structure to store layout calculations
    struct LayoutCache {
        var lastWidth: CGFloat = -1
        var lastSubviewCount: Int = -1
        var cachedSize: CGSize = .zero
        var cachedPositions: [CGPoint] = []
    }

    func makeCache(subviews: Subviews) -> LayoutCache {
        LayoutCache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout LayoutCache) -> CGSize {
        updateCacheIfNeeded(proposal: proposal, subviews: subviews, cache: &cache)
        return cache.cachedSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout LayoutCache) {
        updateCacheIfNeeded(proposal: proposal, subviews: subviews, cache: &cache)
        for (index, position) in cache.cachedPositions.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y), proposal: .unspecified)
        }
    }

    private func updateCacheIfNeeded(proposal: ProposedViewSize, subviews: Subviews, cache: inout LayoutCache) {
        let width = proposal.width ?? .infinity
        let subviewCount = subviews.count

        // Only recalculate if width or subview count changed
        if cache.lastWidth == width && cache.lastSubviewCount == subviewCount {
            return
        }

        let result = arrange(proposal: proposal, subviews: subviews)
        cache.lastWidth = width
        cache.lastSubviewCount = subviewCount
        cache.cachedSize = result.size
        cache.cachedPositions = result.positions
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, positions: [CGPoint]) {
        let maxWidth = proposal.width ?? .infinity
        let verticalSpacing = lineSpacing ?? spacing
        var positions: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth && x > 0 {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            totalHeight = y + rowHeight
        }

        return (CGSize(width: maxWidth, height: totalHeight), positions)
    }
}

// MARK: - Commentary Sheet Items

/// Sheet item for Strong's number from commentary
struct CommentaryStrongsSheetItem: Identifiable {
    let key: String
    var id: String { key }
}

/// Shared verse content view for displaying verse text in sheets/popovers
/// Used by TSKe, Cross References, Lexicon, and Search views
struct VerseSheetContent: View {
    let title: String
    let verseId: Int
    let endVerseId: Int?
    let translationId: String?  // GRDB translation ID
    var onNavigate: (() -> Void)? = nil

    // Optional context support (for search results)
    var contextAmount: SearchContextAmount? = nil

    // Optional highlighting support (for search results)
    var highlightQuery: String? = nil
    var highlightMode: SearchMode? = nil

    /// Whether Lamp names the passage, in the English scheme, as a
    /// commentary cites it, rather than in the translation's own numbering
    /// as a search hit does: then it shows where the reader would open it
    /// there (`ReaderPlaces`), so a note on a psalm's title shows the title
    /// or, where the translation keeps no row for it, the psalm's verse 1.
    var namedByLamp = false

    /// Set as the tool panel's text is, as every reference sheet is: its
    /// size, typeface and line spacing (owner, Nov 2026).
    private var toolText: LampToolText { .current }
    private var bodyFont: Font { toolText.font() }

    init(title: String, verseId: Int, endVerseId: Int? = nil, translationId: String?, onNavigate: (() -> Void)? = nil) {
        self.title = title
        self.verseId = verseId
        self.endVerseId = endVerseId
        self.translationId = translationId
        self.onNavigate = onNavigate
    }

    init(title: String, verseId: Int, endVerseId: Int? = nil, translationId: String?, onNavigate: (() -> Void)? = nil, contextAmount: SearchContextAmount?, highlightQuery: String?, highlightMode: SearchMode?, namedByLamp: Bool = false) {
        self.title = title
        self.verseId = verseId
        self.endVerseId = endVerseId
        self.translationId = translationId
        self.onNavigate = onNavigate
        self.contextAmount = contextAmount
        self.highlightQuery = highlightQuery
        self.highlightMode = highlightMode
        self.namedByLamp = namedByLamp
    }

    /// The passage as shown, built once its verses are read, and the
    /// translation's name: read off the main actor when the sheet shows a
    /// passage or its context changes, not with every render.
    @State private var passageText: AttributedString?
    @State private var translationName: String?

    private struct PassageKey: Equatable {
        let verseId: Int
        let endVerseId: Int?
        let translationId: String?
        let namedByLamp: Bool
        let contextAmount: SearchContextAmount?
        // The text is styled by these, so a change rebuilds it.
        let highlightQuery: String?
        let highlightMode: SearchMode?
    }

    private var passageKey: PassageKey {
        PassageKey(
            verseId: verseId, endVerseId: endVerseId, translationId: translationId, namedByLamp: namedByLamp,
            contextAmount: contextAmount, highlightQuery: highlightQuery, highlightMode: highlightMode
        )
    }

    private func loadPassage() async {
        let key = passageKey
        // A child of the view's task, so a new passage cancels the read.
        let (verses, name) = await Self.readPassage(key)
        // The key here is the one the read started with; the sheet may
        // have moved on to another passage since.
        guard !Task.isCancelled, key == passageKey else { return }
        passageText = versesText(verses)
        translationName = name
    }

    /// The passage's verses, with any context asked for, and the
    /// translation's name, read off the main actor. A passage Lamp names is
    /// read where the reader would open it in the translation.
    @concurrent nonisolated private static func readPassage(
        _ key: PassageKey
    ) async -> (verses: [(verse: TranslationVerse, isContext: Bool)], name: String?) {
        guard let translationId = key.translationId else { return ([], nil) }
        let name = (try? TranslationDatabase.shared.getTranslation(id: translationId))?.name
        if Task.isCancelled { return ([], name) }
        guard let place = ReaderPlaces.shown(
            key.verseId, through: key.endVerseId, in: translationId, namedByLamp: key.namedByLamp
        ) else {
            return ([], name)
        }
        if Task.isCancelled { return ([], name) }
        let verses = versesWithContext(
            verseId: place.start, endVerseId: place.end,
            translationId: translationId, contextAmount: key.contextAmount
        )
        return (verses, name)
    }

    /// Returns the primary (hit) verses without context
    private nonisolated static func primaryVerses(verseId: Int, endVerseId: Int?, translationId: String) -> [TranslationVerse] {
        let startId = verseId
        let endId = endVerseId ?? verseId
        return (try? TranslationDatabase.shared.getVerseRange(translationId: translationId, startRef: startId, endRef: endId)) ?? []
    }

    /// Returns verses with context if contextAmount is set
    private nonisolated static func versesWithContext(
        verseId: Int, endVerseId: Int?, translationId: String?, contextAmount: SearchContextAmount?
    ) -> [(verse: TranslationVerse, isContext: Bool)] {
        guard let translationId = translationId else { return [] }
        let primaryVerses = primaryVerses(verseId: verseId, endVerseId: endVerseId, translationId: translationId)

        // If no context requested, just return primary verses
        guard let contextAmount = contextAmount else {
            return primaryVerses.map { ($0, false) }
        }

        let (_, startChapter, book) = splitVerseId(verseId)
        let endId = endVerseId ?? verseId
        let (_, endChapter, _) = splitVerseId(endId)

        // Helper to check if a verse ref is within the primary range
        let isPrimary: (Int) -> Bool = { ref in ref >= verseId && ref <= endId }

        // For cross-chapter ranges, just return primary verses without context
        // (adding context to multi-chapter ranges gets complicated)
        if endChapter != startChapter {
            return primaryVerses.map { ($0, false) }
        }

        // Single chapter with verse-level context
        let chapterContent = (try? TranslationDatabase.shared.getChapter(translationId: translationId, book: book, chapter: startChapter)) ?? ChapterContent(verses: [], headings: [])
        let chapterVerses = chapterContent.verses

        guard let startIdx = chapterVerses.firstIndex(where: { $0.ref == verseId }) else {
            return primaryVerses.map { ($0, false) }
        }

        // Find the end index of the primary range
        let endIdx = chapterVerses.lastIndex(where: { isPrimary($0.ref) }) ?? startIdx

        let contextCount: Int
        switch contextAmount {
        case .oneVerse:
            contextCount = 1
        case .threeVerses:
            contextCount = 3
        case .chapter:
            return chapterVerses.map { ($0, !isPrimary($0.ref)) }
        }

        // Context window spans from before the start to after the end of the range
        let windowStart = max(0, startIdx - contextCount)
        let windowEnd = min(chapterVerses.count - 1, endIdx + contextCount)
        return Array(chapterVerses[windowStart...windowEnd]).map { ($0, !isPrimary($0.ref)) }
    }

    private func versesText(_ allVerses: [(verse: TranslationVerse, isContext: Bool)]) -> AttributedString {
        if allVerses.isEmpty {
            var notFound = AttributedString("Verse not found")
            notFound.foregroundColor = .secondary
            return notFound
        }

        var result = AttributedString()
        var currentChapter: Int? = nil

        for (index, item) in allVerses.enumerated() {
            let verse = item.verse
            let isContext = item.isContext

            // Add chapter heading when chapter changes (for multi-chapter ranges)
            if verse.chapter != currentChapter {
                if currentChapter != nil {
                    // Add line break before new chapter (not before first)
                    result.append(AttributedString("\n\n"))
                }
                currentChapter = verse.chapter

                // Only show chapter heading if there are multiple chapters
                let hasMultipleChapters = allVerses.contains { $0.verse.chapter != allVerses.first?.verse.chapter }
                if hasMultipleChapters {
                    var chapterHeading = AttributedString("Chapter \(verse.chapter)\n")
                    chapterHeading.font = toolText.font(weight: .semibold)
                    chapterHeading.foregroundColor = .primary
                    result.append(chapterHeading)
                }
            }

            // Add verse number as superscript
            var verseNum = AttributedString("\(verse.verse)")
            verseNum.font = toolText.font(size: max(11, toolText.size * 0.7))
            verseNum.foregroundColor = .secondary
            verseNum.baselineOffset = 4

            // Add verse text (with optional highlighting)
            let verseTextContent: AttributedString
            if !isContext, let query = highlightQuery, !query.isEmpty {
                if highlightMode == .strongs {
                    verseTextContent = highlightedStrongsAttributedText(verse.text, annotationsJson: verse.annotationsJson, strongsNum: query.uppercased())
                } else {
                    verseTextContent = highlightedTextAttributedString(verse.text, query: query)
                }
            } else {
                var text = AttributedString(" " + verse.text)
                text.font = bodyFont
                verseTextContent = text
            }

            // Apply muted style to context verses
            if isContext {
                var mutedNum = verseNum
                mutedNum.foregroundColor = .secondary.opacity(0.7)
                result.append(mutedNum)

                var mutedText = verseTextContent
                mutedText.foregroundColor = .secondary.opacity(0.8)
                result.append(mutedText)
            } else {
                result.append(verseNum)
                result.append(verseTextContent)
            }

            // Add space between verses (but not after the last one)
            if index < allVerses.count - 1 {
                result.append(AttributedString("  "))
            }
        }
        return result
    }

    private func highlightedTextAttributedString(_ text: String, query: String) -> AttributedString {
        var result = AttributedString(" ")
        let lowercaseText = text.lowercased()
        let lowercaseQuery = query.lowercased()

        guard lowercaseText.contains(lowercaseQuery) else {
            var plain = AttributedString(text)
            plain.font = bodyFont
            result.append(plain)
            return result
        }

        var currentIndex = text.startIndex
        while currentIndex < text.endIndex {
            if let range = text.range(of: query, options: .caseInsensitive, range: currentIndex..<text.endIndex) {
                if currentIndex < range.lowerBound {
                    var before = AttributedString(String(text[currentIndex..<range.lowerBound]))
                    before.font = bodyFont
                    result.append(before)
                }
                var highlight = AttributedString(String(text[range]))
                highlight.font = bodyFont.bold()
                highlight.backgroundColor = .lampFindMatch
                highlight.foregroundColor = .lampOnFindMatch
                result.append(highlight)
                currentIndex = range.upperBound
            } else {
                var remaining = AttributedString(String(text[currentIndex..<text.endIndex]))
                remaining.font = bodyFont
                result.append(remaining)
                break
            }
        }

        return result
    }

    func highlightedStrongsAttributedText(_ text: String, annotationsJson: String?, strongsNum: String) -> AttributedString {
        var result = AttributedString(" ")
        let marked = LampStrongsSearch.markedText(text, annotationsJSON: annotationsJson, key: strongsNum)
        let segments = SearchResultRow.markedSegments(marked)
        // A literal <mark> in the translation can look like search markup.
        // If parsing would lose text, keep the verse intact.
        if (text.contains("<mark>") || text.contains("</mark>")), segments.map(\.text).joined() != text {
            var plain = AttributedString(" " + text)
            plain.font = bodyFont
            return plain
        }
        for piece in segments where !piece.text.isEmpty {
            var part = AttributedString(piece.text)
            if piece.isMark {
                part.font = bodyFont.bold()
                part.backgroundColor = .lampFindMatch
                part.foregroundColor = .lampOnFindMatch
            } else {
                part.font = bodyFont
            }
            result.append(part)
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let passageText {
                Text(passageText)
                    .lineSpacing(toolText.lineSpacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }

            if let name = translationName {
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .task(id: passageKey) { await loadPassage() }
    }
}

// MARK: - Unified Preview Sheet System

/// A preview item that can represent verse references or other content types
struct PreviewItem: Equatable, Identifiable {
    let index: Int
    let type: ItemType

    var id: Int { index }

    enum ItemType: Equatable {
        case verse(verseId: Int, endVerseId: Int?, displayText: String, translationId: String?)
        case strongs(key: String, displayText: String)
    }

    var displayText: String {
        switch type {
        case .verse(_, _, let text, _): return text
        case .strongs(_, let text): return text
        }
    }

    /// Navigation title that formats short references (like "v1") into full references
    var navigationTitle: String {
        switch type {
        case .verse(let verseId, let endVerseId, let text, _):
            let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            // If display text is short and lacks uppercase letters (like "v1", "1-5"), format full reference
            if trimmed.count < 10 && !trimmed.contains(where: { $0.isLetter && $0.isUppercase }) {
                return PreviewItem.formatVerseRangeReference(verseId, endVerseId: endVerseId)
            }
            return trimmed
        case .strongs(_, let text):
            return text
        }
    }

    /// Format verse range reference (e.g., "Matt 1:1-5" or "Matt 1:1" or "Matt 1" for whole chapter)
    private static func formatVerseRangeReference(_ verseId: Int, endVerseId: Int?) -> String {
        let bookId = verseId / 1000000
        let chapter = (verseId % 1000000) / 1000
        let verse = verseId % 1000

        let bookName = canonicalBookName(bookId) ?? "?"

        if let ev = endVerseId {
            let endChapter = (ev % 1000000) / 1000
            let endVerse = ev % 1000

            // Handle cross-chapter ranges
            if endChapter != chapter {
                if verse == 1 && endVerse >= 900 {
                    return "\(bookName) \(chapter)-\(endChapter)"
                }
                return "\(bookName) \(chapter):\(verse)-\(endChapter):\(endVerse)"
            }

            // Same chapter - handle 999 sentinel for whole chapter
            if endVerse >= 900 {
                if verse == 1 {
                    return "\(bookName) \(chapter)"
                }
                return "\(bookName) \(chapter):\(verse)+"
            }

            if endVerse != verse {
                return "\(bookName) \(chapter):\(verse)-\(endVerse)"
            }
        }
        return "\(bookName) \(chapter):\(verse)"
    }

    var verseId: Int? {
        if case .verse(let id, _, _, _) = type { return id }
        return nil
    }

    var endVerseId: Int? {
        if case .verse(_, let end, _, _) = type { return end }
        return nil
    }

    var translationId: String? {
        if case .verse(_, _, _, let translation) = type { return translation }
        return nil
    }

    var strongsKey: String? {
        if case .strongs(let key, _) = type { return key }
        return nil
    }

    static func verse(index: Int, verseId: Int, endVerseId: Int? = nil, displayText: String, translationId: String? = nil) -> PreviewItem {
        PreviewItem(index: index, type: .verse(verseId: verseId, endVerseId: endVerseId, displayText: displayText, translationId: translationId))
    }

    static func strongs(index: Int, key: String, displayText: String) -> PreviewItem {
        PreviewItem(index: index, type: .strongs(key: key, displayText: displayText))
    }
}

/// Navigation state for preview sheets
struct PreviewSheetState: Equatable, Identifiable {
    let currentItem: PreviewItem
    let allItems: [PreviewItem]
    var totalCount: Int? = nil

    var id: String { "preview-sheet" }

    var currentIndex: Int {
        allItems.firstIndex(where: { $0.index == currentItem.index }) ?? 0
    }

    var displayCount: Int { totalCount ?? allItems.count }
    var canNavigatePrev: Bool { currentIndex > 0 }
    var canNavigateNext: Bool { currentIndex < allItems.count - 1 }

    func withPrev() -> PreviewSheetState? {
        guard canNavigatePrev else { return nil }
        return PreviewSheetState(currentItem: allItems[currentIndex - 1], allItems: allItems, totalCount: totalCount)
    }

    func withNext() -> PreviewSheetState? {
        guard canNavigateNext else { return nil }
        return PreviewSheetState(currentItem: allItems[currentIndex + 1], allItems: allItems, totalCount: totalCount)
    }
}

/// Shared sheet wrapper for previews with navigation support
/// Used by cross references, TSK, note references, commentary refs, etc.
struct PreviewSheet: View {
    @Binding var state: PreviewSheetState?
    let translationId: String?
    var onNavigateToVerse: ((Int) -> Void)?
    var onSearchStrongs: ((String) -> Void)?

    // Optional context/highlighting for search results
    var contextAmount: SearchContextAmount? = nil
    var highlightQuery: String? = nil
    var highlightMode: SearchMode? = nil
    /// How much of the passage around the verse to show, chosen in the sheet.
    var contextChoice: Binding<SearchContextAmount>? = nil
    /// Whether the host's references are Lamp's, in the English scheme, as a
    /// commentary's or a book's citations are. Then one naming no
    /// translation shows, and its arrow goes to, where `ReaderPlaces` opens
    /// it; one naming its translation is in that translation's numbering and
    /// opens as it is (core-56). Off for references already in a
    /// translation's numbering, as search hits are.
    var namedByLamp = false
    /// The translation the arrow opens the reader in, where the host knows
    /// it: the one the window's reader shows.
    var readerTranslationId: String? = nil
    /// The translation this window's reader shows, as the reader keeps it:
    /// where an arrow lands when the host doesn't say, as from a book or a
    /// writing, whose reader opens in it.
    @SceneStorage("readerTranslationId") private var sceneReaderTranslationId: String = ""

    private var item: PreviewItem? { state?.currentItem }

    /// Whether `item` is a passage Lamp names, to be mapped.
    private func isNamedByLamp(_ item: PreviewItem) -> Bool {
        Self.isNamedByLamp(item, hostNamesByLamp: namedByLamp)
    }

    /// Whether `item`, in a host whose references are Lamp's or not, is a
    /// passage in the English scheme: a verse naming no translation. One
    /// naming its translation is in that translation's numbering (core-56).
    static func isNamedByLamp(_ item: PreviewItem, hostNamesByLamp: Bool) -> Bool {
        hostNamesByLamp && item.verseId != nil && item.translationId == nil
    }

    /// The passage the arrow is for, in the translation it opens in.
    private struct DepartureKey: Equatable {
        let verseId: Int
        let endVerseId: Int?
        let translationId: String
    }

    /// Where the arrow opens the reader for a passage Lamp names, read for
    /// the key it was read for; a start of nil is nowhere, and hides it.
    @State private var departure: (key: DepartureKey, start: Int?)?

    private var departureKey: DepartureKey? {
        guard let item, isNamedByLamp(item), let verseId = item.verseId,
              let translation = Self.departureTranslation(
                  host: readerTranslationId, window: sceneReaderTranslationId, preview: translationId
              ) else { return nil }
        return DepartureKey(verseId: verseId, endVerseId: item.endVerseId, translationId: translation)
    }

    /// The translation the arrow's reader shows: the host's word for it,
    /// else the window's reader's, else the preview's own. Empty is unset.
    static func departureTranslation(host: String?, window: String, preview: String?) -> String? {
        [host, window, preview].lazy.compactMap { $0 }.first { !$0.isEmpty }
    }

    /// The verse the arrow opens the reader at: the item's own, or for a
    /// passage Lamp names, where it opens in the reader's translation once
    /// that is read. nil hides the arrow: unknown yet, or nowhere to go.
    private func departureStart(for item: PreviewItem) -> Int? {
        guard let verseId = item.verseId else { return nil }
        guard let key = departureKey else { return verseId }
        guard let departure, departure.key == key else { return nil }
        return departure.start
    }

    /// Reads where the arrow goes, off the main actor, as a child of the
    /// view's task, kept only for the passage it was read for.
    private func loadDeparture() async {
        guard let key = departureKey else { return }
        let start = await Self.readDeparture(key)
        guard !Task.isCancelled, key == departureKey else { return }
        departure = (key, start)
    }

    @concurrent nonisolated private static func readDeparture(_ key: DepartureKey) async -> Int? {
        ReaderPlaces.opens(key.verseId, through: key.endVerseId, in: key.translationId)?.start
    }

    var body: some View {
        NavigationStack {
            if let item = item {
                ScrollView {
                    switch item.type {
                    case .verse(let verseId, let endVerseId, _, let itemTranslationId):
                        VerseSheetContent(
                            title: item.displayText,
                            verseId: verseId,
                            endVerseId: endVerseId,
                            translationId: itemTranslationId ?? translationId,
                            onNavigate: nil,
                            contextAmount: contextChoice?.wrappedValue ?? contextAmount,
                            highlightQuery: highlightQuery,
                            highlightMode: highlightMode,
                            namedByLamp: isNamedByLamp(item)
                        )
                        .padding()
                    case .strongs(let key, _):
                        StrongsSheetContent(strongsKey: key)
                            .padding()
                    }
                }
                .id("\(item.index)")
                .navigationTitle(item.navigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            state = nil
                        } label: {
                            Image(systemName: "xmark")
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        if item.verseId != nil, onNavigateToVerse != nil {
                            if let start = departureStart(for: item) {
                                Button {
                                    state = nil
                                    onNavigateToVerse?(start)
                                } label: {
                                    Image(systemName: "arrow.up.right")
                                }
                                .accessibilityIdentifier("lamp.preview.read")
                            }
                        } else if let key = item.strongsKey, onSearchStrongs != nil {
                            Button {
                                state = nil
                                onSearchStrongs?(key)
                            } label: {
                                Image(systemName: "arrow.up.right")
                            }
                        }
                    }
                }
                .toolbar {
                    if let contextChoice, item.verseId != nil {
                        ToolbarItem(placement: .bottomBar) {
                            Picker("Context", selection: contextChoice) {
                                ForEach(SearchContextAmount.allCases, id: \.self) { amount in
                                    Text(amount.label).tag(amount)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                }
                .toolbar {
                    ToolbarItemGroup(placement: .bottomBar) {
                        if let currentState = state, currentState.allItems.count > 1 {
                            Button {
                                if let prev = currentState.withPrev() {
                                    state = prev
                                }
                            } label: {
                                Image(systemName: "chevron.left")
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!currentState.canNavigatePrev)

                            Spacer()

                            Text("\(currentState.currentIndex + 1) of \(currentState.displayCount)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                                .padding(.horizontal, 8)

                            Spacer()

                            Button {
                                if let next = currentState.withNext() {
                                    state = next
                                }
                            } label: {
                                Image(systemName: "chevron.right")
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!currentState.canNavigateNext)
                        }
                    }
                }
            }
        }
        .presentationDetents([.fraction(0.4), .medium, .large])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
        .task(id: departureKey) { await loadDeparture() }
    }
}

/// Simple Strongs content placeholder for PreviewSheet
private struct StrongsSheetContent: View {
    let strongsKey: String

    var body: some View {
        // This would show the Strongs entry - for now just placeholder
        // In practice, lexicon views have their own more complete implementation
        Text("Strongs: \(strongsKey)")
            .foregroundStyle(.secondary)
    }
}

// MARK: - Note Text Editor with Cursor Tracking

#Preview {
    ToolPanelView(
        verseSource: PhoneVerseSource(),
        highlightManager: HighlightManager(writes: .shared),
        book: 43,
        chapter: 3,
        currentVerse: 16,
        toolbarsHidden: .constant(false),
        toolbarsCollapsed: .constant(false),
        requestAddNoteForVerse: .constant(nil)
    )
}

/// The 66 books' names, read once from the bundle, which is read-only: the
/// panel's header and its references name a book with every render.
private let canonicalBookNames: [Int: String] = Dictionary(
    ((try? BundledModuleDatabase.shared.getAllBooks()) ?? []).map { ($0.id, $0.name) },
    uniquingKeysWith: { first, _ in first }
)

private func canonicalBookName(_ id: Int) -> String? {
    canonicalBookNames[id] ?? (try? BundledModuleDatabase.shared.getBook(id: id))?.name
}

extension View {
    /// Pins the tool panel's header to the top, as a bar its list scrolls
    /// under: on iOS 26 a safe-area bar, which fades what passes beneath it,
    /// as the reader's header does; before it, a plain inset, with no ground
    /// of its own (owner, Nov 2026).
    @ViewBuilder
    func toolPanelHeaderBar<Header: View>(@ViewBuilder _ header: () -> Header) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0, content: header)
        } else {
            safeAreaInset(edge: .top, spacing: 0, content: header)
        }
    }
}
