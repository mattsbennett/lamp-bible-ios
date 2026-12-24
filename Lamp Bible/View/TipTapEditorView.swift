//
//  TipTapEditorView.swift
//  Lamp Bible
//

import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers
import ImageIO

/// WebKit may read the bundled editor, but neither Documents nor the library.
/// Give each picture this page knows an opaque URL. Never take a file path
/// from the page, including from Markdown pasted into the editor.
@MainActor
final class WritingPictures: NSObject, WKURLSchemeHandler {
    static let scheme = "lamp-picture"
    private var urls: [EditorPicture: URL] = [:]
    private var files: [URL: EditorPicture] = [:]
    private var loads: [ObjectIdentifier: Task<Void, Never>] = [:]

    func address(_ picture: EditorPicture) -> String {
        guard picture.url.isFileURL else { return "" }
        if let url = urls[picture] { return url.absoluteString }
        let url = URL(string: "\(Self.scheme)://image/\(UUID().uuidString)")!
        urls[picture] = url
        files[url] = picture
        return url.absoluteString
    }

    /// Retain stable addresses for unchanged pictures, revoking everything
    /// left out of the new map (including all of a pooled page's old note).
    func register<T>(_ build: ((EditorPicture) -> String) -> T) -> T {
        var current = Set<EditorPicture>()
        let result = build { picture in
            current.insert(picture)
            return address(picture)
        }
        urls = urls.filter { current.contains($0.key) }
        files = files.filter { current.contains($0.value) }
        return result
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let picture = files[url] else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let key = ObjectIdentifier(task)
        loads[key] = Task {
            defer { loads[key] = nil }
            do {
                try await Self.read(picture) { mime, data in
                    try Task.checkCancellation()
                    guard self.files[url] != nil else { throw URLError(.cancelled) }
                    if let mime {
                        // Revoking an address would otherwise leave WebKit free
                        // to serve the previous note's image from memory.
                        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                            headerFields: ["Content-Type": mime, "Cache-Control": "no-store"]) else {
                            throw URLError(.badServerResponse)
                        }
                        task.didReceive(response)
                    }
                    task.didReceive(data)
                }
                if !Task.isCancelled { task.didFinish() }
            } catch {
                if !Task.isCancelled { task.didFailWithError(error) }
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        loads.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }

    nonisolated static func imageType(for picture: EditorPicture, prefix: Data) -> String? {
        if let type = UTType(filenameExtension: picture.url.pathExtension), type.conforms(to: .image),
           let mime = type.preferredMIMEType { return mime }
        if let mime = picture.mimeType, UTType(mimeType: mime)?.conforms(to: .image) == true { return mime }
        guard let source = CGImageSourceCreateWithData(prefix as CFData, nil),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), type.conforms(to: .image) else { return nil }
        return type.preferredMIMEType
    }

    @concurrent private static func read(
        _ picture: EditorPicture, send: @MainActor (String?, Data) throws -> Void
    ) async throws {
        let file = picture.url
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false else { throw URLError(.noPermissionsToReadFile) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let first = try handle.read(upToCount: 32 * 1024), !first.isEmpty,
              let mime = imageType(for: picture, prefix: first) else { throw URLError(.cannotDecodeContentData) }
        try await send(mime, first)
        while !Task.isCancelled, let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try await send(nil, chunk)
        }
    }
}

/// A web view an editor is in. After the keyboard is hidden with its own key,
/// WebKit keeps the page first responder and turns down the next request to
/// let go. That request is a text field's elsewhere, a sheet's over the page,
/// say, and the tap on it would do nothing. So it is asked again.
final class EditorWebView: WKWebView {
    override func resignFirstResponder() -> Bool {
        super.resignFirstResponder() || super.resignFirstResponder()
    }
}

/// Container that holds WKWebView and can embed a SwiftUI header
class TipTapWebViewContainer: UIView, UIScrollViewDelegate {
    let webView: WKWebView
    private var headerHostingController: UIHostingController<AnyView>?
    private var headerContainerView: UIView?
    private var headerHeight: CGFloat = 0
    private var currentViewMode: DevotionalViewMode?
    private var showsHeader = false
    private var headerScrolledAway = false
    var onHeaderHeightChange: ((CGFloat) -> Void)?
    /// What the host's bar covers. SwiftUI hands a view that ignores the safe
    /// area no insets of its own, so the host measures it outside.
    var topInset: CGFloat = 0 {
        didSet {
            guard topInset != oldValue else { return }
            if #available(iOS 26.0, *) {
                let scroll = webView.scrollView, scrolled = scroll.contentOffset.y + oldValue
                webView.obscuredContentInsets.top = topInset
                scroll.contentInset.top = topInset
                scroll.verticalScrollIndicatorInsets.top = topInset
                scroll.contentOffset.y = scrolled - topInset
            }
            onTopInsetChange?(pageTop)
            setNeedsLayout()
        }
    }
    /// What the page leaves clear at its top itself. From iOS 26 the web view
    /// is told what the bar covers: the page starts below it, and WebKit
    /// counts nothing under it as in view when it scrolls to the caret.
    private var pageTop: CGFloat {
        if #available(iOS 26.0, *) { return 0 }
        return topInset
    }
    /// How far the page has been scrolled from its start.
    private var scrolled: CGFloat { webView.scrollView.contentOffset.y + webView.scrollView.contentInset.top }
    var onTopInsetChange: ((CGFloat) -> Void)?
    /// Told when the header scrolls up out of sight and back, so the host
    /// can put the title in its bar while the header is hidden.
    var onHeaderScrolledAway: ((Bool) -> Void)?
    /// The map itself is the key. Each picture includes its file stamp.
    var mediaMap: [String: EditorPicture] = [:]

    override init(frame: CGRect) {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(WritingPictures(), forURLScheme: WritingPictures.scheme)
        // Apple's Writing Tools only with the AI features on, fixed when the
        // editor opens.
        config.writingToolsBehavior = AIFeatures.shared.writingTools

        webView = EditorWebView(frame: .zero, configuration: config)
        super.init(frame: frame)

        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = true
        webView.scrollView.alwaysBounceVertical = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsLinkPreview = false
        webView.scrollView.delegate = self

        clipsToBounds = true
        addSubview(webView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        webView.frame = bounds
        updateHeaderFrame()
    }

    /// `shows` is whether the header is drawn at all: in reading, and while
    /// writing in the visual editor, where the title tops the page as it will
    /// read.
    func setHeader<Content: View>(_ content: Content?, for viewMode: DevotionalViewMode, shows: Bool) {
        let modeChanged = currentViewMode != viewMode
        currentViewMode = viewMode
        showsHeader = shows && content != nil

        // Create the hosting controller once and reuse it across mode switches.
        // Destroying and recreating it caused inconsistent sizeThatFits measurements
        // because the new controller's safe area state varied depending on web view
        // state at creation time (e.g. after switchToRichText DOM changes).
        if let content = content {
            if headerHostingController == nil {
                let container = UIView()
                addSubview(container)
                headerContainerView = container

                let hostingController = UIHostingController(rootView: AnyView(content.ignoresSafeArea()))
                if #available(iOS 16.0, *) {
                    hostingController.safeAreaRegions = []
                }
                hostingController.view.backgroundColor = .clear
                hostingController.view.insetsLayoutMarginsFromSafeArea = false
                hostingController.view.layoutMargins = .zero
                hostingController.view.preservesSuperviewLayoutMargins = false
                container.addSubview(hostingController.view)
                headerHostingController = hostingController
            } else {
                headerHostingController?.rootView = AnyView(content.ignoresSafeArea())
                headerHostingController?.view.invalidateIntrinsicContentSize()
            }
        }

        if showsHeader {
            headerContainerView?.isHidden = false
            if modeChanged && viewMode == .read {
                webView.scrollView.contentOffset = CGPoint(x: 0, y: -webView.scrollView.contentInset.top)
            }
            setNeedsLayout()
        } else {
            headerContainerView?.isHidden = true
            headerHeight = 0
            reportHeaderScrolledAway(false)
        }
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateHeaderPosition()
    }

    private func reportHeaderScrolledAway(_ away: Bool) {
        guard away != headerScrolledAway else { return }
        headerScrolledAway = away
        onHeaderScrolledAway?(away)
    }

    func updateHeaderFrame() {
        guard showsHeader,
              let headerView = headerHostingController?.view,
              bounds.width > 0 else { return }


        headerView.setNeedsLayout()
        headerView.layoutIfNeeded()

        let targetSize = CGSize(width: bounds.width - 40, height: .greatestFiniteMagnitude)
        let headerSize: CGSize
        if #available(iOS 16.0, *) {
            headerSize = headerHostingController?.sizeThatFits(in: targetSize) ?? .zero
        } else {
            headerSize = headerView.systemLayoutSizeFitting(
                targetSize,
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
        }

        headerHeight = headerSize.height + 24
        headerView.frame = CGRect(x: 20, y: 8, width: bounds.width - 40, height: headerSize.height)
        onHeaderHeightChange?(pageTop + headerHeight)
        updateHeaderPosition()
    }

    private func updateHeaderPosition() {
        guard let container = headerContainerView, headerHeight > 0 else { return }

        let scrollY = scrolled
        // Header position tracks scroll - at scroll 0, header is below the bar
        container.frame = CGRect(x: 0, y: topInset - scrollY, width: bounds.width, height: headerHeight)
        // Away once the title line itself has gone under the bar.
        reportHeaderScrolledAway(scrollY > max(headerHeight - 40, 40))
    }
}

/// SwiftUI wrapper for the TipTap editor running inside a WKWebView.
struct TipTapEditorView<Header: View>: UIViewRepresentable {
    @Binding var markdownContent: String
    var fontSize: CGFloat
    var editMode: DevotionalEditMode
    var viewMode: DevotionalViewMode
    var mediaRefs: [DevotionalMediaReference]?
    var devotionalId: String?
    var moduleId: String?
    var header: Header?
    var showsHeader: Bool = false
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    /// The page's colour in place of the editor's own: the host's ground, so
    /// the page and what shows past its ends as it's pulled further are the
    /// one colour. Taken when the editor is made.
    var pageBackground: UIColor?
    var onHeaderScrolledAway: ((Bool) -> Void)?
    var onCoordinatorReady: ((TipTapEditorCoordinator) -> Void)?

    init(
        markdownContent: Binding<String>,
        fontSize: CGFloat,
        editMode: DevotionalEditMode,
        viewMode: DevotionalViewMode,
        mediaRefs: [DevotionalMediaReference]? = nil,
        devotionalId: String? = nil,
        moduleId: String? = nil,
        header: Header?,
        showsHeader: Bool,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        pageBackground: UIColor? = nil,
        onHeaderScrolledAway: ((Bool) -> Void)? = nil,
        onCoordinatorReady: ((TipTapEditorCoordinator) -> Void)? = nil
    ) {
        self._markdownContent = markdownContent
        self.fontSize = fontSize
        self.editMode = editMode
        self.viewMode = viewMode
        self.mediaRefs = mediaRefs
        self.devotionalId = devotionalId
        self.moduleId = moduleId
        self.header = header
        self.showsHeader = showsHeader
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.pageBackground = pageBackground
        self.onHeaderScrolledAway = onHeaderScrolledAway
        self.onCoordinatorReady = onCoordinatorReady
    }

    /// The editor's page colour (`--bg-color`, editor.css) set to `color`,
    /// light and dark, by rules after the editor's own that outrank them.
    static func pageBackgroundScript(_ color: UIColor) -> WKUserScript {
        func hex(_ style: UIUserInterfaceStyle) -> String {
            let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
            return String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
        }
        // The body, and as specific again as the host's theme classes on it
        // (body.light, body.dark), which win over the web view's own guess.
        let light = hex(.light), dark = hex(.dark)
        let css = "html body { --bg-color: \(light); } "
            + "@media (prefers-color-scheme: dark) { html body { --bg-color: \(dark); } } "
            + "html body.light { --bg-color: \(light); } "
            + "html body.dark { --bg-color: \(dark); }"
        let source = """
        (function () {
          var style = document.createElement('style');
          style.textContent = '\(css)';
          document.head.appendChild(style);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    }

    func makeCoordinator() -> TipTapEditorCoordinator {
        TipTapEditorCoordinator()
    }

    func makeUIView(context: Context) -> TipTapWebViewContainer {
        let container = TipTapWebViewContainer()
        let webView = container.webView
        let coordinator = context.coordinator

        container.onHeaderHeightChange = { [weak coordinator] padding in
            coordinator?.setReadPadding(top: padding)
        }
        container.onTopInsetChange = { [weak coordinator] top in
            coordinator?.setPageTop(top)
        }
        container.topInset = topInset
        coordinator.setPageBottom(bottomInset)

        if let pageBackground {
            webView.configuration.userContentController.addUserScript(Self.pageBackgroundScript(pageBackground))
        }

        // Register message handler
        webView.configuration.userContentController.add(coordinator, name: "tiptapBridge")
        webView.navigationDelegate = coordinator
        coordinator.webView = webView

        container.mediaMap = mediaMapKey()
        connect(coordinator, in: container)

        // Load the editor HTML
        if let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "TipTapEditor") {
            webView.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        } else {
            print("[TipTapEditorView] ERROR: TipTapEditor/index.html not found in bundle!")
        }

        return container
    }

    /// Sends the page's edits to the host, and gives each page that becomes
    /// ready, the first or one loaded in the place of a page iOS ended, what
    /// the host holds at that moment: all in the turn it's ready, before
    /// anything can be read from it.
    private func connect(_ coordinator: TipTapEditorCoordinator, in container: TipTapWebViewContainer) {
        let content = $markdownContent
        coordinator.onContentChanged = { content.wrappedValue = $0 }
        coordinator.onReady = { [weak container] in
            // The latest map: a page loaded again holds none of it.
            coordinator.setMediaMap(container?.mediaMap ?? [:])
            // Before the text, which Markdown editing then shows as it was typed.
            if viewMode == .edit, editMode == .markdown { coordinator.switchToMarkdown() }
            coordinator.load(content.wrappedValue)
            coordinator.setTheme(isDark: UITraitCollection.current.userInterfaceStyle == .dark)
            coordinator.setFontSize(fontSize)
            coordinator.setMode(viewMode.rawValue)
            onCoordinatorReady?(coordinator)

            // Update header after content is set - with delay to let layout settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                container?.updateHeaderFrame()
            }
        }
    }

    func updateUIView(_ container: TipTapWebViewContainer, context: Context) {
        let coordinator = context.coordinator

        container.onHeaderHeightChange = { [weak coordinator] padding in
            coordinator?.setReadPadding(top: padding)
        }
        container.onHeaderScrolledAway = onHeaderScrolledAway
        container.topInset = topInset
        coordinator.setPageBottom(bottomInset)

        connect(coordinator, in: container)

        // Update font size if changed
        coordinator.setFontSize(fontSize)

        // Update theme
        let isDark = UITraitCollection.current.userInterfaceStyle == .dark
        coordinator.setTheme(isDark: isDark)

        // Ensure richtext mode before leaving edit, so markdown is converted
        // back to HTML before the mode-read CSS class is applied.
        if viewMode != .edit {
            coordinator.switchToRichText()
        }

        // Sync view mode
        coordinator.setMode(viewMode.rawValue)

        // Sync edit mode (only relevant in edit view mode)
        if viewMode == .edit {
            if editMode == .markdown {
                coordinator.switchToMarkdown()
            } else {
                coordinator.switchToRichText()
            }
        }

        // Sync can replace a file without changing its reference.
        let map = mediaMapKey()
        if map != container.mediaMap {
            container.mediaMap = map
            coordinator.setMediaMap(map)
        }

        // Update header
        container.setHeader(header, for: viewMode, shows: showsHeader)
    }

    static func dismantleUIView(_ container: TipTapWebViewContainer, coordinator: TipTapEditorCoordinator) {
        // What was typed can still be on its way from a busy page. Its answer
        // comes after that, and the page is kept until then.
        let page = container.webView
        coordinator.getContent { _ in
            page.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge")
        }
    }

    // MARK: - Helpers

    /// The store is asked for only where there are files to find.
    func mediaMapKey(store: @autoclosure () -> WritingStore = .shared) -> [String: EditorPicture] {
        guard let refs = mediaRefs, !refs.isEmpty,
              let devId = devotionalId,
              let modId = moduleId else { return [:] }

        let store = store()
        var map: [String: EditorPicture] = [:]
        for ref in refs {
            if let url = try? store.mediaURL(for: ref, writingId: devId, moduleId: modId) {
                map[ref.id] = EditorPicture(url, mimeType: ref.mimeType)
            }
        }
        return map
    }
}

// Convenience initializer without header
extension TipTapEditorView where Header == EmptyView {
    init(
        markdownContent: Binding<String>,
        fontSize: CGFloat,
        editMode: DevotionalEditMode,
        viewMode: DevotionalViewMode,
        mediaRefs: [DevotionalMediaReference]? = nil,
        devotionalId: String? = nil,
        moduleId: String? = nil,
        onCoordinatorReady: ((TipTapEditorCoordinator) -> Void)? = nil
    ) {
        self._markdownContent = markdownContent
        self.fontSize = fontSize
        self.editMode = editMode
        self.viewMode = viewMode
        self.mediaRefs = mediaRefs
        self.devotionalId = devotionalId
        self.moduleId = moduleId
        self.header = nil
        self.onCoordinatorReady = onCoordinatorReady
    }
}
