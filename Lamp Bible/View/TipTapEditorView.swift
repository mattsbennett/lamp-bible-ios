//
//  TipTapEditorView.swift
//  Lamp Bible
//

import SwiftUI
import UIKit
import WebKit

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
    /// Told when the header scrolls up out of sight and back, so the host
    /// can put the title in its bar while the header is hidden.
    var onHeaderScrolledAway: ((Bool) -> Void)?
    /// The media refs the editor's map was last built from, and the map: an
    /// update comes with every keystroke, and building the map looks for
    /// each file on disk. A map missing a file is built again next update,
    /// so a file that arrives late still shows.
    var mediaMapKey: String?
    var mediaMap: [String: String] = [:]
    var mediaMapComplete = false

    override init(frame: CGRect) {
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        // Apple's Writing Tools only with the AI features on, fixed when the
        // editor opens.
        config.writingToolsBehavior = AIFeatures.shared.writingTools

        webView = WKWebView(frame: .zero, configuration: config)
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

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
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
                webView.scrollView.contentOffset = .zero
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

        let safeTop = safeAreaInsets.top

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
        onHeaderHeightChange?(safeTop + headerHeight)
        updateHeaderPosition()
    }

    private func updateHeaderPosition() {
        guard let container = headerContainerView, headerHeight > 0 else { return }

        let scrollY = webView.scrollView.contentOffset.y
        let safeTop = safeAreaInsets.top
        // Header position tracks scroll - at scroll 0, header is below the safe area
        container.frame = CGRect(x: 0, y: safeTop - scrollY, width: bounds.width, height: headerHeight)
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
    /// The page's colour in place of the editor's own, as the tool panel's
    /// ground is: the page and what shows past its ends as it's pulled
    /// further are then the one colour. Taken when the editor is made.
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

        if let pageBackground {
            webView.configuration.userContentController.addUserScript(Self.pageBackgroundScript(pageBackground))
        }

        // Register message handler
        webView.configuration.userContentController.add(coordinator, name: "tiptapBridge")
        webView.navigationDelegate = coordinator
        coordinator.webView = webView

        // Set up onReady callback - capture binding directly
        let contentBinding = $markdownContent
        let initialContent = markdownContent
        let mediaMap = buildMediaMap()
        container.mediaMapKey = mediaMapKey
        container.mediaMap = mediaMap
        container.mediaMapComplete = mediaMap.count == (mediaRefs?.count ?? 0)
        let initialEditMode = editMode
        let initialFontSize = fontSize
        let initialViewMode = viewMode
        let readyCallback = onCoordinatorReady

        coordinator.onReady = { [weak container] in
            DispatchQueue.main.async {
                coordinator.setContent(initialContent)
                // The latest map: a page loaded again holds none of it.
                coordinator.setMediaMap(container?.mediaMap ?? mediaMap)
                if initialEditMode == .markdown {
                    coordinator.switchToMarkdown()
                }
                let isDark = UITraitCollection.current.userInterfaceStyle == .dark
                coordinator.setTheme(isDark: isDark)
                coordinator.setFontSize(initialFontSize)
                coordinator.setMode(initialViewMode.rawValue)
                readyCallback?(coordinator)

                // Update header after content is set - with delay to let layout settle
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    container?.updateHeaderFrame()
                }
            }
        }

        // Set up content changed callback - use binding's wrappedValue setter
        coordinator.onContentChanged = { markdown in
            DispatchQueue.main.async {
                contentBinding.wrappedValue = markdown
            }
        }

        // Load the editor HTML
        if let page = TipTapPage.editorPage() {
            webView.loadFileURL(page.url, allowingReadAccessTo: page.readable)
        } else {
            print("[TipTapEditorView] ERROR: TipTapEditor/index.html not found in bundle!")
        }

        return container
    }

    func updateUIView(_ container: TipTapWebViewContainer, context: Context) {
        let coordinator = context.coordinator

        container.onHeaderHeightChange = { [weak coordinator] padding in
            coordinator?.setReadPadding(top: padding)
        }
        container.onHeaderScrolledAway = onHeaderScrolledAway

        // Update the content changed callback with fresh binding reference
        let contentBinding = $markdownContent
        coordinator.onContentChanged = { markdown in
            DispatchQueue.main.async {
                contentBinding.wrappedValue = markdown
            }
        }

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

        // Update media map when refs change
        let key = mediaMapKey
        if key != container.mediaMapKey || !container.mediaMapComplete {
            let map = buildMediaMap()
            let changed = key != container.mediaMapKey || map != container.mediaMap
            container.mediaMapKey = key
            container.mediaMap = map
            container.mediaMapComplete = map.count == (mediaRefs?.count ?? 0)
            if changed { coordinator.setMediaMap(map) }
        }

        // Update header
        container.setHeader(header, for: viewMode, shows: showsHeader)
    }

    static func dismantleUIView(_ container: TipTapWebViewContainer, coordinator: TipTapEditorCoordinator) {
        container.webView.configuration.userContentController.removeScriptMessageHandler(forName: "tiptapBridge")
    }

    // MARK: - Helpers

    /// What the media map is built from: the writing, its module, and each
    /// ref's id and file.
    private var mediaMapKey: String {
        let refs = (mediaRefs ?? []).map { "\($0.id)=\($0.filename)" }.joined(separator: ",")
        return "\(devotionalId ?? "")|\(moduleId ?? "")|\(refs)"
    }

    private func buildMediaMap() -> [String: String] {
        guard let refs = mediaRefs,
              let devId = devotionalId,
              let modId = moduleId else { return [:] }

        var map: [String: String] = [:]
        for ref in refs {
            if let url = DevotionalMediaStorage.shared.getMediaURL(for: ref, devotionalId: devId, moduleId: modId) {
                map[ref.id] = url.absoluteString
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
