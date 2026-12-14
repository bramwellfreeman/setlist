import AppKit
import AVFoundation

/// A display the video output can use.
struct VideoScreen: Identifiable, Hashable {
    let name: String
    var id: String { name }
}

/// Full-screen video on a second display, slaved to the audio engine.
///
/// The audio engine stays the master clock (so gain, loudness match, fades and
/// output routing keep working); a muted AVPlayer follows it — seeking on big
/// jumps, nudging its rate to absorb small drift. The screen is black whenever
/// the audible track isn't a video: between tracks, after a stop, for audio-only
/// tracks. Fades take the picture down to black with the sound.
final class VideoOutput {
    private let audio: AudioController
    private let player = AVPlayer()
    private let playerLayer = AVPlayerLayer()
    private var window: NSWindow?
    private var timer: Timer?
    private var loadedTrackID: UUID?
    private var seeking = false
    private var requested: String??          // nil = off; .some(nil) = first external display

    /// Name of the display the output is on, or nil when it's off/unavailable.
    private(set) var activeScreenName: String?

    init(audio: AudioController) {
        self.audio = audio
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
        player.preventsDisplaySleepDuringVideoPlayback = false   // AppState holds the display awake
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.apply() }
    }

    /// Displays other than the one Setlist's own window is on.
    static func availableScreens() -> [VideoScreen] {
        let home = controlScreen()
        return NSScreen.screens.filter { $0 != home }.map { VideoScreen(name: $0.localizedName) }
    }

    /// Turn the output on (on the display named `screenName`, or the first other
    /// display when nil) or off. Returns a problem to show the user, if any.
    @discardableResult
    func configure(enabled: Bool, screenName: String?) -> String? {
        let want: String?? = enabled ? .some(screenName) : nil
        if want != requested { requested = want; apply() }
        guard enabled, activeScreenName == nil else { return nil }
        return "No second display for video — connect one or choose it in the ⚙ menu"
    }

    // MARK: - Window

    private static func controlScreen() -> NSScreen? {
        let mine = NSApplication.shared.windows.first {
            $0.isVisible && !($0 is VideoWindow) && $0.styleMask.contains(.titled)
        }
        return mine?.screen ?? NSScreen.main
    }

    private func targetScreen() -> NSScreen? {
        guard case .some(let name) = requested else { return nil }
        let candidates = NSScreen.screens.filter { $0 != Self.controlScreen() }
        if let name, let s = candidates.first(where: { $0.localizedName == name }) { return s }
        return candidates.first          // chosen display unplugged → any other display
    }

    /// SETLIST_VIDEO_HEADLESS=1: run the sync loop without a window (self-tests
    /// on a single-display Mac).
    private let headless = ProcessInfo.processInfo.environment["SETLIST_VIDEO_HEADLESS"] == "1"

    /// For self-tests: what the output is showing.
    var debugState: (trackID: UUID?, time: Double, rate: Float, opacity: Float) {
        (loadedTrackID, player.currentTime().seconds, player.rate, playerLayer.opacity)
    }

    private func apply() {
        if headless {
            if requested == nil { tearDown(); return }
            if timer == nil {
                let t = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.sync() }
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
            activeScreenName = "Headless"
            return
        }
        guard let screen = targetScreen() else { tearDown(); return }
        if window == nil {
            let w = VideoWindow(contentRect: screen.frame, styleMask: .borderless,
                                backing: .buffered, defer: false)
            w.level = .screenSaver               // above the menu bar / Dock on that display
            w.backgroundColor = .black
            w.isOpaque = true
            w.hasShadow = false
            w.ignoresMouseEvents = true
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = NSColor.black.cgColor
            playerLayer.frame = v.bounds
            playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            v.layer?.addSublayer(playerLayer)
            w.contentView = v
            window = w
            let t = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.sync() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        window?.setFrame(screen.frame, display: true)
        window?.orderFrontRegardless()
        activeScreenName = screen.localizedName
        sync()
    }

    private func tearDown() {
        timer?.invalidate(); timer = nil
        showBlack()
        window?.orderOut(nil)
        window = nil
        activeScreenName = nil
    }

    // MARK: - Sync

    private func showBlack() {
        guard loadedTrackID != nil else { return }
        player.pause()
        player.replaceCurrentItem(with: nil)
        loadedTrackID = nil
        seeking = false
    }

    private var lockedAt = Date.distantPast
    /// Last measured picture-minus-sound offset (seconds), for self-tests.
    private(set) var drift: Double = 0

    private func sync() {
        guard window != nil || (headless && timer != nil) else { return }
        guard let s = audio.audibleState(), let vp = s.track.videoPath,
              FileManager.default.fileExists(atPath: vp) else { showBlack(); return }

        if loadedTrackID != s.track.id {
            player.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: vp)))
            loadedTrackID = s.track.id
            seeking = false
            lockedAt = .distantPast
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = s.volume       // fades take the picture to black too
        CATransaction.commit()

        guard let item = player.currentItem, item.status == .readyToPlay, !seeking else { return }
        // Soundtrack longer than the picture: hold the last frame.
        if item.duration.isNumeric, s.time >= item.duration.seconds - 0.05 { return }

        guard let heardAt = s.hostTime else {
            // Paused or cued: show the frame at the held position.
            if player.rate != 0 { player.pause() }
            if abs(player.currentTime().seconds - s.time) > 0.02 {
                seeking = true
                let id = loadedTrackID
                player.seek(to: CMTime(seconds: s.time, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    DispatchQueue.main.async { if self?.loadedTrackID == id { self?.seeking = false } }
                }
            }
            return
        }

        // Where the sound is right now (render position + time since it was heard).
        let now = mach_absolute_time()
        let soundNow = s.time + (now >= heardAt ? AVAudioTime.seconds(forHostTime: now - heardAt)
                                                : -AVAudioTime.seconds(forHostTime: heardAt - now))
        drift = player.currentTime().seconds - soundNow
        let settled = Date().timeIntervalSince(lockedAt) > 0.5
        guard player.rate == 0 || (settled && abs(drift) > 0.04) else { return }

        // Lock the picture to the audio clock: "be at frame X at host time H".
        let lead = 0.15                                   // time for AVPlayer to get ready
        let startHost = now + AVAudioTime.hostTime(forSeconds: lead)
        player.setRate(1, time: CMTime(seconds: soundNow + lead, preferredTimescale: 90_000),
                       atHostTime: CMClockMakeHostTimeFromSystemUnits(startHost))
        lockedAt = Date()
    }
}

/// The black full-screen output window (a distinct type so it's never mistaken
/// for Setlist's own window).
final class VideoWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
