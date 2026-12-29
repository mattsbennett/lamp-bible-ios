//
//  TipTapEditorCoordinator.swift
//  Lamp Bible
//

import LampCore
import WebKit
import SwiftUI

/// Bridge between Swift/SwiftUI and the TipTap editor running in a WKWebView.
/// Handles JS→Swift messages and provides Swift→JS methods for the formatting toolbar.
class TipTapEditorCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {

    // MARK: - Properties

    weak var webView: WKWebView?
    /// The page has its editor, and is being given its text or has it.
    private var isReady = false
    /// Counts the pages loaded: an answer that comes once another has begun
    /// to load isn't the writing's.
    private var pageLoads = 0
    private var pendingContent: String?
    private var pendingMediaMap: [String: EditorPicture]?
    private var pendingMode: String?
    private var pendingViewMode: String?
    private var pendingTheme: Bool?
    private var pendingFontSize: CGFloat?
    private var pendingPresentPadding: CGFloat?
    private var pendingReadPadding: CGFloat?
    private var pageTop: CGFloat = 0
    private var pageBottom: CGFloat = 0
    /// The header padding the page last took, so a host update that measures
    /// the same header again costs no script.
    private var appliedReadPadding: Int?
    /// The view mode, theme and font size the page last took. The host sends
    /// all three on every SwiftUI update, and setting the mode again restyles
    /// the page and has the editor redraw, so a redraw of the screen around it
    /// (a sync's notification, a toolbar change) relaid the writing out.
    private var appliedViewMode: String?
    private var appliedTheme: Bool?
    private var appliedFontSize: Int?

    /// Called when editor content changes (debounced from JS), in the turn
    /// the page's report arrives: an answer the page gives after it finds
    /// the edit taken.
    var onContentChanged: ((String) -> Void)?

    /// Called when selection state changes (for toolbar button highlighting)
    var onSelectionChanged: ((_ bold: Bool, _ italic: Bool, _ heading: Int, _ blockquote: Bool, _ bulletList: Bool, _ orderedList: Bool, _ link: Bool, _ table: Bool) -> Void)?

    /// Called when an image is tapped
    var onImageTapped: ((String) -> Void)?

    /// Called when an audio block is tapped
    var onAudioBlockTapped: ((String) -> Void)?

    /// Called when editor focus changes
    var onFocusChanged: ((Bool) -> Void)?

    /// Called when a link is tapped in non-editable mode
    var onLinkTapped: ((String) -> Void)?

    /// Called when a footnote reference is tapped in non-editable mode
    var onFootnoteTapped: ((String) -> Void)?

    /// Called when editor is ready
    var onReady: (() -> Void)?

    /// A paragraph's ✓ was pressed: the document's Markdown with markers at
    /// the paragraph's edges, for the host to clear what of the review marks
    /// fall there (`LampWritingReview.markedRange`), and the page's own text
    /// as it reports edits, for a host whose copy is a moment behind.
    var onReviewClear: ((_ marked: String, _ pageText: String?) -> Void)?

    /// The page couldn't place the review marks it was sent: its text was a
    /// moment ahead of the host's. The host sends them again once it settles.
    var onReviewMarksRejected: (() -> Void)?
    /// The page drew every mark it could place, and couldn't place this
    /// many: drawing the same set again would split it the same way.
    var onReviewMarksPartlyDrawn: ((_ unshown: Int) -> Void)?
    /// The page drew every mark it was sent.
    var onReviewMarksDrawn: (() -> Void)?

    /// An undo or redo moved the page's text, perhaps back to words a
    /// change can be put back from: the host sends the marks again.
    var onReviewMarksStale: (() -> Void)?

    /// A change's Restore Original Wording was pressed: the change's id, as
    /// the host sent it with the marks, and the page's own text. The host
    /// works out the text with the old wording back and hands it to
    /// `restoreWording`.
    var onReviewRestore: ((_ changeID: String, _ pageText: String?) -> Void)?

    /// The review marks last sent: sent again with each document the page is
    /// given, which takes them off.
    private var reviewMarks: String?
    /// What each of those marked ranges would put back, in their order.
    private var reviewChanges: [LampWritingReview.Change?] = []
    /// The page is in Markdown editing, as last asked: only coming back from
    /// it rebuilds the rich-text document, and takes the marks off.
    private var inMarkdown = false

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "contentChanged":
            if let markdown = body["markdown"] as? String {
                onContentChanged?(markdown)
            }

        case "selectionChanged":
            let bold = body["bold"] as? Bool ?? false
            let italic = body["italic"] as? Bool ?? false
            let heading = body["heading"] as? Int ?? 0
            let blockquote = body["blockquote"] as? Bool ?? false
            let bulletList = body["bulletList"] as? Bool ?? false
            let orderedList = body["orderedList"] as? Bool ?? false
            let link = body["link"] as? Bool ?? false
            let table = body["table"] as? Bool ?? false
            onSelectionChanged?(bold, italic, heading, blockquote, bulletList, orderedList, link, table)

        case "imageTapped":
            if let mediaId = body["mediaId"] as? String {
                onImageTapped?(mediaId)
            }

        case "audioBlockTapped":
            if let mediaId = body["mediaId"] as? String {
                onAudioBlockTapped?(mediaId)
            }

        case "linkTapped":
            if let url = body["url"] as? String {
                onLinkTapped?(url)
            }

        case "footnoteTapped":
            if let id = body["id"] as? String {
                onFootnoteTapped?(id)
            }

        case "ready":
            isReady = true
            // A page that has just loaded holds none of what was sent before.
            appliedReadPadding = nil
            appliedViewMode = nil
            appliedTheme = nil
            appliedFontSize = nil
            inMarkdown = false
            // Apply any pending state
            if let map = pendingMediaMap {
                pendingMediaMap = nil
                setMediaMap(map)
            }
            if let content = pendingContent {
                pendingContent = nil
                load(content)
            }
            if let mode = pendingMode {
                pendingMode = nil
                if mode == "markdown" { switchToMarkdown() } else { switchToRichText() }
            }
            if let isDark = pendingTheme {
                pendingTheme = nil
                setTheme(isDark: isDark)
            }
            if let size = pendingFontSize {
                pendingFontSize = nil
                setFontSize(size)
            }
            if let viewMode = pendingViewMode {
                pendingViewMode = nil
                setMode(viewMode)
            }
            if let padding = pendingPresentPadding {
                pendingPresentPadding = nil
                setPresentPadding(bottom: padding)
            }
            setPageTop(pageTop)
            sendPageBottom()
            if let readPadding = pendingReadPadding {
                pendingReadPadding = nil
                setReadPadding(top: readPadding)
            }
            onReady?()

        case "reviewClear":
            if let markdown = body["markdown"] as? String {
                onReviewClear?(markdown, body["plain"] as? String)
            }

        case "reviewMarksStale":
            onReviewMarksStale?()

        case "reviewRestore":
            if let id = body["id"] as? String {
                onReviewRestore?(id, body["plain"] as? String)
            }

        case "focusChanged":
            if let focused = body["focused"] as? Bool {
                onFocusChanged?(focused)
            }

        default:
            print("[TipTapCoordinator] Unknown message type: \(type)")
        }
    }

    // MARK: - WKNavigationDelegate

    /// Called when WebView finishes loading (for reapplying header insets)
    var onPageLoaded: (() -> Void)?

    /// WebKit loads the page again when iOS has ended its process. It isn't
    /// ready until it's given its text: read before, it would say the
    /// writing is empty.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isReady = false
        pageLoads += 1
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Page loaded, editor JS will call ready when TipTap is initialized
        onPageLoaded?()
    }

    // MARK: - Swift → JS Methods

    private func evaluateJS(_ js: String, completion: ((Any?) -> Void)? = nil) {
        // Answered still, with nothing, so a caller waiting on it goes on.
        guard let webView = webView else {
            completion?(nil)
            return
        }
        webView.evaluateJavaScript(js) { result, error in
            if let error = error {
                print("[TipTapCoordinator] JS error: \(error.localizedDescription)")
            }
            completion?(result)
        }
    }

    /// Asks the page something about its document. Answered with nothing by a
    /// page that isn't ready, or has gone before it could answer.
    private func ask(_ js: String, completion: @escaping (Any?) -> Void) {
        guard isReady else { return completion(nil) }
        let page = pageLoads
        evaluateJS(js) { completion(self.pageLoads == page ? $0 : nil) }
    }

    /// Loads a document as the page's own, as opened: no undo goes back
    /// past it, and an edit of the last one not yet reported isn't.
    func load(_ markdown: String) {
        guard isReady else {
            pendingContent = markdown
            return
        }
        evaluateJS("window.editorAPI.load(\"\(markdown.jsEscaped())\")")
        // Marks for the text replaced: refused if they aren't this one's,
        // which has the host draw them for it.
        if reviewMarks != nil { sendReviewMarks() }
    }

    /// Loads `markdown` only if the page still holds one of `expected`,
    /// checked and loaded as one step in the page, so nothing typed between
    /// the check and the load is lost. Answers with the page's Markdown just
    /// after the load, read in the same step, or nil where it didn't load.
    func load(_ markdown: String, ifHolding expected: [String], completion: @escaping (String?) -> Void) {
        guard isReady else { return completion(nil) }
        let wanted = expected.map { "\"\($0.jsEscaped())\"" }.joined(separator: ",")
        evaluateJS("""
        (function () {
          const now = window.editorAPI.getContent();
          if (![\(wanted)].includes(now)) return null;
          window.editorAPI.load("\(markdown.jsEscaped())");
          return window.editorAPI.getContent();
        })()
        """) { [weak self] result in
            let loaded = result as? String
            if loaded != nil, let self, self.reviewMarks != nil { self.sendReviewMarks() }
            completion(loaded)
        }
    }

    /// Waits until every edit made on the page has been handed to
    /// `onContentChanged`. False where the page hasn't been told that editing
    /// is over: it can still hold an edit it hasn't reported, or take another.
    /// Told, it reports what it holds, and its answers come in order. False
    /// too from a page that has gone, whose place another is taking.
    func hasReportedItsEdits(within seconds: Double? = nil) async -> Bool {
        guard appliedViewMode != DevotionalViewMode.edit.rawValue else { return false }
        return await answers(within: seconds)
    }

    /// Whether the page has its text and answers, in `seconds` if given.
    func answers(within seconds: Double? = nil) async -> Bool {
        await Self.answer(within: seconds) { reply in ask("!!window.editorAPI") { reply($0 as? Bool == true) } } ?? false
    }

    /// What `ask` is told, or nil if nothing comes in `seconds`: a page too
    /// busy to answer may never do so.
    static func answer<Reply>(within seconds: Double?, _ ask: (@escaping (Reply) -> Void) -> Void) async -> Reply? {
        await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Reply?, Never>? = continuation
            func resume(_ reply: Reply?) {
                waiting?.resume(returning: reply)
                waiting = nil
            }
            ask { resume($0) }
            if let seconds { DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { resume(nil) } }
        }
    }

    // MARK: - Review marks

    /// The page can outlive an edit. Check the host's mode at delivery.
    func connectReviewActions(
        editing: @escaping () -> Bool,
        clear: @escaping (String, String?) -> Void,
        restore: @escaping (String, String?) -> Void
    ) {
        onReviewClear = { marked, text in
            guard editing() else { return }
            clear(marked, text)
        }
        onReviewRestore = { id, text in
            guard editing() else { return }
            restore(id, text)
        }
    }

    /// Shows the writing assistant's changes still to read: the document's
    /// Markdown with markers at each edge (`LampWritingReview.markedMarkdown`),
    /// or nil for none. Kept through typing by the page itself. `changes`
    /// says for each marked range, in order, what restoring it would put
    /// back, nil where nothing can be.
    func setReviewMarks(_ marked: String?, changes: [LampWritingReview.Change?] = []) {
        reviewMarks = marked
        reviewChanges = marked == nil ? [] : changes
        guard isReady else { return }
        sendReviewMarks()
    }

    private func sendReviewMarks() {
        let argument = reviewMarks.map { "\"\($0.jsEscaped())\"" } ?? "null"
        let changes = (try? JSONEncoder().encode(reviewChanges)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let sent = reviewMarks
        evaluateJS("window.editorAPI.setReviewMarks(\(argument), \(changes))") { [weak self] result in
            // About marks since replaced (another writing opened, or a
            // newer set sent): nothing to say about the ones held now.
            guard let self, self.reviewMarks == sent else { return }
            // A page that placed some of the set answers how many it
            // couldn't (none placed, though its text is this one: drawn 0);
            // true is all of it; false, a page holding another text.
            if let partial = result as? [String: Any], let unshown = (partial["unshown"] as? NSNumber)?.intValue {
                self.onReviewMarksPartlyDrawn?(unshown)
            } else if (result as? Bool) == false {
                self.onReviewMarksRejected?()
            } else if (result as? Bool) == true {
                self.onReviewMarksDrawn?()
            }
        }
    }

    /// Takes in the text a restore worked out, as one edit the page makes
    /// and can undo, if the page still holds `expected`. Answers with the
    /// page's Markdown afterwards, or nil where nothing was changed.
    func restoreWording(_ markdown: String, expecting expected: String, completion: @escaping (String?) -> Void) {
        guard isReady else { return completion(nil) }
        evaluateJS("window.editorAPI.restoreWording(\"\(markdown.jsEscaped())\", \"\(expected.jsEscaped())\")") { result in
            completion(result as? String)
        }
    }

    /// Selects the next change still to read after the caret, or the one
    /// before, and brings it into view.
    func goToReviewMark(forward: Bool) {
        guard isReady else { return }
        evaluateJS("window.editorAPI.goToReviewMark(\(forward))")
    }

    /// Brings the caret back into view when the page has been shortened
    /// under it, as by the keyboard's rising in the tool panel, where the
    /// page ran on under the keyboard before. Centred in what can be seen,
    /// as the page's own reveal does; nothing moves while the caret is in
    /// sight. The selection's moving end is the caret. Looked at again each
    /// time the page resizes for a moment after, and as that ends: it
    /// shrinks with the keyboard's rise, and is still the taller page at
    /// first.
    func revealCaret() {
        guard isReady else { return }
        evaluateJS("""
        (function () {
          function reveal() {
            var s = window.getSelection();
            if (!s || !s.rangeCount || !s.focusNode) return;
            var r;
            try {
              var caret = document.createRange();
              caret.setStart(s.focusNode, s.focusOffset);
              caret.collapse(true);
              r = caret.getBoundingClientRect();
            } catch (e) { return; }
            if (!r || (r.top === 0 && r.bottom === 0)) {
              var n = s.focusNode;
              if (n.nodeType === 3) n = n.parentElement;
              if (!n) return;
              r = n.getBoundingClientRect();
            }
            var v = window.visualViewport;
            var top = v ? v.offsetTop : 0;
            var h = v ? Math.min(window.innerHeight - top, v.height) : window.innerHeight;
            if (r.bottom > top + h - 12 || r.top < top + 12) {
              window.scrollBy(0, (r.top + r.bottom) / 2 - (top + h / 2));
            }
          }
          reveal();
          window.addEventListener('resize', reveal);
          // Again when the resizing is over, and once more after: WebKit's
          // own reveal, its sums made while the page still ran under the
          // keyboard, can scroll the caret off the top up to a second in.
          setTimeout(reveal, 1000);
          setTimeout(function () { window.removeEventListener('resize', reveal); reveal(); }, 1600);
        })()
        """)
    }

    /// The selection as the document's Markdown with markers at its edges,
    /// for clearing what of the marks it covers, with the page's own text;
    /// nil outside the visual editor. A page built before it sent its text
    /// answers with the Markdown alone.
    func reviewMarkdownForSelection(completion: @escaping (_ marked: String?, _ pageText: String?) -> Void) {
        guard isReady else { return completion(nil, nil) }
        evaluateJS("window.editorAPI.reviewMarkdownForSelection()") { result in
            if let page = result as? [String: Any] {
                completion(page["markdown"] as? String, page["plain"] as? String)
            } else {
                completion(result as? String, nil)
            }
        }
    }

    /// The changes the selection stands in, by the ids the host sent them
    /// with, and whether it touches a passage sent with none; with the
    /// selection's marked Markdown and the page's text, as
    /// `reviewMarkdownForSelection` gives them. Nil outside the visual editor.
    func reviewChangesForSelection(
        completion: @escaping (
            _ ids: String, _ unnamed: Bool, _ caret: Bool, _ marked: String?, _ pageText: String?
        ) -> Void
    ) {
        guard isReady else { return completion("", false, true, nil, nil) }
        evaluateJS("window.editorAPI.reviewChangesForSelection()") { result in
            guard let page = result as? [String: Any] else { return completion("", false, true, nil, nil) }
            completion(
                page["ids"] as? String ?? "", page["unnamed"] as? Bool ?? false, page["caret"] as? Bool ?? true,
                page["markdown"] as? String, page["plain"] as? String
            )
        }
    }

    /// The document as it stands, including what the editor has not yet
    /// reported as an edit. Nil when the page could not answer, which is not
    /// an empty document.
    func getContent(completion: @escaping (String?) -> Void) {
        ask("window.editorAPI.getContent()") { completion($0 as? String) }
    }

    // MARK: - Formatting

    func applyStyle(_ style: TipTapTextStyle) {
        guard isReady else { return }
        switch style {
        case .paragraph:
            evaluateJS("window.editorAPI.setParagraph()")
        case .heading1:
            evaluateJS("window.editorAPI.setHeading(1)")
        case .heading2:
            evaluateJS("window.editorAPI.setHeading(2)")
        case .heading3:
            evaluateJS("window.editorAPI.setHeading(3)")
        case .bold:
            evaluateJS("window.editorAPI.toggleBold()")
        case .italic:
            evaluateJS("window.editorAPI.toggleItalic()")
        case .underline:
            evaluateJS("window.editorAPI.toggleUnderline()")
        case .strikethrough:
            evaluateJS("window.editorAPI.toggleStrike()")
        case .quote:
            evaluateJS("window.editorAPI.toggleBlockquote()")
        case .bullet:
            evaluateJS("window.editorAPI.toggleBulletList()")
        case .numberedList:
            evaluateJS("window.editorAPI.toggleOrderedList()")
        case .indent:
            evaluateJS("window.editorAPI.indent()")
        case .outdent:
            evaluateJS("window.editorAPI.outdent()")
        }
    }

    func insertLink(url: String) {
        guard isReady else { return }
        let escaped = url.jsEscaped()
        evaluateJS("window.editorAPI.insertLink(\"\(escaped)\")")
    }

    func removeLink() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.removeLink()")
    }

    /// Runs an insert, and says whether the page took it. One that's loading
    /// takes none, and one that went before it could answer has lost it.
    private func insert(_ js: String, placed: @escaping (Bool) -> Void) {
        ask("(function () { \(js); return true; })()") { placed($0 as? Bool == true) }
    }

    /// Labels a new footnote with the first number that's neither `taken`
    /// nor one the page shows. The page numbers footnotes as it loads them,
    /// whatever their labels, and writes a note under a number it showed back
    /// as that footnote's, even once the footnote is gone.
    func insertFootnote(_ content: String, avoiding taken: Set<Int>, placed: @escaping (Bool) -> Void = { _ in }) {
        insert("""
        (function () {
          const taken = new Set("\(taken.map(String.init).joined(separator: ","))".split(","));
          document.querySelectorAll(".footnote-ref").forEach(function (marker) {
            taken.add(marker.dataset.number).add(marker.dataset.id);
          });
          document.querySelectorAll(".footnote-definition").forEach(function (block) {
            for (const pair of ((block.dataset.labels || "") + "," + (block.dataset.sources || "")).split(",")) {
              taken.add(pair.split(":")[0]);
            }
            for (const shown of block.textContent.matchAll(/\\[(\\d+)\\]/g)) taken.add(shown[1]);
          });
          let number = 1;
          while (taken.has(String(number))) number++;
          window.editorAPI.insertFootnote(String(number), "\(content.jsEscaped())");
        })()
        """, placed: placed)
    }

    func insertScriptureQuote(citation: String, quotation: String, placed: @escaping (Bool) -> Void = { _ in }) {
        let escapedCitation = citation.jsEscaped()
        let escapedQuotation = quotation.jsEscaped()
        insert("window.editorAPI.insertScriptureQuote(\"\(escapedCitation)\", \"\(escapedQuotation)\")", placed: placed)
    }

    private var pictures: WritingPictures? {
        webView?.configuration.urlSchemeHandler(forURLScheme: WritingPictures.scheme) as? WritingPictures
    }

    func insertImage(
        mediaId: String, caption: String, picture: EditorPicture?, placed: @escaping (Bool) -> Void = { _ in }
    ) {
        let escapedId = mediaId.jsEscaped()
        let escapedCaption = caption.jsEscaped()
        let escapedURL = picture.flatMap { pictures?.address($0) } ?? ""
        insert("window.editorAPI.insertImage(\"\(escapedId)\", \"\(escapedCaption)\", \"\(escapedURL)\")", placed: placed)
    }

    func insertAudioBlock(mediaId: String, caption: String, placed: @escaping (Bool) -> Void = { _ in }) {
        let escapedId = mediaId.jsEscaped()
        let escapedCaption = caption.jsEscaped()
        insert("window.editorAPI.insertAudioBlock(\"\(escapedId)\", \"\(escapedCaption)\")", placed: placed)
    }

    func insertHorizontalRule() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.insertHorizontalRule()")
    }

    func insertTable(rows: Int, cols: Int, withHeaderRow: Bool = true) {
        guard isReady else { return }
        evaluateJS("window.editorAPI.insertTable(\(rows), \(cols), \(withHeaderRow))")
    }

    func addRowAfter() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.addRowAfter()")
    }

    func addColumnAfter() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.addColumnAfter()")
    }

    func deleteRow() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.deleteRow()")
    }

    func deleteColumn() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.deleteColumn()")
    }

    func deleteTable() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.deleteTable()")
    }

    // MARK: - View Mode

    func setMode(_ mode: String) {
        guard isReady else {
            pendingViewMode = mode
            return
        }
        guard appliedViewMode != mode else { return }
        appliedViewMode = mode
        let escaped = mode.jsEscaped()
        evaluateJS("window.editorAPI.setMode(\"\(escaped)\")")
    }

    func scrollToFootnote(_ id: String) {
        guard isReady else { return }
        let escaped = id.jsEscaped()
        evaluateJS("window.editorAPI.scrollToFootnote(\"\(escaped)\")")
    }

    func setPresentPadding(bottom: CGFloat) {
        guard isReady else {
            pendingPresentPadding = bottom
            return
        }
        evaluateJS("window.editorAPI.setPresentPadding(\(Int(bottom)))")
    }

    /// The bar's height, for what has no heading of its own to push it down:
    /// Markdown and presenting.
    func setPageTop(_ top: CGFloat) {
        pageTop = top
        guard isReady else { return }
        evaluateJS("document.documentElement.style.setProperty(\"--page-top\", \"\(Int(top))px\")")
    }

    /// What the host's own bar covers of the page's foot, which its text
    /// ends clear of while reading and writing.
    func setPageBottom(_ bottom: CGFloat) {
        guard pageBottom != bottom else { return }
        pageBottom = bottom
        if isReady { sendPageBottom() }
    }

    private func sendPageBottom() {
        evaluateJS("document.documentElement.style.setProperty(\"--page-bottom\", \"\(Int(pageBottom.rounded(.up)))px\")")
    }

    func setReadPadding(top: CGFloat) {
        guard isReady else {
            pendingReadPadding = top
            return
        }
        guard appliedReadPadding != Int(top) else { return }
        appliedReadPadding = Int(top)
        // The same header tops the page while writing, over the editor's
        // own top padding (editor.css, body.mode-edit).
        evaluateJS("document.documentElement.style.setProperty(\"--read-top-padding\", \"\(Int(top))px\"); document.documentElement.style.setProperty(\"--edit-top-padding\", \"\(Int(top))px\")")
    }

    // MARK: - Mode Switching

    func switchToRichText() {
        guard isReady else {
            pendingMode = "richtext"
            return
        }
        // Already rich text: the page would do nothing with it.
        guard inMarkdown else { return }
        let rebuilt = inMarkdown
        inMarkdown = false
        evaluateJS("window.editorAPI.switchToRichText()")
        // Back from Markdown, the page's document is made again without the
        // marks; refused if the text moved, which has the host redraw them.
        if rebuilt, reviewMarks != nil { sendReviewMarks() }
    }

    func switchToMarkdown() {
        guard isReady else {
            pendingMode = "markdown"
            return
        }
        inMarkdown = true
        evaluateJS("window.editorAPI.switchToMarkdown()")
    }

    // MARK: - Appearance

    func setTheme(isDark: Bool) {
        guard isReady else {
            pendingTheme = isDark
            return
        }
        guard appliedTheme != isDark else { return }
        appliedTheme = isDark
        evaluateJS("window.editorAPI.setTheme(\(isDark))")
    }

    func setFontSize(_ size: CGFloat) {
        guard isReady else {
            pendingFontSize = size
            return
        }
        guard appliedFontSize != Int(size) else { return }
        appliedFontSize = Int(size)
        evaluateJS("window.editorAPI.setFontSize(\(Int(size)))")
    }

    func setMediaMap(_ map: [String: EditorPicture]) {
        guard isReady else {
            pendingMediaMap = map
            return
        }
        guard let pictures else { return }
        let addresses = pictures.register { map.mapValues($0) }
        if let data = try? JSONSerialization.data(withJSONObject: addresses),
           let json = String(data: data, encoding: .utf8) {
            evaluateJS("window.editorAPI.setMediaMap(\(json))")
        }
    }

    // MARK: - Focus

    func focus() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.focus()")
    }

    func blur() {
        guard isReady else { return }
        evaluateJS("window.editorAPI.blur()")
    }

    func resignFirstResponder() {
        blur()
    }

    func getSelectedText(completion: @escaping (String) -> Void) {
        // Save selection before returning, so it can be restored after sheet dismissal
        evaluateJS("window.editorAPI.saveSelection(); window.editorAPI.getSelectedText()") { result in
            completion(result as? String ?? "")
        }
    }

    /// The words chosen on the page, in any mode. Reading, the editor isn't
    /// editable and its own selection doesn't follow what is highlighted, so
    /// this asks the page.
    func getChosenWords(completion: @escaping (String) -> Void) {
        evaluateJS("(window.getSelection && window.getSelection().toString()) || window.editorAPI.getSelectedText() || ''") { result in
            completion(result as? String ?? "")
        }
    }
}

// MARK: - Text Style Enum

enum TipTapTextStyle {
    case paragraph, heading1, heading2, heading3
    case bold, italic, underline, strikethrough
    case quote, bullet, numberedList
    case indent, outdent
}

// MARK: - String Extension for JS Escaping

private extension String {
    func jsEscaped() -> String {
        self
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}
