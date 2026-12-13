//
//  ModuleMediaView.swift
//  Lamp Bible
//
//  Created by Claude on 2025-01-19.
//

import SwiftUI
import LampModuleKit

/// Where `ModuleMediaView` finds a picture or recording.
enum ModuleMediaLookup: Equatable, Sendable {
    /// A book's: by its module's id, in the module cache or on the web
    /// (`ModuleMediaStorage.bookMediaURL`).
    case book
    /// A commentary's: in the folders read with its page
    /// (`CommentaryMedia`), never the module cache; nil where none were
    /// read, so nothing is found.
    case commentary(LampBookMediaFiles.Folders?)
    case dictionary(LampBookMediaFiles.Folders?)

    /// Books match inline annotations by Swift string equality. Core requires
    /// plain ASCII IDs for commentary and dictionary media.
    func reference(for id: String, in mediaByID: [String: MediaReference]) -> MediaReference? {
        guard let ref = mediaByID[id] else { return nil }
        switch self {
        case .book: return ref
        case .commentary, .dictionary: return LampExactID.same(ref.id, id) ? ref : nil
        }
    }

    /// Where `mediaRef` is, or nil where it isn't here yet.
    func url(for mediaRef: MediaReference, moduleId: String, fileManager: FileManager = .default) -> URL? {
        switch self {
        case .book:
            ModuleMediaStorage.shared.bookMediaURL(for: mediaRef, moduleId: moduleId)
        case .commentary(let folders), .dictionary(let folders):
            folders.flatMap { LampBookMediaFiles.url(for: mediaRef.filename, in: $0, fileManager: fileManager) }
                .flatMap { Self.isSpelledAsNamed($0, fileManager: fileManager) ? $0 : nil }
        }
    }

    @concurrent nonisolated func localOrRemoteURL(for mediaRef: MediaReference, moduleId: String) async -> URL? {
        guard !Task.isCancelled else { return nil }
        return url(for: mediaRef, moduleId: moduleId)
    }

    /// Whether the file at `url` is there under the name it was asked for,
    /// as core compares a folder's (`names(_:itselfAmong:)`): on a volume
    /// that ignores case, `Plate.png` answers for `plate.png`, and a
    /// commentary's old picture would stand in for the one sync won't
    /// install beside it (found by Codex).
    private static func isSpelledAsNamed(_ url: URL, fileManager: FileManager) -> Bool {
        let entries = (try? fileManager.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return !entries.isEmpty && LampBookMediaFiles.names(url.lastPathComponent, itselfAmong: entries)
    }
}

private struct ModuleMediaLookupKey: EnvironmentKey {
    static let defaultValue = ModuleMediaLookup.book
}

extension EnvironmentValues {
    /// How the media views below find their files: a book's by default; a
    /// commentary or dictionary sets its own.
    var moduleMediaLookup: ModuleMediaLookup {
        get { self[ModuleMediaLookupKey.self] }
        set { self[ModuleMediaLookupKey.self] = newValue }
    }
}

/// Displays a module's media (image or audio), found as `moduleMediaLookup`
/// says, in the folders for the module's kind.
struct ModuleMediaView: View {
    let mediaRef: MediaReference
    let moduleId: String
    let caption: String?
    let alignment: MediaAlignment

    @Environment(\.moduleMediaLookup) private var lookup

    @State private var imageState = ImageState.loading
    @State private var showFullScreen = false

    init(
        mediaRef: MediaReference,
        moduleId: String,
        caption: String? = nil,
        alignment: MediaAlignment = .center
    ) {
        self.mediaRef = mediaRef
        self.moduleId = moduleId
        self.caption = caption
        self.alignment = alignment
    }

    var body: some View {
        Group {
            switch mediaRef.type {
            case .image:
                imageView
            case .audio:
                audioView
            }
        }
        .fullScreenCover(isPresented: $showFullScreen) {
            if let image = imageState.image(for: imageID) {
                ModuleFullScreenImageView(image: image, caption: caption, isPresented: $showFullScreen)
            }
        }
    }

    // MARK: - Image View

    @ViewBuilder
    private var imageView: some View {
        VStack(alignment: horizontalAlignment, spacing: 8) {
            if let image = imageState.image(for: imageID) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: maxWidth)
                    .cornerRadius(8)
                    .onTapGesture {
                        showFullScreen = true
                    }
                    .accessibilityLabel(mediaRef.alt ?? "Image")
            } else if case .failed = imageState {
                errorView
            } else {
                if let ratio = Self.placeholderAspectRatio(of: mediaRef) {
                    // The picture's own shape, so nothing below it moves
                    // when it arrives: a link that landed on a figure's
                    // later part stays on it (Codex).
                    Color.clear
                        .aspectRatio(ratio, contentMode: .fit)
                        .frame(maxWidth: maxWidth)
                        .overlay { ProgressView() }
                } else {
                    ProgressView()
                        .frame(height: 200)
                        .frame(maxWidth: maxWidth)
                }
            }

            if let caption = caption {
                Text(caption)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: maxWidth, alignment: frameAlignment)
            }
        }
        .frame(maxWidth: .infinity, alignment: frameAlignment)
        .task(id: imageID) {
            await loadImage()
        }
    }

    // MARK: - Audio View

    @ViewBuilder
    private var audioView: some View {
        ModuleAudioPlayerView(
            mediaRef: mediaRef,
            moduleId: moduleId,
            caption: caption
        )
        .id([LampExactID(moduleId), LampExactID(mediaRef.filename)])
    }

    // MARK: - Error View

    @ViewBuilder
    private var errorView: some View {
        VStack(spacing: 8) {
            Image(systemName: mediaRef.type == .image ? "photo" : "waveform")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text(mediaRef.type == .image ? "Failed to load image" : "Failed to load audio")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(height: 200)
        .frame(maxWidth: maxWidth)
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(8)
    }

    // MARK: - Layout Helpers

    /// Width over height, for a picture whose size its book records.
    static func placeholderAspectRatio(of mediaRef: MediaReference) -> CGFloat? {
        guard mediaRef.type == .image, let width = mediaRef.width, let height = mediaRef.height,
              width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }

    private var horizontalAlignment: HorizontalAlignment {
        switch alignment {
        case .left: return .leading
        case .center, .full: return .center
        case .right: return .trailing
        }
    }

    private var frameAlignment: Alignment {
        switch alignment {
        case .left: return .leading
        case .center, .full: return .center
        case .right: return .trailing
        }
    }

    private var maxWidth: CGFloat? {
        switch alignment {
        case .full: return .infinity
        case .left, .right: return 250
        case .center: return 400
        }
    }

    // MARK: - Image Loading

    private var imageID: [LampExactID] { [LampExactID(moduleId), LampExactID(mediaRef.filename)] }

    enum ImageState {
        case loading, failed
        case loaded([LampExactID], UIImage)

        /// A reused row can draw before the new reference's task starts.
        func image(for id: [LampExactID]) -> UIImage? {
            guard case .loaded(let storedID, let image) = self, storedID == id else { return nil }
            return image
        }

        /// Reappearing restarts the task. Keep the same picture at its current height.
        mutating func begin(for id: [LampExactID]) {
            if image(for: id) == nil { self = .loading }
        }

        mutating func finish(for id: [LampExactID], image: UIImage?) {
            if let image {
                self = .loaded(id, image)
            } else if self.image(for: id) == nil {
                self = .failed
            }
        }
    }

    private func loadImage() async {
        imageState.begin(for: imageID)
        let url = await lookup.localOrRemoteURL(for: mediaRef, moduleId: moduleId)
        guard !Task.isCancelled else { return }
        var image: UIImage?
        if let url { image = await ModuleMediaStorage.bookImage(at: url) }
        guard !Task.isCancelled else { return }
        imageState.finish(for: imageID, image: image)
    }
}

/// Audio player component for module media
struct ModuleAudioPlayerView: View {
    let mediaRef: MediaReference
    let moduleId: String
    let caption: String?

    @StateObject private var player = AudioPlayer()
    @Environment(\.moduleMediaLookup) private var lookup

    @State private var loading = LoadState()

    struct LoadState {
        private var task: Task<Void, Never>?
        private var pendingPlay = false

        func showsPause(isPlaying: Bool) -> Bool {
            pendingPlay || isPlaying
        }

        mutating func start(play: Bool, task: Task<Void, Never>) {
            self.task?.cancel()
            self.task = task
            pendingPlay = play
        }

        mutating func cancel() {
            task?.cancel()
            self = LoadState()
        }
    }

    // Look again on tap. The recording may have arrived since the page opened.
    private func load(play: Bool) {
        let task = Task {
            // A cancelled load may finish after a newer tap.
            defer { if !Task.isCancelled { loading = LoadState() } }
            guard let url = await lookup.localOrRemoteURL(for: mediaRef, moduleId: moduleId),
                  !Task.isCancelled, url.isFileURL else { return }
            await player.loadRecording(url)
            guard !Task.isCancelled, play, player.isLoaded(url: url) else { return }
            player.play()
        }
        loading.start(play: play, task: task)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                // Play/Pause button
                Button {
                    if loading.showsPause(isPlaying: player.isPlaying) {
                        loading.cancel()
                        player.pause()
                    } else {
                        load(play: true)
                    }
                } label: {
                    Image(systemName: loading.showsPause(isPlaying: player.isPlaying) ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 44))
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 4) {
                    // Waveform or progress bar
                    if let waveform = mediaRef.waveform, !waveform.isEmpty {
                        WaveformView(samples: waveform, progress: player.progress)
                            .frame(height: 40)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onEnded { value in
                                        let progress = value.location.x / UIScreen.main.bounds.width * 1.2
                                        player.seek(to: max(0, min(1, progress)))
                                    }
                            )
                    } else {
                        ProgressView(value: player.progress)
                            .progressViewStyle(.linear)
                    }

                    // Time display
                    HStack {
                        Text(AudioPlayer.formatTime(player.currentTime))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                        Spacer()
                        Text(AudioPlayer.formatTime(mediaRef.duration ?? player.duration))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }
            }

            if let caption = caption {
                Text(caption)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(12)
        .onAppear { load(play: false) }
        .onDisappear {
            loading.cancel()
            player.pause()
        }
    }
}

/// Full screen image viewer for module media
struct ModuleFullScreenImageView: View {
    let image: UIImage
    let caption: String?
    @Binding var isPresented: Bool

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                scale = lastScale * value
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale < 1.0 {
                                    withAnimation {
                                        scale = 1.0
                                        lastScale = 1.0
                                    }
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                offset = CGSize(
                                    width: lastOffset.width + value.translation.width,
                                    height: lastOffset.height + value.translation.height
                                )
                            }
                            .onEnded { _ in
                                lastOffset = offset
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation {
                            if scale > 1.0 {
                                scale = 1.0
                                lastScale = 1.0
                                offset = .zero
                                lastOffset = .zero
                            } else {
                                scale = 2.0
                                lastScale = 2.0
                            }
                        }
                    }

                if let caption = caption {
                    Text(caption)
                        .font(.caption)
                        .foregroundColor(.white)
                        .padding()
                }
            }

            // Close button
            VStack {
                HStack {
                    Spacer()
                    Button {
                        isPresented = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundColor(.white)
                            .padding()
                    }
                }
                Spacer()
            }
        }
        .statusBar(hidden: true)
    }
}

/// Sheet view for displaying media tapped in commentary/dictionary/notes text
struct ModuleMediaSheet: View {
    let mediaRef: MediaReference
    let moduleId: String
    let caption: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                ModuleMediaView(
                    mediaRef: mediaRef,
                    moduleId: moduleId,
                    caption: caption,
                    alignment: .full
                )
                .padding()
            }
            .navigationTitle(mediaRef.type == .image ? "Image" : "Audio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Preview

#Preview {
    VStack(spacing: 20) {
        ModuleMediaView(
            mediaRef: MediaReference(
                id: "test",
                type: .image,
                filename: "test.jpg",
                mimeType: "image/jpeg"
            ),
            moduleId: "test-module",
            caption: "Test image caption",
            alignment: .center
        )

        ModuleMediaView(
            mediaRef: MediaReference(
                id: "test-audio",
                type: .audio,
                filename: "test.m4a",
                mimeType: "audio/mp4",
                duration: 125.5,
                waveform: (0..<100).map { _ in Float.random(in: 0.1...1.0) }
            ),
            moduleId: "test-module",
            caption: "Test audio caption",
            alignment: .center
        )
    }
    .padding()
}
