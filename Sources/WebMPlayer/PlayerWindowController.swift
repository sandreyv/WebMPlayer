import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebMPlayerCore

@MainActor
final class PlayerWindowController: NSObject, NSWindowDelegate {
    private let engine = MpvPlaybackEngine()
    private let scrubEngine = TrackpadScrubEngine()
    private let scrubFrameCache = ScrubFrameCache()
    private let recentsKey = "WebMPlayer.recentPaths"
    private let recentBookmarksKey = "WebMPlayer.recentBookmarks"
    private let maxRecentCount = 8

    private(set) var currentURL: URL?
    private var recentURLs: [URL] = []
    private var activeSecurityScopedURL: URL?
    private var window: NSWindow!
    private let videoView = MpvRenderView()
    /// Dense scrub strip overlay (QuickTime-style); cleared and deleted with the cache session.
    private let scrubPreviewView = ScrubPreviewCanvas()
    private let emptyStateView = NSView()
    private let progress = NSProgressIndicator()
    private let titleLabel = NSTextField(labelWithString: "Drop a video here")
    private let openButton = NSButton(title: "Open Video", target: nil, action: nil)
    private let controlsOverlay = PlaybackControlsOverlayView()
    private let muteButton = ScrollForwardingButton()
    private let volumeSlider = ScrollForwardingSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let timelineSlider = TimelineSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let elapsedTimeLabel = NSTextField(labelWithString: "00:00")
    private let durationLabel = NSTextField(labelWithString: "00:00")
    private let playPauseButton = ScrollForwardingButton()
    private let captureFrameButton = ScrollForwardingButton()
    private let temporalRestoreButton = ScrollForwardingButton()
    private let speedPopup = ScrollForwardingPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = NSTextField(labelWithString: "")
    private let temporalProgressIndicator = NSProgressIndicator()
    private var hideControlsWorkItem: DispatchWorkItem?
    private var hideStatusWorkItem: DispatchWorkItem?
    private var videoRotationAccumulator: CGFloat = 0
    private var timelineUpdateTimer: Timer?
    private var isTimelineTracking = false
    private var wasPlayingBeforeTimelineScrub = false
    private var scrubCacheBuildToken: URL?
    /// The scrub cache waits for mpv's first frame (size, frame rate, colours), not for three tries
    /// in 2.5 s: a file on a slow disk got no cache at all (report item 32).
    private var scrubCacheWaitStartedAt: Date?
    private var scrubCacheFirstFrameAt: Date?
    /// The open result of the current file is already handled (report items 4, 20, 38).
    private var loadOutcomeShown = false
    /// Grow with each show: a fade that ends after a new show must not hide it (report item 6).
    private var controlsShowGeneration: UInt64 = 0
    private var statusGeneration: UInt64 = 0
    /// The speed list is open: the panel must not fade under it (report item 37).
    private var isSpeedMenuOpen = false
    private var timelineLandingCount: UInt64 = 0
    private var hasShownWindow = false
    private var keyMonitor: Any?
    private var temporalRestorationRunID: UUID?
    private var temporalCancellation: EnhancementCancellation?
    private var temporalRestorationOutputURL: URL?
    private var temporalRestorationSourceURL: URL?
    private var temporalProgressFraction = 0.0
    private var temporalProgressStage = ""
    private let speeds: [(title: String, value: Double)] = [
        ("0.01x", 0.01),
        ("0.05x", 0.05),
        ("0.10x", 0.10),
        ("0.25x", 0.25),
        ("0.50x", 0.50),
        ("1x", 1.0),
        ("1.5x", 1.5),
        ("2x", 2.0),
        ("4x", 4.0),
        ("8x", 8.0),
        ("16x", 16.0)
    ]

    override init() {
        super.init()
        ScrubFrameCache.purgeOrphanSessions()
        scrubEngine.playbackEngine = engine
        scrubEngine.previewImageProvider = { [weak self] time in
            self?.scrubFrameCache.image(at: time)
        }
        scrubEngine.onPreviewImage = { [weak self] image in
            guard let self else { return }
            if let image {
                self.showScrubPreview(image)
            } else {
                self.hideScrubPreview()
            }
        }
        scrubEngine.onDisplayTimeChanged = { [weak self] in
            self?.updateTimeline()
        }
        scrubEngine.onLanding = { [weak self] landing in
            self?.handleScrubLanding(landing)
        }
        recentURLs = loadRecents()
        createWindow()
        installKeyMonitor()
        showEmptyState()
    }

    func showWindow() {
        // Centre only the first time: the next file from Finder used to pull a moved window back
        // to the centre (report item 7).
        if !hasShownWindow {
            window.center()
            hasShownWindow = true
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func uiSmokeTestPayload() -> [String: String] {
        let playIsWired = playPauseButton.superview != nil &&
            playPauseButton.action == #selector(togglePlayPausePressed)
        let captureIsWired = captureFrameButton.superview != nil &&
            captureFrameButton.action == #selector(captureCurrentFramePressed)
        let openIsWired = openButton.superview != nil &&
            openButton.action == #selector(openButtonPressed)
        let timelineIsAttached = timelineSlider.superview != nil
        let startsEmpty = !emptyStateView.isHidden && statusLabel.isHidden
        let buttonIsAttached = temporalRestoreButton.superview != nil
        let buttonIsVisible = !temporalRestoreButton.isHidden
        let buttonTitleMatches = temporalRestoreButton.title == "Exact Frame 4x"
        let buttonIsWired = temporalRestoreButton.action == #selector(restoreCurrentFrameTemporallyPressed)
        let helpDescribesPipeline = temporalRestoreButton.toolTip?.contains(
            "adaptive neighboring frames, central fallback, exact crop, and source-locked 4x"
        ) == true
        let progressIsAttached = temporalProgressIndicator.superview != nil
        let progressIsDeterminate = !temporalProgressIndicator.isIndeterminate &&
            temporalProgressIndicator.minValue == 0 &&
            temporalProgressIndicator.maxValue == 100
        let progressStartsHidden = temporalProgressIndicator.isHidden
        showTemporalRestorationProgress(stage: "UI smoke stage", progress: 0.42)
        let progressUpdates = !temporalProgressIndicator.isHidden &&
            abs(temporalProgressIndicator.doubleValue - 42) < 0.001 &&
            statusLabel.stringValue.contains("UI smoke stage") &&
            statusLabel.stringValue.contains("42%")
        hideStatusImmediately()
        let runtimeIsInstalled = TemporalFrameRestorer.default.isInstalled
        let passed = playIsWired &&
            captureIsWired &&
            openIsWired &&
            timelineIsAttached &&
            startsEmpty &&
            buttonIsAttached &&
            buttonIsVisible &&
            buttonTitleMatches &&
            buttonIsWired &&
            helpDescribesPipeline &&
            progressIsAttached &&
            progressIsDeterminate &&
            progressStartsHidden &&
            progressUpdates &&
            runtimeIsInstalled

        return [
            "owner": "WebM Player",
            "passed": String(passed),
            "playPauseWired": String(playIsWired),
            "captureFrameWired": String(captureIsWired),
            "openButtonWired": String(openIsWired),
            "timelineAttached": String(timelineIsAttached),
            "startsWithEmptyState": String(startsEmpty),
            "buttonAttached": String(buttonIsAttached),
            "buttonVisible": String(buttonIsVisible),
            "buttonTitle": temporalRestoreButton.title,
            "buttonAction": temporalRestoreButton.action.map(NSStringFromSelector) ?? "",
            "buttonHelp": temporalRestoreButton.toolTip ?? "",
            "progressAttached": String(progressIsAttached),
            "progressDeterminate": String(progressIsDeterminate),
            "progressStartsHidden": String(progressStartsHidden),
            "progressUpdates": String(progressUpdates),
            "progressMinimum": String(temporalProgressIndicator.minValue),
            "progressMaximum": String(temporalProgressIndicator.maxValue),
            "temporalRuntimeInstalled": String(runtimeIsInstalled)
        ]
    }

    func open(_ requestedURL: URL) {
        let url = resolvedBookmarkedURL(for: requestedURL) ?? requestedURL

        // Check the new file before stopping the current one: a photo dropped by mistake stopped
        // the clock and wiped the scrub cache of the video that kept playing (report item 12).
        guard SupportedVideoFile.canOpen(url) else {
            showAlert(SupportedVideoFile.rejectionMessage(for: url))
            return
        }
        let probeAccess = url.startAccessingSecurityScopedResource()
        let fileExists = FileManager.default.fileExists(atPath: url.path)
        if probeAccess {
            url.stopAccessingSecurityScopedResource()
        }
        guard fileExists else {
            forgetRecentIfMissing(requestedURL)
            showAlert("File not found: \(url.path)")
            return
        }

        cancelTemporalRestoration()
        stopTimelineUpdates()
        scrubEngine.cancel()
        hideScrubPreview()
        scrubCacheBuildToken = nil
        scrubFrameCache.purge()
        stopAccessingCurrentFile()
        startAccessingCurrentFile(url)
        loadOutcomeShown = false

        currentURL = url
        remember(url)
        window.title = SupportedVideoFile.displayName(for: url)
        showLoadingState()

        do {
            try engine.play(url, in: videoView)
            showPlaybackState()
            startScrubCacheBuild(for: url)
        } catch {
            currentURL = nil
            stopAccessingCurrentFile()
            stopTimelineUpdates()
            engine.stop()
            scrubFrameCache.purge()
            window.title = "WebM Player"
            showEmptyState()
            showAlert(error.localizedDescription)
        }
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Open Video"
        panel.prompt = "Open"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = Self.supportedVideoTypes

        if panel.runModal() == .OK, let url = panel.url {
            open(url)
        }
    }

    func stopPlayback() {
        cancelTemporalRestoration()
        stopTimelineUpdates()
        scrubEngine.cancel()
        hideScrubPreview()
        scrubFrameCache.purge()
        engine.stop()
        currentURL = nil
        stopAccessingCurrentFile()
        window.title = "WebM Player"
        showEmptyState()
    }

    func revealCurrentFile() {
        guard let currentURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([currentURL])
    }

    func tearDown() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        cancelTemporalRestoration()
        stopTimelineUpdates()
        scrubEngine.cancel()
        hideScrubPreview()
        // Only the quitting player comes here: the cache must not outlive it (report 15.12, item 7).
        scrubFrameCache.purgeBeforeQuit()
        engine.destroy()
        stopAccessingCurrentFile()
    }

    func terminateNow() {
        tearDown()
        NSApp.terminate(nil)
    }

    func closeWindow() {
        window.performClose(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelTemporalRestoration()
        stopTimelineUpdates()
        scrubEngine.cancel()
        hideScrubPreview()
        scrubFrameCache.purge()
        engine.stop()
        currentURL = nil
        stopAccessingCurrentFile()
        return true
    }

    private func createWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "WebM Player"
        window.identifier = NSUserInterfaceItemIdentifier("player")
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = false
        window.backgroundColor = .black
        window.minSize = NSSize(width: 560, height: 360)
        window.acceptsMouseMovedEvents = true

        let root = DragReceiverView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        root.onFileDropped = { [weak self] url in
            self?.open(url)
        }
        root.onMouseMoved = { [weak self] in
            self?.showControlsTemporarily()
        }
        root.onMagnify = { [weak self] magnification in
            guard let self else { return }
            self.engine.magnify(by: magnification)
            self.syncScrubPreviewTransform()
            self.showControlsTemporarily()
        }
        root.onScroll = { [weak self] deltaX, deltaY, phase, momentumPhase, location in
            self?.handleTrackpadScroll(
                deltaX: deltaX,
                deltaY: deltaY,
                phase: phase,
                momentumPhase: momentumPhase,
                location: location
            )
        }
        videoView.onScroll = { [weak self, weak root] event in
            guard let root else { return }
            self?.handleTrackpadScroll(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                location: root.convert(event.locationInWindow, from: nil)
            )
        }
        videoView.onMagnify = { [weak self] magnification in
            guard let self else { return }
            self.engine.magnify(by: magnification)
            self.syncScrubPreviewTransform()
            self.showControlsTemporarily()
        }
        videoView.onRotation = { [weak self] rotation, phase in
            self?.handleVideoRotation(rotation: rotation, phase: phase)
        }
        controlsOverlay.onScroll = { [weak self, weak root] event in
            guard let root else { return }
            self?.handleTrackpadScroll(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                location: root.convert(event.locationInWindow, from: nil)
            )
        }
        let controlScrollForwarder: (NSEvent) -> Void = { [weak self, weak root] event in
            guard let root else { return }
            self?.handleTrackpadScroll(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                location: root.convert(event.locationInWindow, from: nil)
            )
        }
        for button in [muteButton, playPauseButton, captureFrameButton, temporalRestoreButton] {
            button.onScroll = controlScrollForwarder
        }
        volumeSlider.onScroll = controlScrollForwarder
        speedPopup.onScroll = controlScrollForwarder
        timelineSlider.onScroll = { [weak self, weak root] event in
            guard let root else { return }
            self?.handleTrackpadScroll(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                location: root.convert(event.locationInWindow, from: nil)
            )
        }
        root.onRotationStep = { [weak self] degrees in
            // AppKit counts a twist counter-clockwise, mpv turns clockwise (report item 23).
            self?.engine.rotateVideo(by: -degrees)
            self?.showControlsTemporarily()
        }

        videoView.translatesAutoresizingMaskIntoConstraints = false
        // Keep OpenGL view non-layer-backed so pause+seek redraws actually reach the screen.
        videoView.wantsLayer = false
        root.addSubview(videoView)

        scrubPreviewView.translatesAutoresizingMaskIntoConstraints = false
        scrubPreviewView.isHidden = true
        root.addSubview(scrubPreviewView)

        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        emptyStateView.wantsLayer = true
        emptyStateView.layer?.backgroundColor = NSColor.black.cgColor
        root.addSubview(emptyStateView)

        controlsOverlay.translatesAutoresizingMaskIntoConstraints = false
        controlsOverlay.wantsLayer = true
        controlsOverlay.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        controlsOverlay.layer?.cornerRadius = 18
        controlsOverlay.layer?.masksToBounds = true
        controlsOverlay.alphaValue = 0
        controlsOverlay.isHidden = true
        root.addSubview(controlsOverlay)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        statusLabel.textColor = .white.withAlphaComponent(0.92)
        statusLabel.alignment = .center
        statusLabel.usesSingleLineMode = false
        statusLabel.cell?.wraps = true
        statusLabel.cell?.isScrollable = false
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 4
        statusLabel.isHidden = true
        statusLabel.wantsLayer = true
        statusLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        statusLabel.layer?.cornerRadius = 9
        statusLabel.layer?.masksToBounds = true
        root.addSubview(statusLabel)

        temporalProgressIndicator.translatesAutoresizingMaskIntoConstraints = false
        temporalProgressIndicator.style = .bar
        temporalProgressIndicator.isIndeterminate = false
        temporalProgressIndicator.minValue = 0
        temporalProgressIndicator.maxValue = 100
        temporalProgressIndicator.doubleValue = 0
        temporalProgressIndicator.controlSize = .small
        temporalProgressIndicator.isHidden = true
        temporalProgressIndicator.setAccessibilityLabel("Exact Frame 4x progress")
        root.addSubview(temporalProgressIndicator)

        window.contentView = root

        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: root.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            // Pin to root (not videoView): hiding NSOpenGLView must not disturb scrub geometry.
            scrubPreviewView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrubPreviewView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrubPreviewView.topAnchor.constraint(equalTo: root.topAnchor),
            scrubPreviewView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            emptyStateView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            emptyStateView.topAnchor.constraint(equalTo: root.topAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            controlsOverlay.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            controlsOverlay.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -30),

            statusLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            statusLabel.bottomAnchor.constraint(equalTo: temporalProgressIndicator.topAnchor, constant: 8),
            statusLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 190),
            // A long message wraps inside the window instead of running past both edges (item 30).
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -40),
            statusLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),

            temporalProgressIndicator.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            temporalProgressIndicator.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -100),
            temporalProgressIndicator.widthAnchor.constraint(equalToConstant: 360),
            temporalProgressIndicator.heightAnchor.constraint(equalToConstant: 8)
        ])

        buildEmptyState()
        buildControls()
        // The panel keeps its width: a narrower window cut off the speaker on the left and the speed
        // list on the right (report item 17: panel 628 points, window allowed down to 560).
        controlsOverlay.layoutSubtreeIfNeeded()
        let panelWidth = ceil(controlsOverlay.fittingSize.width)
        window.minSize = NSSize(width: max(560, panelWidth + 24), height: 360)
    }

    private func buildEmptyState() {
        let icon = NSImageView(image: NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: nil) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 74, weight: .regular)
        icon.contentTintColor = .white.withAlphaComponent(0.72)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 22, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.alignment = .center

        openButton.target = self
        openButton.action = #selector(openButtonPressed)
        openButton.translatesAutoresizingMaskIntoConstraints = false
        openButton.bezelStyle = .rounded
        openButton.controlSize = .large

        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.style = .spinning
        progress.controlSize = .large
        progress.isDisplayedWhenStopped = false

        let stack = NSStackView(views: [icon, progress, titleLabel, openButton])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        emptyStateView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor)
        ])
    }

    /// Populates File -> Open Recent with previously opened videos
    /// (report item 19): this list was built and never called. Missing files are pruned on open
    /// (report 15.12, item 13), except paths on currently unmounted external volumes.
    func fillRecentMenu(_ menu: NSMenu) {
        pruneMissingRecents()
        menu.removeAllItems()
        for url in recentURLs {
            let item = NSMenuItem(title: SupportedVideoFile.displayName(for: url), action: #selector(openRecent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.toolTip = url.path
            menu.addItem(item)
        }
        if recentURLs.isEmpty {
            let empty = NSMenuItem(title: "No Recent Videos", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: "Clear Menu", action: #selector(clearRecents(_:)), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    @objc private func clearRecents(_ sender: Any?) {
        recentURLs.removeAll()
        UserDefaults.standard.removeObject(forKey: recentsKey)
        UserDefaults.standard.removeObject(forKey: recentBookmarksKey)
    }

    private func showEmptyState() {
        stopTimelineUpdates()
        hideControlsImmediately()
        hideStatusImmediately()
        emptyStateView.isHidden = false
        progress.stopAnimation(nil)
        titleLabel.stringValue = "Drop a video here"
        openButton.isHidden = false
    }

    private func showLoadingState() {
        hideControlsImmediately()
        hideStatusImmediately()
        emptyStateView.isHidden = false
        titleLabel.stringValue = "Opening video"
        openButton.isHidden = true
        progress.startAnimation(nil)
    }

    private func showPlaybackState() {
        progress.stopAnimation(nil)
        emptyStateView.isHidden = true
        updatePlayPauseButton()
        volumeSlider.doubleValue = engine.volume
        updateMuteButton()
        startTimelineUpdates()
        updateTimeline()
        showControlsTemporarily()
    }

    private func showTemporalRestorationProgress(stage: String? = nil, progress: Double? = nil) {
        hideStatusWorkItem?.cancel()
        hideStatusWorkItem = nil
        statusGeneration &+= 1
        if let stage, !stage.isEmpty {
            temporalProgressStage = stage
        }
        if let progress {
            let clamped = min(max(progress, 0), 1)
            temporalProgressFraction = max(temporalProgressFraction, clamped)
        }
        let percent = Int((temporalProgressFraction * 100).rounded())
        let stageText = temporalProgressStage.isEmpty ? "Processing exact frame" : temporalProgressStage
        statusLabel.stringValue = "  \(stageText) — \(percent)%  "
        statusLabel.isHidden = false
        statusLabel.alphaValue = 1
        temporalProgressIndicator.doubleValue = temporalProgressFraction * 100
        temporalProgressIndicator.setAccessibilityValue("\(percent)%")
        temporalProgressIndicator.isHidden = false
    }

    private func hideTemporalProgressIndicator(reset: Bool) {
        temporalProgressIndicator.isHidden = true
        if reset {
            temporalProgressFraction = 0
            temporalProgressStage = ""
            temporalProgressIndicator.doubleValue = 0
            temporalProgressIndicator.setAccessibilityValue("0%")
        }
    }

    private func showStatus(_ message: String, autoHide: Bool) {
        hideStatusWorkItem?.cancel()
        hideTemporalProgressIndicator(reset: true)
        statusGeneration &+= 1
        statusLabel.preferredMaxLayoutWidth = max(190, (statusLabel.superview?.bounds.width ?? 640) - 40)
        statusLabel.stringValue = "  \(message)  "
        statusLabel.isHidden = false
        statusLabel.alphaValue = 1

        guard autoHide else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.hideStatus()
        }
        hideStatusWorkItem = workItem
        // About 15 characters a second, from 2 to 10 s: a long message went out after 2 s (item 30).
        let seconds = min(max(2.0, Double(message.count) / 15.0), 10.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: workItem)
    }

    private func hideStatus() {
        let generation = statusGeneration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            statusLabel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                // A new message that came during the fade stays (report item 6).
                guard let self, self.statusGeneration == generation else { return }
                self.statusLabel.isHidden = true
            }
        }
    }

    private func hideStatusImmediately() {
        hideStatusWorkItem?.cancel()
        hideStatusWorkItem = nil
        hideTemporalProgressIndicator(reset: true)
        statusLabel.alphaValue = 0
        statusLabel.isHidden = true
    }

    private func remember(_ url: URL) {
        recentURLs.removeAll { $0 == url }
        recentURLs.insert(url, at: 0)
        recentURLs = Array(recentURLs.prefix(maxRecentCount))
        UserDefaults.standard.set(recentURLs.map(\.path), forKey: recentsKey)

        if let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            var bookmarks = loadRecentBookmarks()
            bookmarks[url.path] = bookmark
            bookmarks = bookmarks.filter { path, _ in
                recentURLs.contains { $0.path == path }
            }
            UserDefaults.standard.set(bookmarks, forKey: recentBookmarksKey)
        }
    }

    private func loadRecents() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: recentsKey) ?? []
        let urls = paths.map(URL.init(fileURLWithPath:))
        return filterPresentRecents(urls, persistIfChanged: true)
    }

    private func pruneMissingRecents() {
        recentURLs = filterPresentRecents(recentURLs, persistIfChanged: true)
    }

    private func forgetRecentIfMissing(_ url: URL) {
        guard !Self.isOnUnmountedVolume(url) else { return }
        let before = recentURLs.count
        recentURLs.removeAll { $0.path == url.path }
        if recentURLs.count != before {
            persistRecents()
        }
    }

    private func filterPresentRecents(_ urls: [URL], persistIfChanged: Bool) -> [URL] {
        var kept: [URL] = []
        var changed = false
        for url in urls {
            if Self.isOnUnmountedVolume(url) {
                kept.append(url)
                continue
            }
            let resolved = resolvedBookmarkedURL(for: url) ?? url
            let accessed = resolved.startAccessingSecurityScopedResource()
            let exists = FileManager.default.fileExists(atPath: resolved.path)
            if accessed {
                resolved.stopAccessingSecurityScopedResource()
            }
            if exists {
                if resolved.path != url.path {
                    changed = true
                }
                if !kept.contains(where: { $0.path == resolved.path }) {
                    kept.append(resolved)
                } else {
                    changed = true
                }
            } else {
                changed = true
            }
        }
        if persistIfChanged && changed {
            UserDefaults.standard.set(kept.map(\.path), forKey: recentsKey)
            var bookmarks = loadRecentBookmarks()
            let keptPaths = Set(kept.map(\.path))
            bookmarks = bookmarks.filter { keptPaths.contains($0.key) }
            UserDefaults.standard.set(bookmarks, forKey: recentBookmarksKey)
        }
        return kept
    }

    private func persistRecents() {
        UserDefaults.standard.set(recentURLs.map(\.path), forKey: recentsKey)
        let keptPaths = Set(recentURLs.map(\.path))
        let bookmarks = loadRecentBookmarks().filter { keptPaths.contains($0.key) }
        UserDefaults.standard.set(bookmarks, forKey: recentBookmarksKey)
    }

    private static func isOnUnmountedVolume(_ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        guard components.count >= 3, components[0] == "/", components[1] == "Volumes" else {
            return false
        }
        let volumeRoot = "/Volumes/" + components[2]
        return !FileManager.default.fileExists(atPath: volumeRoot)
    }

    private func loadRecentBookmarks() -> [String: Data] {
        let rawBookmarks = UserDefaults.standard.dictionary(forKey: recentBookmarksKey) ?? [:]
        return rawBookmarks.compactMapValues { $0 as? Data }
    }

    private func resolvedBookmarkedURL(for url: URL) -> URL? {
        guard let bookmark = loadRecentBookmarks()[url.path] else {
            return nil
        }

        var isStale = false
        guard let resolvedURL = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }

        if isStale {
            remember(resolvedURL)
        }

        return resolvedURL
    }

    private func startAccessingCurrentFile(_ url: URL) {
        if url.startAccessingSecurityScopedResource() {
            activeSecurityScopedURL = url
        }
    }

    private func stopAccessingCurrentFile() {
        activeSecurityScopedURL?.stopAccessingSecurityScopedResource()
        activeSecurityScopedURL = nil
    }

    /// The first 20 lines of a tool's output: the reason stands near the top (in the report case it
    /// was the 4th line, «Unrecognized option 'vsync'»).
    private static func readableFailure(_ message: String) -> String {
        let lines = message.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count > 20 else { return message }
        return lines.prefix(20).joined(separator: "\n") + "\n…"
    }

    private func showAlert(_ message: String, title: String = "Could Not Open File") {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    @objc private func openButtonPressed() {
        chooseFile()
    }

    @objc private func skipBackwardPressed() {
        scrubEngine.cancel()
        engine.seek(by: -10)
        updateTimeline()
        showControlsTemporarily()
    }

    /// Space plays or pauses, ← and → skip 10 s (report item 21). A monitor sees the keys even when
    /// the timeline slider holds the focus after a click.
    private func installKeyMonitor() {
        // AppKit calls local monitors on the main thread; the closure keeps the window's main actor.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleKeyDown(event) else { return event }
            return nil
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard event.window === window, window.attachedSheet == nil, currentURL != nil else { return false }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 49:
            togglePlayPausePressed()
        case 123:
            skipBackwardPressed()
        case 124:
            skipForwardPressed()
        default:
            return false
        }
        return true
    }

    @objc private func togglePlayPausePressed() {
        scrubEngine.cancel()
        engine.togglePlayPause()
        updatePlayPauseButton()
        updateTimeline()
        showControlsTemporarily()
    }

    @objc private func skipForwardPressed() {
        scrubEngine.cancel()
        engine.seek(by: 10)
        updateTimeline()
        showControlsTemporarily()
    }

    @objc private func captureCurrentFramePressed() {
        guard let currentURL else {
            showStatus("Open a video first", autoHide: true)
            return
        }
        if let reason = missingPictureReason() {
            showStatus(reason, autoHide: true)
            return
        }
        // A two-finger scrub lands where the fingers stopped: that frame is the one to save.
        if scrubEngine.isScrubbing {
            scrubEngine.cancel()
        }
        captureFrameButton.isEnabled = false
        engine.whenShownFrameIsReady { [weak self] in
            guard let self else { return }
            guard self.currentURL == currentURL else {
                self.captureFrameButton.isEnabled = true
                return
            }
            self.captureShownFrame(of: currentURL)
        }
    }

    /// Why there is no picture to save, or nil. A file with sound only answered
    /// Explains why a frame cannot be captured right now instead of letting mpv throw a generic command error.
    private func missingPictureReason() -> String? {
        switch engine.loadState() {
        case .loading:
            return "Video is still opening"
        case .failed:
            return "Video did not open: nothing to save"
        case .loaded:
            if !engine.hasVideoTrack {
                return "Audio-only file: there is no video frame to save"
            }
            if !engine.hasVideoFrame {
                return "Video has not rendered its first frame yet"
            }
            return nil
        }
    }

    /// Saves the frame on screen once any seek has finished (report 15.12, item 4).
    private func captureShownFrame(of currentURL: URL) {
        do {
            let captureTime = engine.displayTime() ?? engine.currentTime() ?? 0
            let outputURL = try nextDesktopFrameURL(videoURL: currentURL, time: captureTime)
            let expectedSize = engine.nativeVideoSize()

            showStatus("Saving native frame as lossless PNG…", autoHide: false)
            try engine.displayScreenshot(to: outputURL)

            Task { [weak self] in
                guard let self else { return }
                defer { self.captureFrameButton.isEnabled = true }

                do {
                    let info = try await self.waitForCompletedPNG(at: outputURL)
                    let dimensions = "\(info.width)×\(info.height)"
                    let bitDepth = info.bitDepth.map { ", \($0)-bit" } ?? ""

                    if let expectedSize,
                       (info.width != expectedSize.width || info.height != expectedSize.height) {
                        self.showStatus(
                            "Frame saved: \(dimensions) PNG; native stream \(expectedSize.width)×\(expectedSize.height)",
                            autoHide: true
                        )
                    } else {
                        self.showStatus(
                            "Frame saved to Desktop: \(dimensions) PNG\(bitDepth)",
                            autoHide: true
                        )
                    }
                } catch {
                    if !self.isCompletePNG(at: outputURL) {
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                    self.showStatus("Failed to save frame: \(error.localizedDescription)", autoHide: true)
                }
            }
        } catch {
            captureFrameButton.isEnabled = true
            showStatus("Failed to save frame: \(error.localizedDescription)", autoHide: true)
        }
    }

    @objc private func restoreCurrentFrameTemporallyPressed() {
        guard let currentURL else {
            showStatus("Open a video first", autoHide: true)
            return
        }
        let restorer = TemporalFrameRestorer.default
        guard restorer.isInstalled else {
            showStatus("Source-locked 4x runtime is not installed", autoHide: true)
            return
        }
        if let reason = missingPictureReason() {
            showStatus(reason, autoHide: true)
            return
        }
        if scrubEngine.isScrubbing {
            scrubEngine.cancel()
        }
        temporalRestoreButton.isEnabled = false
        engine.whenShownFrameIsReady { [weak self] in
            guard let self else { return }
            guard self.currentURL == currentURL, self.temporalRestorationRunID == nil else {
                self.temporalRestoreButton.isEnabled = self.temporalRestorationRunID == nil
                return
            }
            self.restoreShownFrame(of: currentURL, with: restorer)
        }
    }

    /// Runs Exact Frame 4x on the currently visible frame once any in-flight seek settles.
    private func restoreShownFrame(of currentURL: URL, with restorer: TemporalFrameRestorer) {
        do {
            let captureTime = engine.displayTime() ?? engine.currentTime() ?? 0
            let visibleSnapshot = try engine.visibleVideoSnapshot()
            let colorMatrix = engine.videoColorMatrix()
            let colorRange = engine.videoColorLevels()
            let outputURL = try nextDesktopFrameURL(
                videoURL: currentURL,
                time: captureTime,
                label: "Exact Frame 4x — visible region"
            )
            let runID = UUID()
            let sourceURL = FileManager.default.temporaryDirectory.appendingPathComponent(
                "webmplayer-source-\(runID.uuidString).png",
                isDirectory: false
            )
            let cancellation = EnhancementCancellation()
            temporalCancellation = cancellation
            temporalRestorationRunID = runID
            temporalRestorationOutputURL = outputURL
            temporalRestorationSourceURL = sourceURL
            temporalRestoreButton.isEnabled = false
            temporalProgressFraction = 0
            temporalProgressStage = ""
            showTemporalRestorationProgress(
                stage: "Locking source pixels of the visible region",
                progress: 0
            )
            // The stored frame, not turned: the crop below and the runner turn it once (item 2 of 15.12).
            try engine.displayScreenshot(to: sourceURL, turned: false)

            Task { [weak self] in
                guard let self else {
                    try? FileManager.default.removeItem(at: sourceURL)
                    return
                }
                let outcome: TemporalRestorationOutcome
                do {
                    let sourceInfo = try await self.waitForCompletedPNG(at: sourceURL)
                    guard self.temporalRestorationRunID == runID else {
                        try? FileManager.default.removeItem(at: sourceURL)
                        return
                    }
                    var orientedWidth = sourceInfo.width
                    var orientedHeight = sourceInfo.height
                    if visibleSnapshot.displayRotationDegrees == 90 ||
                        visibleSnapshot.displayRotationDegrees == 270 {
                        swap(&orientedWidth, &orientedHeight)
                    }
                    let crop = try VisibleVideoRegionMapper.sourceCrop(
                        sourceWidth: orientedWidth,
                        sourceHeight: orientedHeight,
                        geometry: visibleSnapshot.geometry
                    )
                    let baseSize = TemporalFrameRestorer.selectedRegionBaseSize(for: crop)
                    let outputSize = TemporalFrameRestorer.selectedRegionOutputSize(for: crop)
                    self.showTemporalRestorationProgress(
                        stage: "Region \(crop.width)×\(crop.height) → base \(baseSize.width)×\(baseSize.height) → 4x \(outputSize.width)×\(outputSize.height)",
                        progress: 0.08
                    )
                    outcome = await Task.detached(priority: .userInitiated) {
                        do {
                            return TemporalRestorationOutcome.success(
                                try restorer.restore(
                                    frame: sourceURL,
                                    output: outputURL,
                                    neighborVideo: currentURL,
                                    neighborTime: captureTime,
                                    storedFrame: true,
                                    colorMatrix: colorMatrix,
                                    colorRange: colorRange,
                                    rotationDegrees: visibleSnapshot.displayRotationDegrees,
                                    crop: crop,
                                    onStage: { stage in
                                        Task { @MainActor [weak self] in
                                            guard let self, self.temporalRestorationRunID == runID else { return }
                                            self.showTemporalRestorationProgress(stage: stage)
                                        }
                                    },
                                    onProgress: { workerProgress in
                                        Task { @MainActor [weak self] in
                                            guard let self, self.temporalRestorationRunID == runID else { return }
                                            self.showTemporalRestorationProgress(
                                                progress: 0.08 + workerProgress * 0.92
                                            )
                                        }
                                    },
                                    cancellation: cancellation
                                )
                            )
                        } catch {
                            return TemporalRestorationOutcome.failure(error.localizedDescription)
                        }
                    }.value
                } catch {
                    outcome = .failure(error.localizedDescription)
                }

                try? FileManager.default.removeItem(at: sourceURL)
                if case .failure = outcome {
                    try? FileManager.default.removeItem(at: outputURL)
                    let partial = outputURL.deletingLastPathComponent().appendingPathComponent(
                        ".\(outputURL.deletingPathExtension().lastPathComponent).partial.\(outputURL.pathExtension)"
                    )
                    try? FileManager.default.removeItem(at: partial)
                }
                guard self.temporalRestorationRunID == runID else { return }
                self.temporalRestorationRunID = nil
                self.temporalCancellation = nil
                self.temporalRestorationOutputURL = nil
                self.temporalRestorationSourceURL = nil
                self.temporalRestoreButton.isEnabled = true
                switch outcome {
                case .success(let info):
                    let temporalSummary = info.temporalApplied
                        ? "accepted \(info.acceptedCandidateCount)/\(info.selectedCandidateCount) neighbors, median \(String(format: "%.1f", info.medianAcceptedPerPixel))/px"
                        : "neighbors rejected, exact central fallback"
                    self.showTemporalRestorationProgress(
                        stage: "Done: \(temporalSummary)",
                        progress: 1
                    )
                    self.showStatus(
                        "Visible region saved to Desktop: \(info.width)×\(info.height), RGB \(info.bitDepth)-bit; \(info.decodedCandidateCount) candidates, \(temporalSummary)",
                        autoHide: true
                    )
                case .failure(let message):
                    // The whole tool output went into one line wider than the window and was gone
                    // in 2 s (report item 30). A sheet stays until it is closed.
                    self.hideStatusImmediately()
                    self.showAlert(Self.readableFailure(message), title: "Exact Frame 4x Failed")
                }
            }
        } catch {
            temporalRestorationRunID = nil
            temporalCancellation?.cancel()
            temporalCancellation = nil
            if let source = temporalRestorationSourceURL {
                try? FileManager.default.removeItem(at: source)
            }
            temporalRestorationSourceURL = nil
            temporalRestorationOutputURL = nil
            temporalRestoreButton.isEnabled = true
            showStatus("Could not start Exact Frame 4x: \(error.localizedDescription)", autoHide: true)
        }
    }

    @objc private func stopButtonPressed() {
        stopPlayback()
    }

    @objc private func toggleMutePressed() {
        engine.toggleMuted()
        // The button may raise the volume from 0 (report item 2): the slider shows it.
        volumeSlider.doubleValue = engine.volume
        updateMuteButton()
        showControlsTemporarily()
    }

    @objc private func volumeChanged() {
        engine.setVolume(volumeSlider.doubleValue)
        updateMuteButton()
        showControlsTemporarily()
    }

    @objc private func timelineChanged() {
        guard currentURL != nil else { return }

        if scrubEngine.isScrubbing {
            scrubEngine.cancel()
        }

        let target = timelineSlider.doubleValue

        if isTimelineTracking {
            // Prefer 1 fps cache strip (smooth second-by-second). Fall back to keyframe seek.
            applyTimelineScrub(to: target)
            updatePlayPauseButton()
        } else {
            engine.setPlaybackTime(target)
            hideScrubPreview()
        }

        elapsedTimeLabel.stringValue = formatTime(target)
        showControlsTemporarily()
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        open(url)
    }

    private static var supportedVideoTypes: [UTType] {
        var seenIdentifiers = Set<String>()
        return SupportedVideoFile.sortedSupportedExtensions.compactMap { extensionName in
            UTType(filenameExtension: extensionName, conformingTo: .movie)
                ?? UTType(filenameExtension: extensionName)
        }.filter { type in
            seenIdentifiers.insert(type.identifier).inserted
        }
    }
}

private extension PlayerWindowController {
    func buildControls() {
        controlsOverlay.subviews.forEach { $0.removeFromSuperview() }

        let backward = controlButton(symbol: "gobackward.10", help: "Skip back 10 seconds", action: #selector(skipBackwardPressed))
        configureControlButton(playPauseButton, symbol: "pause.fill", help: "Pause", action: #selector(togglePlayPausePressed))
        let forward = controlButton(symbol: "goforward.10", help: "Skip forward 10 seconds", action: #selector(skipForwardPressed))
        configureControlButton(
            captureFrameButton,
            symbol: "camera.fill",
            help: "Save native-resolution lossless PNG frame to Desktop",
            action: #selector(captureCurrentFramePressed)
        )
        configureControlButton(
            temporalRestoreButton,
            symbol: "sparkles.rectangle.stack.fill",
            help: "Enhance visible region: adaptive neighboring frames, central fallback, exact crop, and source-locked 4x lossless RGB48 PNG",
            action: #selector(restoreCurrentFrameTemporallyPressed),
            title: "Exact Frame 4x",
            width: 138
        )
        let stop = controlButton(symbol: "stop.fill", help: "Stop", action: #selector(stopButtonPressed))
        configureMuteButton()
        configureVolumeSlider()
        configureSpeedPopup()
        configureTimelineControls()

        let controlsRow = NSStackView(
            views: [muteButton, volumeSlider, backward, playPauseButton, forward, captureFrameButton, temporalRestoreButton, stop, speedPopup]
        )
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 10

        let timelineRow = NSStackView(views: [elapsedTimeLabel, timelineSlider, durationLabel])
        timelineRow.translatesAutoresizingMaskIntoConstraints = false
        timelineRow.orientation = .horizontal
        timelineRow.alignment = .centerY
        timelineRow.spacing = 8

        let stack = NSStackView(views: [controlsRow, timelineRow])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 12, right: 14)
        controlsOverlay.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: controlsOverlay.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: controlsOverlay.trailingAnchor),
            stack.topAnchor.constraint(equalTo: controlsOverlay.topAnchor),
            stack.bottomAnchor.constraint(equalTo: controlsOverlay.bottomAnchor)
        ])
    }

    func controlButton(symbol: String, help: String, action: Selector) -> ScrollForwardingButton {
        let button = ScrollForwardingButton()
        button.onScroll = muteButton.onScroll
        configureControlButton(button, symbol: symbol, help: help, action: action)
        return button
    }

    func configureControlButton(
        _ button: NSButton,
        symbol: String,
        help: String,
        action: Selector,
        title: String? = nil,
        width: CGFloat = 38
    ) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
        button.title = title ?? ""
        button.target = self
        button.action = action
        button.isBordered = false
        button.imagePosition = title == nil ? .imageOnly : .imageLeading
        button.font = title == nil ? nil : .systemFont(ofSize: 12, weight: .semibold)
        button.contentTintColor = .white
        button.toolTip = help
        button.setAccessibilityLabel(title ?? help)
        button.setAccessibilityHelp(help)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: width).isActive = true
        button.heightAnchor.constraint(equalToConstant: 34).isActive = true
    }

    func updatePlayPauseButton() {
        let symbol = engine.isPaused ? "play.fill" : "pause.fill"
        let help = engine.isPaused ? "Resume" : "Pause"
        // The timeline timer calls this 5 times a second: change the image only when the state changes.
        guard playPauseButton.toolTip != help else { return }
        playPauseButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
        playPauseButton.toolTip = help
    }

    func configureMuteButton() {
        configureControlButton(muteButton, symbol: "speaker.wave.2.fill", help: "Mute", action: #selector(toggleMutePressed))
        updateMuteButton()
    }

    func updateMuteButton() {
        let muted = engine.isMuted || engine.volume <= 0.5
        let symbol: String
        let help: String

        if muted {
            symbol = "speaker.slash.fill"
            help = "Unmute"
        } else if engine.volume < 45 {
            symbol = "speaker.wave.1.fill"
            help = "Mute"
        } else {
            symbol = "speaker.wave.2.fill"
            help = "Mute"
        }

        muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
        muteButton.toolTip = help
    }

    func configureVolumeSlider() {
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged)
        volumeSlider.isContinuous = true
        volumeSlider.doubleValue = engine.volume
        volumeSlider.controlSize = .small
        volumeSlider.toolTip = "Volume"
        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.widthAnchor.constraint(equalToConstant: 96).isActive = true
    }

    func configureTimelineControls() {
        timelineSlider.target = self
        timelineSlider.action = #selector(timelineChanged)
        timelineSlider.isContinuous = true
        timelineSlider.controlSize = .small
        timelineSlider.toolTip = "Scrubbing: dense frame cache (QuickTime-style); cleared automatically when closed"
        timelineSlider.translatesAutoresizingMaskIntoConstraints = false
        timelineSlider.widthAnchor.constraint(equalToConstant: 360).isActive = true
        timelineSlider.onBeginTracking = { [weak self] in
            guard let self else { return }
            self.isTimelineTracking = true

            _ = self.engine.refreshPausedState()
            // During the last exact landing mpv stands paused; what counts is whether it plays on.
            self.wasPlayingBeforeTimelineScrub = self.engine.pendingLandingWillResume ?? !self.engine.isPaused
            if self.scrubEngine.isScrubbing {
                self.scrubEngine.cancel()
            }

            self.engine.beginPositionScrub(wasPlaying: self.wasPlayingBeforeTimelineScrub)
            self.applyTimelineScrub(to: self.timelineSlider.doubleValue)
            self.showControlsTemporarily()
            self.updatePlayPauseButton()
        }
        timelineSlider.onEndTracking = { [weak self] in
            guard let self else { return }
            self.isTimelineTracking = false

            let finalTarget = self.timelineSlider.doubleValue
            // Keep cache preview up until exact land finishes — otherwise GL flashes the
            // pre-drag frame (mpv never sought during cache scrub) and looks like snap-back.
            // The landing no longer holds the window (on 4K it stood still ~1.5 s, report item 26):
            // the preview goes when mpv has the frame.
            self.timelineLandingCount &+= 1
            let landingNumber = self.timelineLandingCount
            self.engine.endPositionScrub(
                at: finalTarget,
                resumeIfNeeded: self.wasPlayingBeforeTimelineScrub
            ) { [weak self] landing in
                guard let self, landingNumber == self.timelineLandingCount,
                      !self.isTimelineTracking, !self.scrubEngine.isScrubbing else { return }
                self.hideScrubPreview()
                self.updatePlayPauseButton()
                self.updateTimeline()
                self.handleScrubLanding(landing)
            }
            self.wasPlayingBeforeTimelineScrub = false

            // Force thumb to the released position even if demuxer is still catching up.
            self.timelineSlider.doubleValue = finalTarget
            self.elapsedTimeLabel.stringValue = self.formatTime(finalTarget)
            self.updatePlayPauseButton()
            self.updateMuteButton()
            self.updateTimeline()
            self.showControlsTemporarily()
        }

        for label in [elapsedTimeLabel, durationLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .white.withAlphaComponent(0.82)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            label.widthAnchor.constraint(equalToConstant: 46).isActive = true
        }
    }

    func configureSpeedPopup() {
        speedPopup.removeAllItems()
        speedPopup.addItems(withTitles: speeds.map(\.title))
        speedPopup.selectItem(withTitle: "1x")
        speedPopup.target = self
        speedPopup.action = #selector(speedChanged)
        speedPopup.toolTip = "Playback speed"
        speedPopup.appearance = NSAppearance(named: .darkAqua)
        speedPopup.translatesAutoresizingMaskIntoConstraints = false
        speedPopup.widthAnchor.constraint(equalToConstant: 86).isActive = true
        if let menu = speedPopup.menu {
            NotificationCenter.default.addObserver(
                self, selector: #selector(speedMenuDidBeginTracking(_:)),
                name: NSMenu.didBeginTrackingNotification, object: menu)
            NotificationCenter.default.addObserver(
                self, selector: #selector(speedMenuDidEndTracking(_:)),
                name: NSMenu.didEndTrackingNotification, object: menu)
        }
    }

    @objc private func speedMenuDidBeginTracking(_ notification: Notification) {
        isSpeedMenuOpen = true
        // Shows the panel and stops a fade that began just before the list opened.
        showControlsTemporarily()
    }

    @objc private func speedMenuDidEndTracking(_ notification: Notification) {
        isSpeedMenuOpen = false
        showControlsTemporarily()
    }

    func showControlsTemporarily() {
        guard currentURL != nil else { return }

        controlsShowGeneration &+= 1
        hideControlsWorkItem?.cancel()
        let shouldAnimate = controlsOverlay.isHidden || controlsOverlay.alphaValue < 0.99
        controlsOverlay.isHidden = false

        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                controlsOverlay.animator().alphaValue = 1
            }
        } else {
            controlsOverlay.alphaValue = 1
        }

        let workItem = DispatchWorkItem { [weak self] in
            self?.hideControls()
        }
        hideControlsWorkItem = workItem

        if !isTimelineTracking && !isSpeedMenuOpen {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: workItem)
        }
    }

    func hideControls() {
        // The panel stays under an open speed list (report item 37).
        guard !isSpeedMenuOpen else { return }
        let generation = controlsShowGeneration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            controlsOverlay.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                // The mouse moved during the fade and showed the panel again (report item 6).
                guard let self, self.controlsShowGeneration == generation else { return }
                self.controlsOverlay.isHidden = true
            }
        }
    }

    func hideControlsImmediately() {
        hideControlsWorkItem?.cancel()
        hideControlsWorkItem = nil
        controlsOverlay.alphaValue = 0
        controlsOverlay.isHidden = true
    }

    func startTimelineUpdates() {
        stopTimelineUpdates()
        let timer = Timer(timeInterval: 0.20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateTimeline()
            }
        }
        timelineUpdateTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopTimelineUpdates() {
        timelineUpdateTimer?.invalidate()
        timelineUpdateTimer = nil
        isTimelineTracking = false
    }

    private func startScrubCacheBuild(for url: URL) {
        scrubCacheBuildToken = nil
        scrubCacheWaitStartedAt = Date()
        scrubCacheFirstFrameAt = nil
        attemptScrubCacheBuild(url)
    }

    /// Starts the cache once mpv knows the length and has shown the first frame: that gives the
    /// upright width (a phone video got a cache three times too big, item 28), the frame rate (no
    /// more pictures a second than the video has, item 15) and the colour rule (item 14). It waits
    /// up to 2 minutes; three tries in 2.5 s left a file on a slow disk without a cache (item 32).
    private func attemptScrubCacheBuild(_ url: URL) {
        guard currentURL == url, scrubCacheBuildToken != url else { return }
        switch engine.loadState() {
        case .failed:
            return
        case .loaded where !engine.hasVideoTrack:
            return
        default:
            break
        }
        let now = Date()
        var ready = false
        if let duration = engine.duration(), duration > 0.5, engine.hasVideoFrame {
            if scrubCacheFirstFrameAt == nil {
                scrubCacheFirstFrameAt = now
            }
            // mpv measures the frame rate over a few frames: give it up to 2 s after the first one.
            ready = engine.videoFrameRate() != nil
                || now.timeIntervalSince(scrubCacheFirstFrameAt ?? now) >= 2
        }
        guard ready, let duration = engine.duration() else {
            guard now.timeIntervalSince(scrubCacheWaitStartedAt ?? now) < 120 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.attemptScrubCacheBuild(url)
            }
            return
        }

        scrubCacheBuildToken = url
        scrubFrameCache.onProgress = { [weak self] progress in
            guard let self, self.isTimelineTracking == false else { return }
            if progress < 1, progress > 0.05 {
                let pct = Int((progress * 100).rounded())
                if pct == 20 || pct == 40 || pct == 60 || pct == 80 {
                    self.showStatus("Scrub cache \(pct)%…", autoHide: true)
                }
            }
        }
        scrubFrameCache.onReady = { [weak self] in
            guard let self else { return }
            let rate = String(format: "%.0f", self.scrubFrameCache.fps)
            let w = self.scrubFrameCache.stripWidth
            if let until = self.scrubFrameCache.stoppedAtDiskLimitTime {
                let limit = ScrubFrameCache.maximumDiskBytes / (1024 * 1024 * 1024)
                self.showStatus(
                    "Scrub cache ready up to \(self.formatTime(until)): continuing would exceed \(limit) GB",
                    autoHide: true
                )
                return
            }
            self.showStatus("Scrub cache ready (\(rate) fps, \(w)px)", autoHide: true)
        }
        scrubFrameCache.startBuilding(
            videoURL: url,
            duration: duration,
            sourceWidth: engine.uprightVideoWidth() ?? engine.nativeVideoSize()?.width,
            sourceHeight: engine.uprightVideoHeight() ?? engine.nativeVideoSize()?.height,
            viewportPixelWidth: scrubViewportPixelWidth(),
            sourceFPS: engine.videoFrameRate(),
            colorMatrix: engine.videoColorMatrix(),
            colorRange: engine.videoColorLevels(),
            hdr: ScrubFrameCache.HDRMapping(
                primaries: engine.videoPrimaries(),
                transfer: engine.videoTransfer(),
                targetPrimaries: engine.targetPrimaries,
                screenColorSpace: window?.screen?.colorSpace?.cgColorSpace
            )
        )
    }

    /// Backing-store width of the video area — used to size the scrub strip sharply.
    private func scrubViewportPixelWidth() -> Int {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let points = max(videoView.bounds.width, window?.contentView?.bounds.width ?? 0)
        return max(Int((points * scale).rounded()), 640)
    }

    private func applyTimelineScrub(to target: Double) {
        // Once any cache frames exist, NEVER fall back to keyframe seek during drag —
        // that path jumps multi-second GOPs and looks like "still broken".
        if scrubFrameCache.hasFrames, let preview = scrubFrameCache.image(at: target) {
            showScrubPreview(preview)
            engine.noteScrubPreviewTime(target, wasPlayingIfStarting: wasPlayingBeforeTimelineScrub)
            return
        }
        // Cache still empty (first seconds of open): decode fallback only.
        hideScrubPreview()
        engine.scrubToPosition(target)
        engine.presentCurrentFrame()
    }

    /// Display aspect used by mpv (rotation-aware). Keeps scrub strip framing stable.
    private func currentVideoAspectRatio() -> CGFloat? {
        guard let size = engine.nativeVideoSize(), size.width > 0, size.height > 0 else {
            return nil
        }
        var width = CGFloat(size.width)
        var height = CGFloat(size.height)
        let rotation = ((engine.rotationDegrees % 360) + 360) % 360
        if rotation == 90 || rotation == 270 {
            swap(&width, &height)
        }
        guard height > 0 else { return nil }
        return width / height
    }

    private func showScrubPreview(_ image: NSImage) {
        // NSOpenGLView draws above sibling NSViews — hide it while the JPEG strip is up.
        // Layout stays stable: scrub canvas is pinned to root, not to the GL view.
        let firstShow = scrubPreviewView.isHidden
        if firstShow {
            // Geometry only once per scrub gesture — re-querying osd-dimensions every
            // mouse sample killed 120 fps strip smoothness.
            applyScrubPreviewTransformFromMpv()
            videoView.isHidden = true
            if let root = scrubPreviewView.superview {
                root.addSubview(scrubPreviewView, positioned: .above, relativeTo: videoView)
                if controlsOverlay.superview === root {
                    root.addSubview(controlsOverlay, positioned: .above, relativeTo: scrubPreviewView)
                }
            }
            scrubPreviewView.isHidden = false
        }
        // Swap only the bitmap; keep zoom/pan rect frozen for this drag.
        if scrubPreviewView.image !== image {
            scrubPreviewView.image = image
        }
    }

    /// Pull live zoom/pan geometry from mpv (osd-dimensions) so scrub matches GL 1:1.
    private func applyScrubPreviewTransformFromMpv() {
        scrubPreviewView.videoAspectRatio = currentVideoAspectRatio()
        scrubPreviewView.videoZoom = engine.videoZoom
        scrubPreviewView.videoPanX = engine.videoPanX
        scrubPreviewView.videoPanY = engine.videoPanY
        // Cache frames are not turned by the person's rotation; the canvas turns them (item 24).
        scrubPreviewView.rotationDegrees = engine.rotationDegrees
        // Ground truth: where mpv currently places the full frame (incl. zoom/pan).
        let hostBounds = scrubPreviewView.bounds.width > 1
            ? scrubPreviewView.bounds
            : (window?.contentView?.bounds ?? videoView.bounds)
        scrubPreviewView.mpvVideoFrameRect = engine.renderedVideoFrameRect(in: hostBounds)
    }

    /// Keep scrub strip framing in sync if the user pinches/pans mid-scrub.
    private func syncScrubPreviewTransform() {
        guard !scrubPreviewView.isHidden else { return }
        applyScrubPreviewTransformFromMpv()
        scrubPreviewView.needsDisplay = true
    }

    private func hideScrubPreview() {
        scrubPreviewView.isHidden = true
        scrubPreviewView.image = nil
        scrubPreviewView.mpvVideoFrameRect = nil
        videoView.isHidden = false
        // Force reshape+redraw so the GL surface restores the same pixel size as before scrub.
        videoView.needsDisplay = true
        engine.presentCurrentFrame()
    }

    /// mpv opens a file after `loadfile` returns. A broken, empty or foreign file used to leave a
    /// black window with the playback panel and no word (report items 4, 20, 38).
    private func checkLoadOutcome() {
        guard let url = currentURL, !loadOutcomeShown else { return }
        switch engine.loadState() {
        case .loading:
            return
        case .failed(let reason):
            loadOutcomeShown = true
            let name = SupportedVideoFile.displayName(for: url)
            stopPlayback()
            showAlert("«\(name)»: \(reason).")
        case .loaded:
            loadOutcomeShown = true
            if !engine.hasVideoTrack {
                showStatus("Audio-only file (no video track)", autoHide: true)
            }
        }
    }

    /// A landing that stopped well before its target: the file ends earlier than its header says,
    /// for example it is downloaded only in part (report item 38).
    private func handleScrubLanding(_ landing: MpvPlaybackEngine.ScrubLanding) {
        guard landing.stoppedShort, let actual = landing.actual else { return }
        showStatus(
            "Video ends at \(formatTime(actual)), before its reported duration. The file may be incomplete",
            autoHide: true
        )
    }

    func updateTimeline() {
        checkLoadOutcome()
        // The icon follows mpv: at the end of the video mpv pauses by itself (report item 3).
        // During a scrub or a landing mpv stands paused on purpose, so the icon waits.
        if currentURL != nil, !isTimelineTracking, !scrubEngine.isScrubbing,
           engine.pendingLandingWillResume == nil {
            updatePlayPauseButton()
        }
        guard currentURL != nil, let duration = engine.duration(), duration > 0 else {
            timelineSlider.isEnabled = false
            timelineSlider.minValue = 0
            timelineSlider.maxValue = 1
            if !isTimelineTracking {
                timelineSlider.doubleValue = 0
            }
            elapsedTimeLabel.stringValue = "00:00"
            durationLabel.stringValue = "--:--"
            return
        }

        timelineSlider.isEnabled = true
        timelineSlider.minValue = 0
        timelineSlider.maxValue = duration

        let gestureTargetTime = scrubEngine.isScrubbing ? scrubEngine.displayTime : nil
        let currentTime = TimelineDisplayTime.resolve(
            duration: duration,
            engineTime: engine.displayTime(),
            sliderValue: timelineSlider.doubleValue,
            isTimelineTracking: isTimelineTracking,
            gestureTargetTime: gestureTargetTime
        )
        if !isTimelineTracking {
            timelineSlider.doubleValue = currentTime
        }

        elapsedTimeLabel.stringValue = formatTime(isTimelineTracking ? timelineSlider.doubleValue : currentTime)
        durationLabel.stringValue = formatTime(duration)
    }

    func formatTime(_ seconds: Double) -> String {
        let totalSeconds = max(Int(seconds.rounded(.down)), 0)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    func nextDesktopFrameURL(videoURL: URL, time: Double, label: String? = nil) throws -> URL {
        let desktopURL = try FileManager.default.url(
            for: .desktopDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let rawStem = videoURL.deletingPathExtension().lastPathComponent
        let invalidCharacters = CharacterSet(charactersIn: "/:")
            .union(.newlines)
            .union(.controlCharacters)
        let cleanStem = rawStem
            .components(separatedBy: invalidCharacters)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = String((cleanStem.isEmpty ? "Video" : cleanStem).prefix(120))

        let totalMilliseconds = max(Int((time * 1_000).rounded()), 0)
        let hours = totalMilliseconds / 3_600_000
        let minutes = (totalMilliseconds % 3_600_000) / 60_000
        let seconds = (totalMilliseconds % 60_000) / 1_000
        let milliseconds = totalMilliseconds % 1_000
        let timeSlug = String(format: "%02d-%02d-%02d.%03d", hours, minutes, seconds, milliseconds)
        let labelSuffix = label.map { " — \($0)" } ?? ""
        let baseName = "\(stem) — frame \(timeSlug)\(labelSuffix)"

        var candidate = desktopURL.appendingPathComponent("\(baseName).png", isDirectory: false)
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = desktopURL.appendingPathComponent("\(baseName) \(suffix).png", isDirectory: false)
            suffix += 1
        }
        return candidate
    }

    func cancelTemporalRestoration() {
        temporalRestorationRunID = nil
        temporalCancellation?.cancel()
        temporalCancellation = nil
        if let source = temporalRestorationSourceURL {
            try? FileManager.default.removeItem(at: source)
        }
        temporalRestorationSourceURL = nil
        if let output = temporalRestorationOutputURL {
            try? FileManager.default.removeItem(at: output)
            let partial = output.deletingLastPathComponent().appendingPathComponent(
                ".\(output.deletingPathExtension().lastPathComponent).partial.\(output.pathExtension)"
            )
            try? FileManager.default.removeItem(at: partial)
        }
        temporalRestorationOutputURL = nil
        temporalRestoreButton.isEnabled = true
        hideTemporalProgressIndicator(reset: true)
    }

    func waitForCompletedPNG(at url: URL) async throws -> CapturedPNGInfo {
        for _ in 0..<300 {
            if isCompletePNG(at: url), let info = pngInfo(at: url) {
                return info
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw PlayerError("mpv did not finish writing PNG within 15 seconds")
    }

    func isCompletePNG(at url: URL) -> Bool {
        let pngSignature = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let pngEnd = Data([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])

        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        guard let size = try? handle.seekToEnd(), size >= 20 else { return false }
        try? handle.seek(toOffset: 0)
        guard (try? handle.read(upToCount: pngSignature.count)) == pngSignature else { return false }
        try? handle.seek(toOffset: size - UInt64(pngEnd.count))
        return (try? handle.read(upToCount: pngEnd.count)) == pngEnd
    }

    func pngInfo(at url: URL) -> CapturedPNGInfo? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            return nil
        }

        let bitDepth = (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue
        return CapturedPNGInfo(width: width.intValue, height: height.intValue, bitDepth: bitDepth)
    }

    func handleTrackpadScroll(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        location: CGPoint
    ) {
        guard currentURL != nil else { return }

        if momentumPhase.rawValue == 0,
           scrubEngine.isScrubbing,
           (phase.contains(.ended) || phase.contains(.cancelled)) {
            scrubEngine.finishNow()
            updateTimeline()
            return
        }

        let intent = PlaybackScrollRouter.intent(
            deltaX: Double(deltaX),
            deltaY: Double(deltaY),
            momentumPhaseRawValue: momentumPhase.rawValue,
            isVideoZoomed: engine.isVideoZoomed,
            isPlaybackControlLocation: isPlaybackControlLocation(location)
        )
        // This runs inside the scroll handler, so the current event is the scroll itself.
        // A classic wheel counts lines, not points (report item 10).
        let isPreciseDelta = NSApp.currentEvent.map { $0.type != .scrollWheel || $0.hasPreciseScrollingDeltas } ?? true
        let pointsPerDelta = isPreciseDelta ? 1 : CGFloat(TrackpadScrubEngine.pointsPerWheelLine)

        switch intent {
        case .pan(let deltaX, let deltaY):
            engine.panVideo(deltaX: CGFloat(deltaX) * pointsPerDelta, deltaY: CGFloat(deltaY) * pointsPerDelta)
            syncScrubPreviewTransform()
            showControlsTemporarily()
        case .scrub(let delta):
            scrubEngine.handle(delta: CGFloat(delta), phase: phase, isPreciseDelta: isPreciseDelta)
            updateTimeline()
            showControlsTemporarily()
        case .finishScrub:
            scrubEngine.finishNow()
            updateTimeline()
        case .ignore:
            break
        }
    }

    func isPlaybackControlLocation(_ location: CGPoint) -> Bool {
        if !controlsOverlay.frame.isEmpty {
            let expandedControlsFrame = controlsOverlay.frame.insetBy(dx: -64, dy: -42)
            if expandedControlsFrame.contains(location) {
                return true
            }
        }

        guard let rootBounds = window.contentView?.bounds, !rootBounds.isEmpty else { return false }
        let controlBandHeight = min(rootBounds.height, max(170, rootBounds.height * 0.28))
        let lowerControlBand = NSRect(x: 0, y: 0, width: rootBounds.width, height: controlBandHeight)
        return lowerControlBand.contains(location)
    }

    func handleVideoRotation(rotation: CGFloat, phase: NSEvent.Phase) {
        videoRotationAccumulator += rotation

        if abs(videoRotationAccumulator) >= 35 {
            // AppKit counts a twist counter-clockwise, mpv turns clockwise (report item 23).
            engine.rotateVideo(by: videoRotationAccumulator > 0 ? -90 : 90)
            videoRotationAccumulator = 0
            showControlsTemporarily()
        }

        if phase.contains(.ended) || phase.contains(.cancelled) {
            videoRotationAccumulator = 0
        }
    }

    @objc func speedChanged() {
        let index = speedPopup.indexOfSelectedItem
        guard speeds.indices.contains(index) else { return }
        engine.setSpeed(speeds[index].value)
        showControlsTemporarily()
    }

}

private struct CapturedPNGInfo {
    let width: Int
    let height: Int
    let bitDepth: Int?
}

private enum TemporalRestorationOutcome: Sendable {
    case success(TemporalFrameRestorer.OutputInfo)
    case failure(String)
}

final class ScrollForwardingButton: NSButton {
    var onScroll: ((NSEvent) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if let onScroll {
            onScroll(event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class ScrollForwardingSlider: NSSlider {
    var onScroll: ((NSEvent) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if let onScroll {
            onScroll(event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class ScrollForwardingPopUpButton: NSPopUpButton {
    var onScroll: ((NSEvent) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if let onScroll {
            onScroll(event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class TimelineSlider: NSSlider {
    var onBeginTracking: (() -> Void)?
    var onEndTracking: (() -> Void)?
    var onScroll: ((NSEvent) -> Void)?
    private var isTrackingScrub = false
    /// Where on the knob the press landed: the drag keeps that point under the pointer.
    private var knobGrabOffset: CGFloat = 0

    /// The knob centre travels inside the track, half a knob in from each end. Counting from the
    /// slider edges moved the time by 2.7 % on a press at the knob centre near the ends (item 18).
    private func fraction(atX x: CGFloat) -> CGFloat {
        if let sliderCell = cell as? NSSliderCell {
            let knob = sliderCell.knobRect(flipped: isFlipped)
            let track = sliderCell.trackRect
            let travel = track.width - knob.width
            if knob.width > 0, travel > 1 {
                return max(0, min(1, (x - track.minX - knob.width / 2) / travel))
            }
        }
        return max(0, min(1, x / max(bounds.width, 1)))
    }

    private func updateValue(with event: NSEvent, forceNotify: Bool = false) {
        let location = convert(event.locationInWindow, from: nil)
        let fraction = fraction(atX: location.x - knobGrabOffset)
        let newValue = minValue + (maxValue - minValue) * Double(fraction)

        // Always notify while dragging so scrub keeps sampling even when the value
        // rounds to the same double on a long timeline.
        let changed = abs(self.doubleValue - newValue) > 0.000_000_1
        if changed || forceNotify {
            self.doubleValue = newValue
            if let action = self.action, let target = self.target {
                NSApp.sendAction(action, to: target, from: self)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        // Modal tracking loop: custom mouseDown without super often never receives
        // mouseDragged on nested NSStackView/overlay layouts — scrub then never fires.
        guard isEnabled else { return }
        isTrackingScrub = true
        window?.makeFirstResponder(self)
        let pressed = convert(event.locationInWindow, from: nil)
        if let sliderCell = cell as? NSSliderCell {
            let knob = sliderCell.knobRect(flipped: isFlipped)
            knobGrabOffset = knob.contains(pressed) ? pressed.x - knob.midX : 0
        } else {
            knobGrabOffset = 0
        }
        onBeginTracking?()
        updateValue(with: event, forceNotify: true)

        while isTrackingScrub {
            // eventTracking mode: allow scrub pump timers + display updates mid-drag.
            guard let next = window?.nextEvent(
                matching: [.leftMouseDragged, .leftMouseUp],
                until: Date(timeIntervalSinceNow: 0.05),
                inMode: .eventTracking,
                dequeue: true
            ) else {
                // Idle tick: keep coalesced scrub draining while the finger holds still.
                RunLoop.current.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.01))
                continue
            }
            switch next.type {
            case .leftMouseDragged:
                updateValue(with: next, forceNotify: true)
            case .leftMouseUp:
                updateValue(with: next, forceNotify: true)
                isTrackingScrub = false
                knobGrabOffset = 0
                onEndTracking?()
            default:
                continue
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        // Fallback if AppKit delivers drag outside the tracking loop.
        guard !isTrackingScrub else { return }
        updateValue(with: event, forceNotify: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isTrackingScrub else { return }
        updateValue(with: event, forceNotify: true)
        onEndTracking?()
    }

    override func scrollWheel(with event: NSEvent) {
        if let onScroll {
            onScroll(event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class PlaybackControlsOverlayView: NSView {
    var onScroll: ((NSEvent) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if let onScroll {
            onScroll(event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

final class DragReceiverView: NSView {
    var onFileDropped: ((URL) -> Void)?
    var onMouseMoved: (() -> Void)?
    var onMagnify: ((CGFloat) -> Void)?
    var onScroll: ((CGFloat, CGFloat, NSEvent.Phase, NSEvent.Phase, CGPoint) -> Void)?
    var onRotationStep: ((Int) -> Void)?
    private var mouseTrackingArea: NSTrackingArea?
    private var rotationAccumulator: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        .copy
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let mouseTrackingArea {
            removeTrackingArea(mouseTrackingArea)
        }

        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        mouseTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseMoved?()
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?()
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(event.magnification)
    }

    override func scrollWheel(with event: NSEvent) {
        onScroll?(
            event.scrollingDeltaX,
            event.scrollingDeltaY,
            event.phase,
            event.momentumPhase,
            convert(event.locationInWindow, from: nil)
        )
    }

    override func rotate(with event: NSEvent) {
        rotationAccumulator += CGFloat(event.rotation)

        if abs(rotationAccumulator) >= 35 {
            onRotationStep?(rotationAccumulator > 0 ? 90 : -90)
            rotationAccumulator = 0
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            rotationAccumulator = 0
        }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let string = sender.draggingPasteboard.string(forType: .fileURL),
              let url = URL(string: string) else {
            return false
        }

        onFileDropped?(url)
        return true
    }
}
