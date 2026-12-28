import Foundation
import AVFoundation

@MainActor
final class AudioManager: NSObject, AVAudioPlayerDelegate {
    private let daemon: DaemonClient
    private var queue: [AudioPlayEvent] = []
    private var currentEvent: AudioPlayEvent?
    private var player: AVAudioPlayer?
    private var currentPlayerID: ObjectIdentifier?
    private var downloadTask: Task<Void, Never>?
    private nonisolated(unsafe) var meterTimer: Timer?
    private var generation: UInt64 = 0
    private var isStartingPlayback: Bool = false
    private(set) var isPaused: Bool = false
    /// Secondary Swift-side mute gate: when muted, incoming `audio_play` events are dropped silently.
    var isMuted: Bool = false {
        didSet {
            if isMuted && isBusy {
                bargeIn()
            }
        }
    }

    var onSpeakingChanged: ((Bool, AudioPlayEvent?) -> Void)?
    var onAudioStarted: ((AudioPlayEvent) -> Void)?
    var onPlaybackStateChanged: ((AudioPlaybackState) -> Void)?
    var onAmplitudeUpdate: ((Double) -> Void)?
    /// Returns false in Native Metal video mode where 24Hz audio metering is unused.
    var shouldPollMeters: (() -> Bool)?

    /// True while audio is playing, paused, downloading, or still queued to play.
    var isBusy: Bool {
        player != nil || downloadTask != nil || !queue.isEmpty || currentEvent != nil
    }

    var playbackState: AudioPlaybackState {
        let playing = (player?.isPlaying == true) || isStartingPlayback || (downloadTask != nil && currentEvent != nil && !isPaused)
        let activeID = currentEvent?.id
        return AudioPlaybackState(
            isPlaying: playing,
            isPaused: isPaused && currentEvent != nil,
            activeAudioID: activeID,
            queuedCount: queue.count
        )
    }

    init(daemon: DaemonClient) {
        self.daemon = daemon
        super.init()
    }

    deinit {
        meterTimer?.invalidate()
    }

    func enqueue(_ event: AudioPlayEvent) {
        if isMuted {
            return
        }
        if event.interrupt {
            bargeIn()
        }
        guard !event.url.isEmpty else { return }
        queue.append(event)
        if player == nil && downloadTask == nil {
            playNext()
        } else {
            notifyPlaybackState()
        }
    }

    func togglePause() {
        guard currentEvent != nil else { return }
        if isPaused {
            resume()
        } else {
            pause()
        }
    }

    func pause() {
        guard currentEvent != nil, !isPaused else { return }
        isPaused = true
        isStartingPlayback = false
        player?.pause()
        stopMetering()
        onAmplitudeUpdate?(0.0)
        onSpeakingChanged?(false, currentEvent)
        notifyPlaybackState()
    }

    func resume() {
        guard currentEvent != nil, isPaused else { return }
        isPaused = false
        if let active = player {
            let activeGen = generation
            isStartingPlayback = true
            onSpeakingChanged?(true, currentEvent)
            guard generation == activeGen, player === active, !isPaused, !isMuted else {
                isStartingPlayback = false
                return
            }
            let started = active.play()
            isStartingPlayback = false
            if started {
                startMetering()
            } else {
                playNext()
                return
            }
        }
        notifyPlaybackState()
    }

    /// Skip the currently playing/paused audio clip and jump straight to the next queued clip.
    func skipCurrent() {
        generation &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        isPaused = false
        isStartingPlayback = false
        stopMetering()
        if let active = player {
            active.delegate = nil
            active.stop()
            player = nil
        }
        currentPlayerID = nil
        onAmplitudeUpdate?(0.0)
        playNext()
    }

    /// Hard Barge-in: immediately halt playback, clear queue, cancel downloads, reset speaking visuals.
    func bargeIn() {
        generation &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        queue.removeAll()
        isPaused = false
        isStartingPlayback = false
        stopMetering()
        if let active = player {
            active.delegate = nil
            active.stop()
            player = nil
        }
        currentPlayerID = nil
        let wasActive = currentEvent != nil
        currentEvent = nil
        if wasActive {
            onAmplitudeUpdate?(0.0)
            onSpeakingChanged?(false, nil)
        }
        notifyPlaybackState()
    }

    private func notifyPlaybackState() {
        onPlaybackStateChanged?(playbackState)
    }

    private func playNext() {
        guard !isMuted else {
            bargeIn()
            return
        }
        guard !queue.isEmpty else {
            stopMetering()
            isPaused = false
            currentEvent = nil
            onAmplitudeUpdate?(0.0)
            onSpeakingChanged?(false, nil)
            notifyPlaybackState()
            return
        }

        let nextEvent = queue.removeFirst()
        let activeGen = generation
        isPaused = false
        currentEvent = nextEvent
        notifyPlaybackState()

        downloadTask = Task { [weak self] in
            guard let self = self else { return }
            let data = await self.daemon.downloadAudio(urlString: nextEvent.url)
            guard !Task.isCancelled, self.generation == activeGen else { return }
            self.downloadTask = nil

            guard let wavData = data, !wavData.isEmpty else {
                self.playNext()
                return
            }

            do {
                let avPlayer = try AVAudioPlayer(data: wavData)
                avPlayer.delegate = self
                avPlayer.isMeteringEnabled = (self.shouldPollMeters?() ?? true)
                avPlayer.prepareToPlay()
                self.player = avPlayer
                self.currentPlayerID = ObjectIdentifier(avPlayer)

                if self.isPaused {
                    self.onAudioStarted?(nextEvent)
                    self.notifyPlaybackState()
                    return
                }

                // Notify speaking BEFORE `avPlayer.play()` so PetPanel / Bubble UI can sync animation immediately
                // gate mic capture before the very first audio frame leaves the speaker.
                self.isStartingPlayback = true
                self.onSpeakingChanged?(true, nextEvent)
                // Re-check state in case `onSpeakingChanged` yielded/barged-in (e.g. user actively speaking)
                guard self.generation == activeGen, self.player === avPlayer, !self.isPaused, !self.isMuted else {
                    self.isStartingPlayback = false
                    return
                }
                let started = avPlayer.play()
                self.isStartingPlayback = false
                if !started {
                    self.player = nil
                    self.currentPlayerID = nil
                    self.stopMetering()
                    self.playNext()
                    return
                }
                self.startMetering()
                self.onAudioStarted?(nextEvent)
                self.notifyPlaybackState()
            } catch {
                self.player = nil
                self.currentPlayerID = nil
                self.stopMetering()
                self.playNext()
            }
        }
    }

    private func startMetering() {
        stopMetering()
        guard shouldPollMeters?() ?? true else { return }
        if let active = player, !active.isMeteringEnabled {
            active.isMeteringEnabled = true
        }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, let player = self.player, player.isPlaying else { return }
                player.updateMeters()
                let db = player.averagePower(forChannel: 0)
                // Normalize -52dB..0dB -> 0.0..1.0
                let normalized = max(0.0, min(1.0, Double((db + 52.0) / 48.0)))
                self.onAmplitudeUpdate?(normalized)
            }
        }
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self = self, self.currentPlayerID == finishedID else { return }
            self.player = nil
            self.currentPlayerID = nil
            self.stopMetering()
            self.onAmplitudeUpdate?(0.0)
            self.playNext()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let erroredID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self = self, self.currentPlayerID == erroredID else { return }
            self.player = nil
            self.currentPlayerID = nil
            self.stopMetering()
            self.onAmplitudeUpdate?(0.0)
            self.playNext()
        }
    }
}
