import AVFAudio
import LampCore
import LampPresentationUI
import SwiftUI
import UIKit

/// A widescreen slide letterboxes badly on an upright phone — more than half
/// the screen goes to black bands — so the viewer asks for landscape the way a
/// presentation player is expected to, and gives the orientation back on the
/// way out.
///
/// iPad is left alone: it has the room, and it may be sharing the screen with
/// another app, where seizing the orientation would be rude.
@MainActor
private enum DeckViewerOrientation {
    static func requestLandscape() {
        request(.landscape)
    }

    /// Hand the orientation back. Widening the mask alone is not enough: UIKit
    /// only re-evaluates on device motion, so a phone resting on a desk — or
    /// one with rotation lock on — would keep showing the rest of the app
    /// sideways. Ask for upright unless the phone really is being held that way.
    static func release() {
        request(UIDevice.current.orientation.isLandscape ? .allButUpsideDown : .portrait)
        LampBibleAppDelegate.supportedOrientations = .allButUpsideDown
    }

    private static func request(_ orientations: UIInterfaceOrientationMask) {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        // Narrow what the app allows first: a geometry request is granted only
        // within the supported set, and UIKit would otherwise rotate straight
        // back to match the device.
        LampBibleAppDelegate.supportedOrientations = orientations
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations))
        scene.keyWindow?.rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

/// Reads a deck one slide at a time.
///
/// Hidden slides are skipped, as they are in the Mac presenter, so what the
/// room would see is what this shows. The slide keeps its authored aspect ratio
/// and letterboxes rather than reflowing — a deck read on a phone should look
/// like the deck, not like a web page.
///
/// It moves as the Mac presenter does: a swipe is a click, bringing a
/// slide's next part or the next slide, and slides dissolve into each other
/// rather than sliding past, with nothing moving under Reduce Motion.
struct DeckViewerView: View {
    let deck: LampPresentationDeck
    var store: LampPresentationDeckStore = PresentationDeckStorage.shared.syncedStore

    @Environment(\.dismiss) private var dismiss

    /// The slide on screen and how far into its reveal; see
    /// `LampPresentationPosition` for what a click does.
    @State private var position = LampPresentationPosition()
    /// Counts changes of slide, so the slide arriving is always drawn above
    /// the one leaving.
    @State private var slideLayer = 0
    /// Where the deck opens; the library's outline can open it partway.
    var initialIndex = 0
    @State private var didApplyInitialIndex = false
    @State private var showsChrome = true
    @State private var showsNotes = false
    @State private var showsSlideList = false
    /// Whether the slide list covers the slide: from when it is asked for
    /// until it has gone, its dismissal included, so the slide's clip
    /// doesn't go on behind a sheet still on its way down (Codex, round 1).
    @State private var slideListCovers = false
    /// Whether the slide's clip is paused; see `move(to:)` for when a pause
    /// holds.
    @State private var isClipPaused = false
    /// Whether the slide's clip has been reached and can play here, so a
    /// pause control is worth showing; read as the position changes rather
    /// than as the body draws, since it looks for a file.
    @State private var clipIsPlayable = false
    /// Whether this viewer set the audio session playing for a clip, so it
    /// gives it back when the clip is left.
    @State private var holdsAudioSession = false

    private var slides: [LampPresentationSlide] {
        deck.slides.filter { !$0.isHidden }
    }

    private var index: Int { position.slide }

    private var currentSlide: LampPresentationSlide? {
        slides.indices.contains(index) ? slides[index] : nil
    }

    private var currentNotes: String? {
        let notes = currentSlide?.speakerNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        return notes?.isEmpty == false ? notes : nil
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = ChromeLayout(
                screen: proxy.size,
                safeArea: proxy.safeAreaInsets,
                slideRatio: deck.aspectRatio.ratio
            )
            ZStack {
                Color.black

                if slides.isEmpty {
                    ContentUnavailableView(
                        "Nothing to Show",
                        systemImage: "rectangle.on.rectangle.slash",
                        description: Text("Every slide in this deck is hidden.")
                    )
                    .foregroundStyle(.white)
                    .overlay(alignment: .topLeading) {
                        closeButton.padding(.leading, max(proxy.safeAreaInsets.leading, 16)).padding(.top, 12)
                    }
                } else {
                    // One stage in either layout, so a window resized across
                    // the two doesn't restart a slide's video or drift.
                    //
                    // No room beside the slide: the bar insets it rather than
                    // floating over it, since an overlay would hide the one
                    // line most worth reading, the slide's title.
                    slideStage
                        .safeAreaInset(edge: .top, spacing: 0) {
                            if showsChrome && !layout.usesSideBands {
                                chromeBar.transition(.opacity)
                            }
                        }
                    // A widescreen slide on a phone held sideways leaves a band
                    // of black either side. The controls live there, so the
                    // slide keeps the full height of the screen and nothing is
                    // laid over it.
                    if showsChrome && layout.usesSideBands {
                        sideBandChrome(layout)
                            .transition(.opacity)
                    }
                }
            }
        }
        // Measured edge to edge: the black bands beside the slide run into
        // the rounded corners and the sensor housing, and the controls are
        // placed within them clear of both.
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(showsChrome ? .automatic : .hidden)
        .background { LinkedSheetHost() }
        .lampSheet(isPresented: $showsNotes) { notesSheet }
        .lampSheet(isPresented: $showsSlideList, onDismiss: { slideListCovers = false }) { slideListSheet }
        .onChange(of: showsSlideList) { _, shows in
            if shows { slideListCovers = true }
        }
        .onAppear {
            DeckViewerOrientation.requestLandscape()
            if !didApplyInitialIndex {
                didApplyInitialIndex = true
                position = LampPresentationPosition(slide: min(max(initialIndex, 0), max(slides.count - 1, 0)))
            }
            clipIsPlayable = clipReached(at: position) && clipCanPlay(at: position)
        }
        // A streamed clip's page sets its own session as it plays, and holds
        // none when there's no connection to play it.
        // A clip's file can arrive while the deck is open, downloaded by a
        // sync running meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: .presentationDecksDidChange)) { _ in
            clipIsPlayable = clipReached(at: position) && clipCanPlay(at: position)
        }
        .onChange(of: clipIsPlayable && currentClipIsFile) { _, fileClip in
            holdAudioSession(fileClip)
        }
        .onDisappear {
            DeckViewerOrientation.release()
            holdAudioSession(false)
        }
    }

    /// Where the controls go: beside the slide when the black bands either
    /// side are wide enough for a button, otherwise in a bar above it.
    private struct ChromeLayout {
        let screen: CGSize
        let safeArea: EdgeInsets
        let slideRatio: CGFloat

        /// The slide at the screen's full height.
        var slideWidth: CGFloat { screen.height * slideRatio }
        var bandWidth: CGFloat { (screen.width - slideWidth) / 2 }
        var usesSideBands: Bool { bandWidth >= DeckViewerView.controlSize + 16 }
    }

    static let controlSize: CGFloat = 44

    // MARK: - Slides

    private var slideStage: some View {
        ZStack {
            if let currentSlide {
                LampPresentationSlideCanvas(slide: currentSlide, deck: deck, store: store)
                    .revealed(atStep: position.step)
                    // Shown to the room: a picture set to drift does, a
                    // video plays in its picture's place, and a clip plays at
                    // its step. Under the slide list, which covers it, the
                    // video stops and the clip holds where it is.
                    .presenting(clipPaused: isClipPaused, covered: showsSlideList || slideListCovers)
                    .aspectRatio(deck.aspectRatio.ratio, contentMode: .fit)
                    // The slide's own ground stays inside the slide, rather
                    // than spilling into the home indicator's margin.
                    .clipped()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // One view per slide, so a change of slide is the old one
                    // giving way to the new, while a step within it fades its
                    // parts in. The arriving slide fades in over the one
                    // leaving, which stays whole beneath it until it has gone:
                    // both fading at once dimmed the screen midway.
                    .id(currentSlide.id)
                    .transition(.lampSlide)
                    .zIndex(Double(slideLayer) + 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .contentShape(Rectangle())
        // Across the slide, forward or back; a mostly upright drag is no
        // click at all.
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { drag in
                    let across = drag.predictedEndTranslation.width
                    guard abs(across) >= 60, abs(drag.translation.width) > abs(drag.translation.height) else { return }
                    if across < 0 { advance() } else { retreat() }
                }
        )
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { showsChrome.toggle() }
        }
        // VoiceOver's three-finger swipe, which the pager this replaced had.
        .accessibilityScrollAction { edge in
            switch edge {
            case .trailing, .bottom: advance()
            case .leading, .top: retreat()
            }
        }
    }

    private func advance() {
        guard var next = position.advanced(in: slides) else { return }
        // A clip that can't play here has nothing to show at its own step.
        if isUnplayableClipStep(next) {
            guard let beyond = next.advanced(in: slides) else { return }
            next = beyond
        }
        move(to: next)
    }

    private func retreat() {
        guard var previous = position.retreated(in: slides) else { return }
        if isUnplayableClipStep(previous), let before = previous.retreated(in: slides) {
            previous = before
        }
        move(to: previous)
    }

    private var currentClipIsFile: Bool {
        if case .file = currentSlide?.playedClip?.clip?.origin { return true }
        return false
    }

    /// Whether `position` is the click that starts its slide's clip, where
    /// that clip can't play here: a file not downloaded to this device.
    private func isUnplayableClipStep(_ position: LampPresentationPosition) -> Bool {
        guard position.step > 0, slides.indices.contains(position.slide) else { return false }
        let slide = slides[position.slide]
        guard let block = slide.playedClip, block.clip?.starts != .arrival else { return false }
        return slide.revealPlan.isPlaying(block, atStep: position.step)
            && !slide.revealPlan.isPlaying(block, atStep: position.step - 1)
            && !clipCanPlay(at: position)
    }

    /// A clip is heard though the phone is set to silent, as a video
    /// player's is; the session goes back once the clip is left.
    private func holdAudioSession(_ hold: Bool) {
        guard hold != holdsAudioSession else { return }
        holdsAudioSession = hold
        let session = AVAudioSession.sharedInstance()
        if hold {
            try? session.setCategory(.playback, mode: .moviePlayback)
            try? session.setActive(true)
        } else {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    /// Moves to `next` the way the deck asks, as every presenter does: a part
    /// fades in, a slide dissolves into the next unless the deck cuts, and
    /// nothing moves at all with Reduce Motion on, read at the moment of the
    /// move.
    private func move(to next: LampPresentationPosition) {
        let changesSlide = next.slide != position.slide
        let animation = (deck.transition ?? .dissolve).animation(
            changesSlide: changesSlide,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        withAnimation(animation) {
            if changesSlide { slideLayer += 1 }
            position = next
        }
        // A pause holds while the clip is still the one playing: revealing
        // more of its slide keeps it, and a new slide, or a step back before
        // the clip, starts afresh.
        let clipStillPlaying = !changesSlide && clipReached(at: next)
        if !clipStillPlaying { isClipPaused = false }
        clipIsPlayable = clipReached(at: next) && clipCanPlay(at: next)
    }

    /// Whether the presenter has come to the clip of `position`'s slide.
    private func clipReached(at position: LampPresentationPosition) -> Bool {
        guard slides.indices.contains(position.slide) else { return false }
        let slide = slides[position.slide]
        guard let block = slide.playedClip else { return false }
        return slide.revealPlan.isPlaying(block, atStep: position.step)
    }

    /// Whether `position`'s clip can play here: streamed, or a file this
    /// device downloaded. Otherwise the slide shows the picture's still.
    private func clipCanPlay(at position: LampPresentationPosition) -> Bool {
        guard slides.indices.contains(position.slide),
              let clip = slides[position.slide].playedClip?.clip else { return false }
        switch clip.origin {
        case .file(let path):
            // Found as the canvas finds it.
            return store.assetURL(forAssetPath: path).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        case .youtube, .vimeo:
            return true
        case .unplayable:
            return false
        }
    }

    // MARK: - Chrome

    /// Close at the top of the left band; the slide list, presenter notes and
    /// the position at the right, as a player keeps them out of the picture.
    private func sideBandChrome(_ layout: ChromeLayout) -> some View {
        HStack(spacing: 0) {
            VStack {
                closeButton
                Spacer()
            }
            .frame(width: layout.bandWidth)

            Spacer(minLength: 0)

            VStack(spacing: 12) {
                slideListButton
                if currentNotes != nil {
                    notesButton
                }
                if clipIsPlayable {
                    clipButton
                }
                Spacer()
                positionLabel
                    .padding(.bottom, 4)
            }
            .frame(width: layout.bandWidth)
        }
        .padding(.vertical, 22)
    }

    private var chromeBar: some View {
        HStack(spacing: 14) {
            closeButton

            VStack(alignment: .leading, spacing: 1) {
                Text(deck.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if !slides.isEmpty {
                    Text("Slide \(index + 1) of \(slides.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(.white)

            Spacer(minLength: 0)

            if clipIsPlayable {
                clipButton
            }
            if currentNotes != nil {
                notesButton
            }
            slideListButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.body.weight(.semibold))
                .frame(width: Self.controlSize, height: Self.controlSize)
        }
        .foregroundStyle(.white)
        .deckControlSurface()
        .accessibilityLabel("Close deck")
    }

    private var slideListButton: some View {
        Button {
            showsSlideList = true
        } label: {
            Image(systemName: "square.grid.2x2")
                .font(.body.weight(.semibold))
                .frame(width: Self.controlSize, height: Self.controlSize)
        }
        .foregroundStyle(.white)
        .deckControlSurface()
        .accessibilityLabel("Choose slide")
        .disabled(slides.isEmpty)
    }

    private var notesButton: some View {
        Button {
            showsNotes = true
        } label: {
            Image(systemName: "text.bubble")
                .font(.body.weight(.semibold))
                .frame(width: Self.controlSize, height: Self.controlSize)
        }
        .foregroundStyle(.white)
        .deckControlSurface()
        .accessibilityLabel("Presenter notes")
    }

    /// Pauses and plays the slide's clip, once it has been reached.
    private var clipButton: some View {
        Button {
            isClipPaused.toggle()
        } label: {
            Image(systemName: isClipPaused ? "play.fill" : "pause.fill")
                .font(.body.weight(.semibold))
                .frame(width: Self.controlSize, height: Self.controlSize)
                .contentTransition(.symbolEffect(.replace))
        }
        .foregroundStyle(.white)
        .deckControlSurface()
        .accessibilityLabel(isClipPaused ? "Play clip" : "Pause clip")
    }

    /// The slide's place in the deck as a ring filling round, with the number
    /// inside and the count under it. It is a control: a tap opens the slide
    /// list.
    private var positionLabel: some View {
        Button {
            showsSlideList = true
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .stroke(.white.opacity(0.22), lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: CGFloat(index + 1) / CGFloat(max(slides.count, 1)))
                        .stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(index + 1)")
                        .font(.headline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.7)
                }
                .frame(width: Self.controlSize, height: Self.controlSize)
                .animation(.easeOut(duration: 0.25), value: index)
                Text("of \(slides.count)")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Slide \(index + 1) of \(slides.count)")
        .accessibilityHint("Opens the list of slides")
    }

    // MARK: - Sheets

    private var notesSheet: some View {
        NavigationStack {
            ScrollView {
                Text(currentNotes ?? "")
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding()
            }
            .navigationTitle("Presenter Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showsNotes = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var slideListSheet: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 148), spacing: 14)],
                    spacing: 14
                ) {
                    ForEach(Array(slides.enumerated()), id: \.element.id) { slideIndex, slide in
                        Button {
                            // A jump lands on the slide's start.
                            move(to: LampPresentationPosition(slide: slideIndex))
                            showsSlideList = false
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                // Each slide as a picture its canvas drew
                                // once and kept: drawn live, a deck of photos
                                // hitched for 5.6 s of 40 s of scrolling on an
                                // iPhone 16.
                                LampSlidePicture(slide: slide, deck: deck, store: store)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7)
                                        .strokeBorder(
                                            slideIndex == index ? Color.accentColor : Color.clear,
                                            lineWidth: 3
                                        )
                                }
                                Text("\(slideIndex + 1). \(slide.displayTitle)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
            // The slides not on screen yet drawn while the list is still,
            // so a slide scrolled to shows its picture at once.
            .lampSlidePicturesDrawnAhead(slides)
            .navigationTitle(deck.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showsSlideList = false }
                }
            }
        }
    }
}

extension DeckViewerView {
    /// Opens a stored deck, its images resolved wherever it was kept.
    init(entry: PresentationDeckEntry, startingAt initialIndex: Int = 0) {
        self.init(deck: entry.deck, store: PresentationDeckStorage.shared.store(for: entry), initialIndex: initialIndex)
    }
}

private extension View {
    /// Liquid Glass where the OS has it; the app still ships to iOS 17, which
    /// gets a dark material in the same circle.
    @ViewBuilder
    func deckControlSurface() -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: Circle())
        } else {
            background(.ultraThinMaterial, in: Circle())
        }
    }
}
