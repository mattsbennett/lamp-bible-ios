//
//  TipTapPage.swift
//  Lamp Bible
//

import Combine
import ObjectiveC
import SwiftUI
import UIKit
import WebKit

/// A TipTap editor loaded once and handed from document to document with
/// `editorAPI.load`. Making a web view costs far more than the editor in it
/// (a few hundred milliseconds cold, tens of megabytes), and handing one to
/// the next document costs about a millisecond, so the app keeps one warm
/// for each kind of editor and reuses it.
@MainActor
final class TipTapPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIScrollViewDelegate {
    enum Kind {
        /// Sized to its text among other views, a note typed as plain text.
        case note
    }

    private let pictures = WritingPictures()
    let kind: Kind
    let webView: WKWebView
    private(set) var isReady = false
    private(set) var isDead = false
    /// Whether Apple's Writing Tools were offered when the page was made,
    /// as the AI features stood: a web view's is fixed then.
    let offersWritingTools: Bool
    private var queued: [(js: String, done: ((Any?) -> Void)?)] = []

    /// Names the document loaded last. Every message about it carries this,
    /// so one the previous document sent just before the page changed hands
    /// is dropped rather than read as the new document's.
    private var token = ""
    /// What the host called the document loaded last, so a host given the
    /// page back for the same document can carry on without reloading it.
    private(set) var documentKey: String?
    /// The document's text as the last editor on this page handed it back.
    fileprivate var textHandedBack: String?
    private var loaded = LoadedText(markdown: "", key: nil)

    /// A document as it was handed to the editor, and as the editor writes it
    /// back untouched. The two differ when another app wrote the Markdown
    /// another way, a list marked with stars, say, and the difference is
    /// nobody's edit.
    private final class LoadedText {
        let markdown: String
        let key: String?
        var writtenBack: String?
        /// The section was deleted: nothing the editor still says of it counts.
        var isDiscarded = false

        init(markdown: String, key: String?) {
            self.markdown = markdown
            self.key = key
        }

        /// The document's Markdown, for what the editor wrote: its own as
        /// loaded while it stands untouched, or an edit to it is undone.
        func text(for written: String) -> String? {
            if isDiscarded { return nil }
            return written == writtenBack ? markdown : written
        }
    }

    /// Messages about the current document, by type, for whoever holds it.
    var onMessage: ((String, [String: Any]) -> Void)?

    /// Requests for the document's text the page has yet to answer.
    private var awaiting: [UUID: (String?) -> Void] = [:]

    /// The translation whose verses the editor marks references by.
    private var verseCatalogTranslation: String?

    /// The formatting bar shown on the keyboard while a note is typed, and
    /// whether it could be put there (`NoteKeyboardBar`).
    private var keyboardBar: UIHostingController<AnyView>?
    private(set) var hasKeyboardBar = false

    init(kind: Kind) {
        self.kind = kind
        let configuration = WKWebViewConfiguration()
        let controller = WKUserContentController()
        configuration.userContentController = controller
        configuration.setURLSchemeHandler(pictures, forURLScheme: WritingPictures.scheme)
        offersWritingTools = AIFeatures.shared.isEnabled
        configuration.writingToolsBehavior = offersWritingTools ? .default : .none
        webView = EditorWebView(frame: .zero, configuration: configuration)
        super.init()
        controller.add(WeakMessageHandler(self), name: "tiptapBridge")

        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.allowsLinkPreview = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // A note is as tall as its text; the list around it scrolls.
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.delegate = self

        // Made with the page, so the note that takes it finds the bar there,
        // however soon after the page is ready that is.
        let bar = UIHostingController(rootView: AnyView(EmptyView()))
        bar.view.backgroundColor = .clear
        let holder = BarHolder(frame: CGRect(x: 0, y: 0, width: 0, height: NoteKeyboardBar.height), inputViewStyle: .keyboard)
        bar.view.frame = holder.bounds
        bar.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        holder.addSubview(bar.view)
        keyboardBar = bar
        hasKeyboardBar = NoteKeyboardBar.install(holder, in: webView)

        guard let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "TipTapEditor") else {
            print("[TipTapPage] TipTapEditor/index.html is not in the bundle")
            isDead = true
            return
        }
        // Both Documents and the claimed library stay outside the page's
        // read scope. Only the current note's registered pictures are served.
        webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    func useMedia(_ media: NotePictureMap) {
        let json = pictures.register { media.editorJSON(address: $0) }
        run("window.editorAPI.setMediaMap(\(json))")
    }

    // MARK: Driving the page

    /// Runs once the editor is ready, in the order asked.
    func run(_ js: String, then done: ((Any?) -> Void)? = nil) {
        guard isReady else {
            queued.append((js, done))
            return
        }
        webView.evaluateJavaScript(js) { result, error in
            if let error { print("[TipTapPage] \(error.localizedDescription) running \(js.prefix(60))") }
            done?(result)
        }
    }

    /// The document here is no longer the one its host knows by that key:
    /// the host's text was read again from storage. The next host loads its
    /// own text instead of taking this page's as its newest edit.
    func forgetDocument() {
        documentKey = nil
    }

    /// Forgets the document if it is the deleted section's, along with any
    /// text of it an editor closing now has yet to hand back.
    func discardDocument(_ key: String) {
        guard loaded.key == key else { return }
        loaded.isDiscarded = true
        documentKey = nil
    }

    /// Hands the page to another document. `then` runs once it is in place.
    func load(_ markdown: String, key: String?, then done: (() -> Void)? = nil) {
        token = UUID().uuidString
        documentKey = key
        let loaded = LoadedText(markdown: markdown, key: key)
        self.loaded = loaded
        // Loaded and read back in one step, before anything can be typed.
        run("""
            window.editorAPI.load(\(Self.literal(markdown)), \(Self.literal(token)));
            window.editorAPI.getContent()
            """) { written in
            loaded.writtenBack = written as? String
            done?()
        }
    }

    /// Marks verse references as the app finds them where it draws a note,
    /// by the books and verses of the reader's translation.
    func useVerseCatalog(translationId: String) {
        guard verseCatalogTranslation != translationId else { return }
        verseCatalogTranslation = translationId
        Task { @MainActor in
            guard let json = await TipTapPagePool.shared.verseCatalog(translationId),
                  verseCatalogTranslation == translationId else { return }
            run("window.editorAPI.setVerseCatalog(\(json))")
        }
    }

    /// Points the keyboard's formatting bar at the note open now.
    func showKeyboardBar(for handle: NoteEditorHandle) {
        keyboardBar?.rootView = AnyView(
            NoteFormattingBar(handle: handle, onFootnote: { [weak handle] in handle?.onFootnote?() })
                .padding(.horizontal, 8)
        )
    }

    /// The document as it stands, including what the editor has not yet
    /// reported as an edit. Always answered, and once: with nothing where the
    /// page never opened to type in, or its process ends first.
    func content(_ done: @escaping (String?) -> Void) {
        guard isReady, !isDead else { return done(nil) }
        let loaded = loaded
        let request = UUID()
        awaiting[request] = done
        run("window.editorAPI.getContent()") { [self] in
            awaiting.removeValue(forKey: request)?(($0 as? String).flatMap(loaded.text))
        }
    }

    /// How tall the text is as it is laid out now.
    func height(_ done: @escaping (CGFloat) -> Void) {
        run("""
            Math.ceil(document.getElementById('tiptap-editor').getBoundingClientRect().bottom + window.scrollY)
            """) { if let height = $0 as? Double { done(CGFloat(height)) } }
    }

    /// The document's Markdown, from what the editor reported of an edit.
    func text(reported written: String) -> String? { loaded.text(for: written) }

    static func literal(_ string: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [string])) ?? Data("[\"\"]".utf8)
        return String(decoding: data, as: UTF8.self).dropFirst().dropLast().description
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "ready" {
            becomeReady()
            return
        }
        guard (body["token"] as? String) == token else { return }
        onMessage?(type, body)
    }

    private func becomeReady() {
        guard !isReady else { return }
        isReady = true
        switch kind {
        case .note:
            webView.evaluateJavaScript("""
                window.editorAPI.setReportsHeight(true);
                window.editorAPI.setLineBreaks(true);
                window.editorAPI.setPlaceholder('Add your notes...');
                window.editorAPI.setBackgroundColor('transparent');
                """)
        }
        let waiting = queued
        queued = []
        for (js, done) in waiting { run(js, then: done) }
    }

    // MARK: UIScrollViewDelegate

    /// The page is as tall as its text and never scrolls: WebKit and the
    /// editor both scroll it to bring the caret into view, which while the
    /// page is shorter than the text, just after it is given more, slides the
    /// text up out of sight. The list around it brings the caret into view.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView.contentOffset != .zero { scrollView.contentOffset = .zero }
    }

    // MARK: WKNavigationDelegate

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isDead = true
        let unanswered = awaiting
        awaiting = [:]
        for done in unanswered.values { done(nil) }
        onMessage?("terminated", [:])
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // The page is the editor and nothing else: a link is the host's to open.
        decisionHandler(navigationAction.navigationType == .other ? .allow : .cancel)
    }
}

/// Holds the page weakly: a content controller keeps its handlers alive, and
/// the page keeps the controller.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

/// WebKit raises the keyboard only for a focus it saw the person ask for, a
/// tap in the page itself. A note section is tapped in its native drawing and
/// only then opens in the editor, so the editor's focus would arrive with no
/// keyboard, and the person would have to tap again. For a focus the app
/// asks for in the moment after such a tap, WebKit is told the person is
/// interacting, which they are.
///
/// This replaces a private WebKit method, as Capacitor and Ionic apps do.
/// If an iOS release renames it, nothing is replaced and a second tap raises
/// the keyboard as before (`NoteEditorKeyboardTests` notices).
@MainActor
enum TipTapKeyboard {
    private static let selector = sel_getUid(
        "_elementDidFocus:userIsInteracting:blurPreviousNode:activityStateChanges:userObject:"
    )
    private static var allowedUntil = Date.distantPast
    private static var installed = false

    /// Whether this iOS has the method, so a focus can raise the keyboard.
    static var isAvailable: Bool {
        NSClassFromString("WKContentView").flatMap { class_getInstanceMethod($0, selector) } != nil
    }

    /// The next focus the app asks for, within a second, raises the keyboard.
    static func allowFocus() {
        install()
        allowedUntil = Date().addingTimeInterval(1)
    }

    private static func takeAllowance() -> Bool {
        guard Date() < allowedUntil else { return false }
        allowedUntil = .distantPast
        return true
    }

    private static func install() {
        guard !installed else { return }
        installed = true
        guard let cls = NSClassFromString("WKContentView"),
              let method = class_getInstanceMethod(cls, selector) else { return }
        // (self, _cmd, const FocusedElementInformation&, BOOL userIsInteracting,
        //  BOOL blurPreviousNode, OptionSet<ActivityState> (16 bits), id userObject)
        typealias Focus = @convention(c) (AnyObject, Selector, UnsafeRawPointer?, Bool, Bool, UInt16, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Focus.self)
        let selector = selector
        let replacement: @convention(block) (AnyObject, UnsafeRawPointer?, Bool, Bool, UInt16, AnyObject?) -> Void = {
            view, information, userIsInteracting, blurPrevious, changes, userObject in
            let allowed = MainActor.assumeIsolated { takeAllowance() }
            original(view, selector, information, userIsInteracting || allowed, blurPrevious, changes, userObject)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}

/// The note editor's formatting, on the keyboard while a note is typed, in
/// place of WebKit's bar for stepping between form fields, which a note has
/// none of. Given to the note page's own content view only, as a subclass of
/// that one view that answers `inputAccessoryView`: every other web view
/// keeps WebKit's bar. If the content view is not where WebKit keeps it, or
/// not a plain WebKit class, nothing is changed and the bar shows in the note.
/// It shows there too while no keyboard is docked on the screen (`NoteKeyboard`).
@MainActor
enum NoteKeyboardBar {
    static let height: CGFloat = 46
    private static let subclassName = "LampNoteEditorContentView"
    private static var subclass: AnyClass?

    static func install(_ bar: UIView, in webView: WKWebView) -> Bool {
        guard let content = webView.scrollView.subviews.first(where: {
            let name = NSStringFromClass(type(of: $0))
            return name == "WKContentView" || name == subclassName
        }) else { return false }
        objc_setAssociatedObject(content, &noteKeyboardBarKey, bar, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        NoteKeyboard.shared.texts.add(content)
        if NSStringFromClass(type(of: content)) == subclassName { return true }
        guard let subclass = subclass(of: type(of: content)) else { return false }
        object_setClass(content, subclass)
        return true
    }

    private static func subclass(of base: AnyClass) -> AnyClass? {
        if let subclass { return subclass }
        if let existing = NSClassFromString(subclassName) {
            subclass = existing
            return existing
        }
        guard let made = objc_allocateClassPair(base, subclassName, 0) else { return nil }
        let accessory: @convention(block) (AnyObject) -> UIView? = { view in
            guard MainActor.assumeIsolated({ NoteKeyboard.shared.isOnScreen }) else { return nil }
            return objc_getAssociatedObject(view, &noteKeyboardBarKey) as? UIView
        }
        class_addMethod(
            made, #selector(getter: UIResponder.inputAccessoryView),
            imp_implementationWithBlock(accessory), "@@:"
        )
        objc_registerClassPair(made)
        subclass = made
        return made
    }
}

nonisolated(unsafe) private var noteKeyboardBarKey: UInt8 = 0

/// What a page's bar is in, on the keyboard.
private final class BarHolder: UIInputView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { NoteKeyboard.shared.judge() }
    }
}

/// Whether a note is typed on the on-screen keyboard, which has the note's
/// formatting bar on it, or on a hardware one or a floating one, which leave
/// the bar nothing to stand on: at the foot of the screen it lay over the
/// passage. One answer for every window, since only one has the keyboard.
@MainActor
final class NoteKeyboard: NSObject, ObservableObject {
    static let shared = NoteKeyboard()

    /// As the last note was typed, so the next opens as it will stay. An
    /// iPad's first has the bar in it until a keyboard is seen: UIKit can end
    /// the app where a note closes just after its bar went on a hardware one.
    @Published private(set) var isOnScreen = UIDevice.current.userInterfaceIdiom == .phone
    /// The text of every note page.
    fileprivate let texts = NSHashTable<UIView>.weakObjects()

    #if DEBUG
    func setOnScreenForTesting(_ isOnScreen: Bool) { self.isOnScreen = isOnScreen }
    #endif

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardMoved(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
    }

    @objc private func keyboardMoved(_ note: Notification) {
        // Not for another app's, beside this one.
        guard note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false else { return }
        judge()
    }

    /// Once the window knows of the move. The move's own frame isn't gone by:
    /// a keyboard hidden to its short bar still gives its whole one.
    fileprivate func judge(isSecondLook: Bool = false) {
        DispatchQueue.main.async { [self] in
            guard let window = texts.allObjects.first(where: { $0.isFirstResponder && $0.window?.isKeyWindow == true })?.window,
                  let top = Self.top(in: window) else { return }
            let isWhole = Self.isWhole(Self.height(from: top, in: window))
            guard isWhole != isOnScreen else { return }
            // A phone being turned can have the bar alone for a moment. An
            // iPad isn't waited for, with its bar on a hardware keyboard.
            if !isWhole, !isSecondLook, UIDevice.current.userInterfaceIdiom == .phone {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.judge(isSecondLook: true) }
                return
            }
            isOnScreen = isWhole
            for text in texts.allObjects where text.isFirstResponder { text.reloadInputViews() }
        }
    }

    /// How tall the keyboard is that begins there: to the foot of the screen,
    /// which a window beside others can stop short of.
    static func height(from top: CGFloat, in window: UIWindow) -> CGFloat {
        let overlap = window.bounds.maxY - top
        guard overlap > window.safeAreaInsets.bottom + 1 else { return overlap }
        let screen = window.screen
        return screen.bounds.maxY - window.convert(CGPoint(x: 0, y: top), to: screen.coordinateSpace).y
    }

    /// Whether a keyboard this tall is one to type on. The short bar a
    /// hardware one leaves is 76 points, or 122 with the note's bar on it;
    /// the least whole one, a phone's on its side, is 162.
    static func isWhole(_ height: CGFloat) -> Bool { height >= 140 }

    /// Where the keyboard docked at a window's foot begins, with the bars on
    /// it: the foot of the safe area where there is none, or it floats.
    static func top(in window: UIWindow) -> CGFloat? {
        // A full-screen cover takes what is under it out of the window.
        var shown = window.rootViewController
        while let under = shown, under.viewIfLoaded?.window !== window { shown = under.presentedViewController }
        return shown.map { $0.view.convert($0.view.keyboardLayoutGuide.layoutFrame, to: nil).minY }
    }

    /// Has the guides `top` goes by made ahead of the keyboard. On iOS 18 one
    /// first asked for with a keyboard up has none until that next moves.
    static func makeGuides(in window: UIWindow) {
        var next = window.rootViewController
        while let controller = next {
            if controller.viewIfLoaded?.window === window { _ = controller.view.keyboardLayoutGuide }
            next = controller.presentedViewController
        }
    }
}

/// The verse catalog for each translation, made once, away from the main
/// thread: a count of every chapter's verses is some twelve hundred reads.
@MainActor
enum VerseCatalog {
    private static var made: [String: String] = [:]

    static func json(for translationId: String) async -> String? {
        if let json = made[translationId] { return json }
        let json = await Task.detached(priority: .utility) { () -> String? in
            let catalog = VerseReferenceParser.shared.editorCatalog(translationId: translationId)
            guard let data = try? JSONSerialization.data(withJSONObject: catalog) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }.value
        if let json { made[translationId] = json }
        return json
    }
}

/// Keeps one warm page of each kind. A second is made only while two
/// editors of a kind are on screen at once, and let go when handed back.
@MainActor
final class TipTapPagePool {
    static let shared = TipTapPagePool()
    private var idle: [TipTapPage.Kind: TipTapPage] = [:]
    /// Every page handed out and not yet let go, idle or still held.
    private let live = NSHashTable<TipTapPage>.weakObjects()
    /// Whose books and verses a page finds references by.
    var readerTranslation: () -> String = { UserDatabase.shared.getSettings().readerTranslation }
    var verseCatalog: (String) async -> String? = { await VerseCatalog.json(for: $0) }
    /// The typeface and spacing a note is typed in.
    var toolText: () -> LampToolText = { .current }
    private var wiped: AnyCancellable?

    init() {
        wiped = NotificationCenter.default.publisher(for: .personalDataWiped).sink { [weak self] _ in
            MainActor.assumeIsolated {
                self?.forgetDocuments { _ in true }
                self?.idle = [:]
            }
        }
    }

    /// Loads a page ahead of need, so the first editor opened is warm.
    func warmUp(_ kind: TipTapPage.Kind) {
        if idle[kind].map(isUsable) != true {
            let page = TipTapPage(kind: kind)
            live.add(page)
            idle[kind] = page
        }
        idle[kind]?.useVerseCatalog(translationId: readerTranslation())
    }

    func take(_ kind: TipTapPage.Kind) -> TipTapPage {
        if let page = idle[kind], isUsable(page) {
            idle[kind] = nil
            return page
        }
        idle[kind] = nil
        let page = TipTapPage(kind: kind)
        live.add(page)
        return page
    }

    /// An idle page keeps the document it held last, to carry on in it if
    /// that section is opened again. Once the section's text has been read
    /// again from storage, as after a sync, the page's copy may be older.
    /// Pages still held count too: one whose editor has closed but not yet
    /// let it go comes back to the pool with the same key.
    func forgetDocuments(where isStale: (String) -> Bool) {
        for page in Array(idle.values) + live.allObjects {
            if let key = page.documentKey, isStale(key) { page.forgetDocument() }
        }
    }

    /// Has the editors open on these sections report what was typed in the
    /// last moment. False where a page hasn't answered in a second: what it
    /// says later is reported all the same.
    func reportTyping(where isAsked: (String) -> Bool) async -> Bool {
        let editors = live.allObjects.compactMap { page -> NoteEditorHostView? in
            guard let key = page.documentKey, isAsked(key) else { return nil }
            return page.webView.superview as? NoteEditorHostView
        }
        guard !editors.isEmpty else { return true }
        return await withCheckedContinuation { done in
            var waiting = editors.count, isOver = false
            func end(_ answered: Bool) {
                guard !isOver else { return }
                isOver = true
                done.resume(returning: answered)
            }
            for editor in editors {
                editor.reportTyping {
                    waiting -= 1
                    if waiting == 0 { end(true) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { end(false) }
        }
    }

    /// A section was deleted: no page brings its text back.
    func discardDocument(_ key: String) {
        for page in Array(idle.values) + live.allObjects { page.discardDocument(key) }
    }

    func giveBack(_ page: TipTapPage) {
        page.onMessage = nil
        guard isUsable(page), idle[page.kind] == nil else { return }
        idle[page.kind] = page
    }

    /// A page still alive, made with Writing Tools as the AI features now
    /// stand.
    private func isUsable(_ page: TipTapPage) -> Bool {
        !page.isDead && page.offersWritingTools == AIFeatures.shared.isEnabled
    }
}

// MARK: - The note editor

/// Whether a note or Chat is being typed in, for the layout around them. Each
/// window has its own.
@MainActor
final class NoteEditorFocus: ObservableObject {
    static let shared = NoteEditorFocus()
    /// What the tool panel's keyboard types in.
    enum Typing { case note, chat }
    @Published var typing: Typing?
    var isEditing: Bool { typing != nil }
    /// The note that stopped being typed in last, by its editor key, so the
    /// one closed is that one, not the one opening as it hands over.
    var lastBlurredKey: String?
    /// A sheet opened from the note has the keyboard for now, and the note
    /// carries on when it closes: the space stays the note's meanwhile.
    @Published var isAwaitingSheet = false

    /// Whether what is typed in takes the passage's room.
    func takesTheSpace(keyboardIsUp: Bool, isOnScreen: Bool) -> Bool {
        if typing == .chat, keyboardIsUp { return true }
        // The passage has room above the short bar of a hardware keyboard.
        return isOnScreen && (typing == .note && keyboardIsUp || isAwaitingSheet)
    }
}

/// What the formatting bar shows as on, from the editor's selection.
struct NoteFormatting: Equatable {
    var bold = false
    var italic = false
    var bulletList = false
    var orderedList = false
    var blockquote = false
    var link = false
}

/// The editor open on a note section, for the controls around it: its
/// formatting bar and the footnote picker.
@MainActor
final class NoteEditorHandle: ObservableObject {
    @Published fileprivate(set) var formatting = NoteFormatting()
    fileprivate weak var host: NoteEditorHostView?
    /// The editor the focus came to last, here or in the panel's other list.
    fileprivate weak var focused: NoteEditorHostView?
    /// The controls of the panel's other list, where an open note has another
    /// editor.
    weak var other: NoteEditorHandle?
    /// The window's.
    var focus = NoteEditorFocus.shared

    /// Where the section was tapped to open it, in its drawing, which lays
    /// its text out where the editor will: the caret goes there.
    var focusOnOpen: CGPoint?

    /// The formatting bar can be on the keyboard rather than in the note, and
    /// is while there is one on the screen (`NoteKeyboard`).
    @Published fileprivate(set) var barIsOnKeyboard = false
    var barIsInNote: Bool { !barIsOnKeyboard || !NoteKeyboard.shared.isOnScreen }
    /// Asks for a footnote from the keyboard's bar.
    var onFootnote: (() -> Void)?
    /// Asks for a picture from the keyboard's bar.
    var onPicture: (() -> Void)?

    func run(_ command: String) { host?.page?.run("window.editorAPI.\(command)") }

    /// Keeps the caret's place while a sheet takes the focus.
    func saveSelection() { run("saveSelection()") }

    /// Puts the reference at the caret kept by `saveSelection`, and brings
    /// the keyboard back to carry on typing after the footnote sheet.
    func insertFootnoteRef(_ id: String) {
        TipTapKeyboard.allowFocus()
        run("insertFootnoteRef(\(TipTapPage.literal(id)))")
    }

    /// Puts a picture where the caret was kept by `saveSelection`, the editor
    /// told where it and the note's others are, and brings the keyboard back.
    func insertPicture(id: String, media: NotePictureMap) {
        host?.page?.useMedia(media)
        TipTapKeyboard.allowFocus()
        // The image node resolves its ID from the map just installed.
        run("restoreSelection(); window.editorAPI.insertImage(\(TipTapPage.literal(id)), '', '')")
    }

    func dismissKeyboard() { run("blur()") }

    /// Back to typing where the caret was before a sheet took the focus.
    func resumeTyping() {
        TipTapKeyboard.allowFocus()
        run("restoreSelection(); window.editorAPI.focus()")
    }

    #if DEBUG
    func attachForTesting(_ view: NoteEditorHostView) { host = view }
    #endif
}

/// Lays the borrowed page out at the height of its text, keeps the caret
/// above the keyboard, and hands back what the person typed.
final class NoteEditorHostView: UIView {
    fileprivate(set) var page: TipTapPage?
    private var key = ""
    fileprivate var lastReported = ""
    fileprivate var media: NotePictureMap = [:]
    private var caret: CGRect?
    private var fontSize: CGFloat?
    private var editorHasFocus = false
    /// Where the caret is to go, until the view has a width.
    private var pointToFocus: CGPoint?
    /// The controls it was opened with.
    private weak var handle: NoteEditorHandle?
    /// SwiftUI has taken this down for good.
    fileprivate private(set) var isDropped = false
    /// Those taken down with the focus in them, still to let go of it.
    private static var leaving: [NoteEditorHostView] = []

    var onContent: ((String) -> Void)?
    /// On the files of the note this edits, until its last words are handed
    /// back. The pane can be on another chapter by then, or gone.
    var files: OpenFiles.Hold?
    var onHeight: ((CGFloat) -> Void)?
    var onFormatting: ((NoteFormatting) -> Void)?

    /// The section's text is in the page and the page is showing it.
    var isShowingDocument: Bool { (page?.webView.alpha ?? 0) == 1 && page?.webView.superview === self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardChanged(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardChanged(_:)),
            name: UIResponder.keyboardWillHideNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(reportBeforeLeaving),
            name: UIApplication.willResignActiveNotification, object: nil
        )
    }

    /// The app is leaving the foreground. What was typed in the last moment
    /// and not yet reported is reported now, while the page can still
    /// answer, so it is saved with the rest.
    @objc private func reportBeforeLeaving() { reportTyping {} }

    fileprivate func reportTyping(then done: @escaping () -> Void) {
        guard let page else { return done() }
        // The answer can come once the text has been replaced from outside:
        // what was reported before that isn't new.
        let reported = lastReported
        page.content { [weak self] text in
            if let self, let text, text != reported, text != self.lastReported { self.report(text) }
            done()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Takes the warm page for this section's text. The page is shown once the
    /// text is in it, so the last document on it is never seen here.
    @MainActor
    func attach(
        key: String, markdown: String, fontSize: CGFloat, media: NotePictureMap = [:],
        focusAt point: CGPoint? = nil, handle: NoteEditorHandle? = nil
    ) {
        let page = TipTapPagePool.shared.take(.note)
        self.page = page
        // Keep addresses across a host rebuild, but revoke even shared
        // files before a different document can use this page.
        if page.documentKey != key { page.useMedia([:]) }
        page.useMedia(media)
        self.media = media
        page.useVerseCatalog(translationId: TipTapPagePool.shared.readerTranslation())
        if let handle {
            self.handle = handle
            page.showKeyboardBar(for: handle)
            handle.barIsOnKeyboard = page.hasKeyboardBar
        }
        self.key = key
        lastReported = markdown
        page.onMessage = { [weak self] type, body in self?.handle(type, body) }
        page.webView.frame = bounds
        page.webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(page.webView)
        applyAppearance(fontSize: fontSize)
        if page.documentKey == key, page.textHandedBack == markdown {
            // Given back the page for this same section, as when the list is
            // rebuilt around it: carry on where it was, undo and all. Not if
            // the section has other text by now: it was typed in on another
            // page, in the maximized notes or another window, or changed.
            page.content { [weak self] text in
                if let text, text != markdown { self?.report(text) }
            }
            // The page tells its height only as it changes, and this editor
            // hasn't been told.
            page.height { [weak self] in self?.onHeight?($0) }
            focus(at: point)
        } else {
            page.webView.alpha = 0
            page.load(markdown, key: key) { [weak self, weak page] in
                page?.webView.alpha = 1
                self?.focus(at: point)
            }
        }
    }

    /// Puts the caret at a point and raises the keyboard, for the tap that
    /// opened the section. Made before it is laid out, it has no width at
    /// first, and nothing is at any point there. One that gets none still
    /// takes the keyboard.
    @MainActor
    private func focus(at point: CGPoint?) {
        pointToFocus = point
        guard point != nil, bounds.width == 0 else { return takeFocus() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.takeFocus() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window { NoteKeyboard.makeGuides(in: window) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0 { takeFocus() }
    }

    private func takeFocus() {
        guard let point = pointToFocus, let page else { return }
        pointToFocus = nil
        TipTapKeyboard.allowFocus()
        page.run("window.editorAPI.focusAt(\(Double(point.x)), \(Double(point.y)))")
    }

    /// Hands the page back, with whatever the person typed since its last
    /// report: a page reports edits a moment after them.
    @MainActor
    func detach() {
        // A save of the last words takes its own hold before this one ends.
        let files = files
        self.files = nil
        guard let page else {
            files?.end()
            return
        }
        if editorHasFocus { focusChanged(to: false) }
        let onContent = onContent
        let reported = lastReported
        page.textHandedBack = reported
        page.content { text in
            if let text {
                page.textHandedBack = text
                if text != reported { onContent?(text) }
            }
            files?.end()
        }
        // Not left focused for the next note, whose focus must be its own. Let
        // go of now: the editor's own blur waits for the page to be drawn,
        // which out of sight it isn't, and would come once the next note was
        // on it, closing that note or keeping the keyboard from coming up.
        page.run("window.editorAPI.forgetFocus(); document.activeElement?.blur()")
        page.webView.removeFromSuperview()
        TipTapPagePool.shared.giveBack(page)
        self.page = nil
    }

    /// SwiftUI is taking this down, in the middle of its own update. A web
    /// view taken away with the focus makes UIKit look for the next view to
    /// have it, and that asks the SwiftUI views around, which could go round
    /// in the update for ever. So the page is then handed back in the next
    /// turn of the main loop, or as another editor asks for one.
    @MainActor
    fileprivate func drop() {
        isDropped = true
        // Nothing is to be typed in it any more.
        if handle?.host === self { handle?.host = nil }
        guard focusedView != nil else { return detach() }
        Self.leaving.append(self)
        DispatchQueue.main.async { Self.finishLeaving() }
    }

    @MainActor
    fileprivate static func finishLeaving() {
        let left = leaving
        leaving = []
        for view in left { view.detach() }
    }

    /// The section's text changed from outside the editor, as when a footnote
    /// is deleted and the others renumbered: the editor takes it in.
    @MainActor
    func replace(with markdown: String) {
        guard markdown != lastReported else { return }
        lastReported = markdown
        page?.load(markdown, key: key)
    }

    /// The note's pictures changed from outside the editor, as when one
    /// arrives by sync.
    @MainActor
    func use(media: NotePictureMap) {
        guard media != self.media else { return }
        self.media = media
        page?.useMedia(media)
    }

    @MainActor
    func applyAppearance(fontSize: CGFloat) {
        let isDark = traitCollection.userInterfaceStyle == .dark
        page?.run("window.editorAPI.setTheme(\(isDark)); window.editorAPI.setFontSize(\(Int(fontSize)))")
        applyToolText(fontSize: fontSize)
    }

    /// The note set as it reads when not being edited (`NoteMarkdown`), in the
    /// tool panel's typeface and at its line spacing, so each letter stays
    /// where it was tapped. The editor's own style sheet sets a page of
    /// writing: a twentieth larger, with larger headings and more room, and a
    /// line's last space kept within it. The note page alone has these rules
    /// over it, kept in one style element.
    @MainActor
    func applyToolText(fontSize: CGFloat) {
        self.fontSize = fontSize
        let rules = Self.rules(TipTapPagePool.shared.toolText(), fontSize: CGFloat(Int(fontSize)), scale: max(traitCollection.displayScale, 1))
        page?.run("""
            (function(){var e=document.getElementById('lamp-tool-text');\
            if(!e){e=document.createElement('style');e.id='lamp-tool-text';document.head.appendChild(e);}\
            e.textContent=\(TipTapPage.literal(rules));})()
            """)
    }

    static func rules(_ text: LampToolText, fontSize: CGFloat, scale: CGFloat) -> String {
        let family = text.isSerif
            ? "ui-serif, \"New York\", \"Iowan Old Style\", Georgia, serif"
            : "-apple-system, system-ui, sans-serif"
        func points(_ value: CGFloat) -> String { String(format: "%.3fpx", Double(value)) }
        /// A line as it is drawn: its font's own height, and the space after it.
        func line(_ size: CGFloat, _ weight: UIFont.Weight = .regular) -> String {
            points(text.uiFont(size: size, weight: weight).lineHeight + text.lineSpacing)
        }
        /// Half the space after a line, which the page has above it instead.
        let half = text.lineSpacing / 2
        // A picture: the space above and below it, and its caption's size.
        let around = fontSize * 0.3, caption = fontSize * 0.85
        // The system's semibold, which is lighter in the serif.
        let bold = text.isSerif ? 568 : 600
        let headings = (1...6).map { level in
            let size = NoteMarkdown.Block(kind: .heading(level)).fontSize(fontSize)
            return ".tiptap h\(level){font-size:\(points(size));line-height:\(line(size, .semibold))}"
        }
        return """
            .tiptap.tiptap{font-family:\(family);font-size:1em;white-space:pre-wrap}
            .tiptap,.tiptap p,.tiptap li{line-height:\(line(fontSize))}
            .tiptap :is(p,h1,h2,h3,h4,h5,h6,ul,ol,li,blockquote){margin:0}
            .tiptap :is(h1,h2,h3,h4,h5,h6){letter-spacing:normal}
            .tiptap :is(h1,h2,h3,h4,h5,h6,strong){font-weight:\(bold)}
            \(headings.joined(separator: "\n"))
            .tiptap.tiptap>*+*,.tiptap :is(li,blockquote)>*+:not(ul,ol){margin-top:1lh}
            .tiptap li>:is(ul,ol){margin-top:0}
            .tiptap blockquote p{margin-bottom:0}
            .tiptap.tiptap>hr{margin:1.5lh 0 0;padding-bottom:calc(0.5lh - 1px)}
            .tiptap.tiptap>hr:first-child{margin-top:0.5lh}
            .tiptap :is(ul,ol){padding-left:1.4em}
            .tiptap blockquote{padding:0 0 0 1em;border-left:0;\
            box-shadow:inset 3px 0 0 color-mix(in srgb,var(--accent-color) 55%,transparent)}
            .tiptap code{padding:0;font-family:ui-monospace,"SF Mono",Menlo,monospace;font-size:0.95em}
            #tiptap-editor{padding-top:\(points(10 - half)) !important}
            .tiptap figure.image-block{margin:0;text-align:left}
            .tiptap *+figure.image-block{margin-top:\(points(text.uiFont(size: fontSize).lineHeight + half + around))}
            .tiptap>figure.image-block:first-child{margin-top:\(points(half))}
            .tiptap figure.image-block+*{margin-top:calc(1lh + \(points(around - half)))}
            .tiptap figure.image-block img{display:block;zoom:\(1 / scale);border-radius:\(points(8 * scale));\
            max-width:min(100%,\(NotePictures.maxPixels)px);max-height:\(NotePictures.maxPixels)px}
            .tiptap figure.image-block figcaption{margin:\(points(2 * around)) 0 0;\
            font-size:\(points(caption));font-style:normal;line-height:\(points(text.uiFont(size: caption).lineHeight))}
            .tiptap figure.image-block figcaption:empty{display:none}
            """
    }

    /// An editor losing the focus after the next has it doesn't take it from
    /// that one.
    @MainActor
    private func focusChanged(to hasFocus: Bool) {
        editorHasFocus = hasFocus
        if hasFocus {
            handle?.focused = self
            handle?.other?.focused = self
        }
        guard handle?.focused == nil || handle?.focused === self else { return }
        let focus = handle?.focus ?? .shared
        if !hasFocus { focus.lastBlurredKey = key }
        focus.typing = hasFocus ? .note : nil
    }

    private func report(_ markdown: String) {
        lastReported = markdown
        onContent?(markdown)
    }

    @MainActor
    private func handle(_ type: String, _ body: [String: Any]) {
        switch type {
        case "contentChanged":
            if let written = body["markdown"] as? String, let markdown = page?.text(reported: written),
               markdown != lastReported { report(markdown) }
        case "contentHeight":
            if let height = body["height"] as? Double { onHeight?(CGFloat(height)) }
        case "caret":
            if let top = body["top"] as? Double, let bottom = body["bottom"] as? Double {
                caret = CGRect(x: 0, y: top, width: bounds.width, height: max(bottom - top, 1))
                keepCaretInSight()
            }
        case "focusChanged":
            focusChanged(to: body["focused"] as? Bool ?? false)
            if editorHasFocus { keepCaretInSight() }
        case "selectionChanged":
            onFormatting?(NoteFormatting(
                bold: body["bold"] as? Bool ?? false,
                italic: body["italic"] as? Bool ?? false,
                bulletList: body["bulletList"] as? Bool ?? false,
                orderedList: body["orderedList"] as? Bool ?? false,
                blockquote: body["blockquote"] as? Bool ?? false,
                link: body["link"] as? Bool ?? false
            ))
        case "terminated":
            // The page's process was ended, by the system most likely. A new
            // page takes the text the person last had.
            guard !isDropped else { break }
            let text = lastReported
            page?.webView.removeFromSuperview()
            page = nil
            attach(key: key, markdown: text, fontSize: 16, media: media)
        default:
            break
        }
    }

    // MARK: Keeping the caret in sight

    @objc private func keyboardChanged(_ note: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.keepCaretInSight() }
    }

    /// The list scrolled to show the top of the section, its heading and the
    /// passage above it, which is where the list is best left while it is
    /// written, so far as the caret allows.
    private var sectionTopOffset: CGFloat? {
        guard let list = enclosingList,
              let cell = sequence(first: superview, next: { $0?.superview })
                .first(where: { $0 is UICollectionViewCell }) ?? nil
        else { return nil }
        return cell.convert(cell.bounds, to: list).minY - list.adjustedContentInset.top
    }

    private var enclosingList: UIScrollView? {
        sequence(first: superview, next: { $0?.superview }).compactMap { $0 as? UIScrollView }.first
    }

    /// The page cannot scroll itself, being as tall as its text, so the list
    /// it sits in is scrolled to keep the caret clear of the keyboard and of
    /// the panel's header: as near to showing the top of the section as that
    /// allows, so its heading and passage stay in view while the note fits.
    private func keepCaretInSight() {
        guard editorHasFocus, let caret, let window, let list = enclosingList else { return }
        let inList = convert(caret, to: list)
        let top = list.adjustedContentInset.top
        var height = list.bounds.height
        if let keyboard = NoteKeyboard.top(in: window) {
            height = max(0, min(list.bounds.maxY, list.convert(CGPoint(x: 0, y: keyboard), from: nil).y) - list.bounds.minY)
        }
        let margin: CGFloat = 12
        // The offsets that show the caret, between the header and the keyboard.
        // Under the last line comes the bar, where that is in the note.
        let under = handle?.barIsInNote == true ? NoteFormattingBar.height + 6 : 0
        let lowest = inList.maxY + margin + under - height
        let highest = inList.minY - margin - top
        let wanted = sectionTopOffset ?? list.contentOffset.y
        var target = lowest > highest ? lowest : min(max(wanted, lowest), highest)
        let maxOffset = max(-top, list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height)
        target = min(max(target, -top), maxOffset)
        guard abs(target - list.contentOffset.y) > 0.5 else { return }
        list.setContentOffset(CGPoint(x: list.contentOffset.x, y: target), animated: true)
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            let isDark = traitCollection.userInterfaceStyle == .dark
            page?.run("window.editorAPI.setTheme(\(isDark))")
        }
        // On another display, or in a window at last: its pictures go by it.
        if previous?.displayScale != traitCollection.displayScale, let fontSize { applyToolText(fontSize: fontSize) }
    }
}

/// The section being edited, in the warm note page.
struct PooledNoteEditor: UIViewRepresentable {
    /// Which section this is, across rebuilds of the list around it.
    let key: String
    let markdown: String
    let fontSize: CGFloat
    let handle: NoteEditorHandle
    let onContent: (String) -> Void
    /// The chapter of notes `onContent` writes to.
    var notes: NotesScope? = nil
    let onHeight: (CGFloat) -> Void
    let onFootnote: () -> Void
    var media: NotePictureMap = [:]
    var onPicture: (() -> Void)? = nil

    func makeUIView(context: Context) -> NoteEditorHostView {
        let view = NoteEditorHostView()
        wire(view)
        view.files = notes.map { OpenFiles.Hold(notes: $0) }
        view.replace(with: markdown)
        view.use(media: media)
        // A section opens as another closes, and SwiftUI makes the new editor
        // before it takes down the old: one turn later the old has given the
        // warm page back, so the new one takes it rather than starting cold.
        // It can also make one and drop it for another: that one takes neither
        // the page nor the caret's place, which are the other's.
        // Nor the note as it was then: an update may have brought it newer.
        DispatchQueue.main.async { [key, fontSize, handle] in
            NoteEditorHostView.finishLeaving()
            guard !view.isDropped else { return }
            takeHandle(view)
            let point = handle.focusOnOpen
            handle.focusOnOpen = nil
            view.attach(key: key, markdown: view.lastReported, fontSize: fontSize, media: view.media, focusAt: point, handle: handle)
        }
        return view
    }

    func updateUIView(_ view: NoteEditorHostView, context: Context) {
        wire(view)
        if handle.host == nil || handle.host === view { takeHandle(view) }
        view.use(media: media)
        // Only a change from outside the editor: its own edits come back the
        // same as what it last reported.
        view.replace(with: markdown)
        let toolText = TipTapPagePool.shared.toolText()
        if context.coordinator.fontSize != fontSize || context.coordinator.toolText != toolText {
            context.coordinator.fontSize = fontSize
            context.coordinator.toolText = toolText
            view.applyAppearance(fontSize: fontSize)
        }
    }

    static func dismantleUIView(_ view: NoteEditorHostView, coordinator: Coordinator) {
        view.drop()
    }

    func makeCoordinator() -> Coordinator { Coordinator(fontSize: fontSize, toolText: TipTapPagePool.shared.toolText()) }

    final class Coordinator {
        var fontSize: CGFloat
        /// The panel's typeface and spacing last applied.
        var toolText: LampToolText
        init(fontSize: CGFloat, toolText: LampToolText) { (self.fontSize, self.toolText) = (fontSize, toolText) }
    }

    /// The controls are for the editor opened last. A deleted note's can
    /// stay a while in its hidden row, still updated, after the next has opened.
    private func takeHandle(_ view: NoteEditorHostView) {
        handle.host = view
        handle.onFootnote = onFootnote
        handle.onPicture = onPicture
    }

    private func wire(_ view: NoteEditorHostView) {
        view.onContent = onContent
        view.onHeight = onHeight
        view.onFormatting = { [weak handle] formatting in
            if handle?.formatting != formatting { handle?.formatting = formatting }
        }
    }
}

/// A note section open in the editor, at the height of its text, and its
/// formatting bar where that isn't on the keyboard.
struct NoteSectionEditor: View {
    let key: String
    let content: String
    let fontSize: CGFloat
    @ObservedObject var handle: NoteEditorHandle
    let onContent: (String) -> Void
    /// The chapter of notes `onContent` writes to.
    var notes: NotesScope? = nil
    let onFootnote: () -> Void
    /// Where the note's pictures are on this device, by id.
    var media: NotePictureMap = [:]
    /// Asks for a picture to put in the note.
    var onPicture: (() -> Void)? = nil

    @State private var height: CGFloat = 44
    /// The bar goes into the note and out of it with the keyboard.
    @ObservedObject private var keyboard = NoteKeyboard.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PooledNoteEditor(
                key: key, markdown: content, fontSize: fontSize, handle: handle,
                onContent: onContent,
                notes: notes,
                onHeight: { newHeight in
                    let fitted = max(newHeight, 44)
                    if abs(fitted - height) > 0.5 { height = fitted }
                },
                onFootnote: onFootnote,
                media: media,
                onPicture: onPicture
            )
            // An editor is one note's: what it still owes goes to that note.
            .id(key)
            .frame(height: height)
            .background(Color(uiColor: .secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            // Under the text, which stays where it is as the bar comes and goes.
            if handle.barIsInNote {
                NoteFormattingBar(handle: handle, onFootnote: onFootnote)
            }
        }
    }
}

/// The note editor's formatting, as the Mac's note editor offers it.
struct NoteFormattingBar: View {
    static let height: CGFloat = 30
    @ObservedObject var handle: NoteEditorHandle
    let onFootnote: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            toggle("bold", "Bold", on: handle.formatting.bold) { handle.run("toggleBold()") }
            toggle("italic", "Italic", on: handle.formatting.italic) { handle.run("toggleItalic()") }
            toggle("list.bullet", "Bulleted list", on: handle.formatting.bulletList) { handle.run("toggleBulletList()") }
            toggle("list.number", "Numbered list", on: handle.formatting.orderedList) { handle.run("toggleOrderedList()") }
            toggle("text.quote", "Quote", on: handle.formatting.blockquote) { handle.run("toggleBlockquote()") }
            if handle.formatting.link {
                toggle("link.badge.minus", "Remove link", on: false) { handle.run("removeLink()") }
            }
            if let onPicture = handle.onPicture {
                toggle("photo", "Add picture", on: false) {
                    handle.saveSelection()
                    onPicture()
                }
            }
            // Footnotes are not offered in notes for now; ones already written
            // are still shown, and open to edit, below the note.
            Spacer(minLength: 0)
            toggle("keyboard.chevron.compact.down", "Dismiss keyboard", on: false) { handle.dismissKeyboard() }
        }
        .font(.system(size: 15))
    }

    private func toggle(_ icon: String, _ label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                // Narrower only where a narrow pane has no room for them all.
                .frame(minWidth: 24, maxWidth: 34)
                .frame(height: Self.height)
                .foregroundStyle(on ? Color.accentColor : Color.secondary)
                .background(on ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
