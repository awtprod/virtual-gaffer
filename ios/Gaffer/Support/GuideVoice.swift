@preconcurrency import AVFoundation
import GafferKit
import UIKit

/// Speech, cue sounds and haptics for the live guide.
/// - Plays through the speaker even with the ring switch on silent (`.playback`) and ducks other audio.
/// - Never queues stale lines: a new line stops whatever is being said and replaces it.
/// - Cue sounds are synthesized tones on the same audio session (system sounds would obey the ring switch).
@MainActor
final class GuideVoiceController: NSObject, GuideVoice {
    private let synth = AVSpeechSynthesizer()
    private var waiting: [ObjectIdentifier: CheckedContinuation<Void, Never>] = [:]
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var engineReady = false
    private var active = false
    private let notify = UINotificationFeedbackGenerator()
    private let impact = UIImpactFeedbackGenerator(style: .light)
    /// Why audio couldn't start, if it couldn't (shown on screen).
    private(set) var audioProblem: String?

    override init() {
        super.init()
        synth.delegate = self
        synth.usesApplicationAudioSession = true
    }

    /// Takes the audio session (call when guiding starts).
    func activate() {
        guard !active else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
            active = true
            audioProblem = nil
        } catch {
            audioProblem = "Sound is off: \(error.localizedDescription). Instructions still show on screen."
        }
        notify.prepare()
        impact.prepare()
    }

    /// Releases the audio session so other apps' audio comes back up.
    func deactivate() {
        stop()
        if engineReady {
            player.stop()
            engine.stop()
            engineReady = false
        }
        guard active else { return }
        active = false
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            audioProblem = "Couldn't hand the sound back to other apps: \(error.localizedDescription)"
        }
    }

    // MARK: GuideVoice

    func speak(_ line: String) async {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }
        let u = AVSpeechUtterance(string: text)
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.02
        u.volume = 1
        u.voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        let id = ObjectIdentifier(u)
        // If the synthesizer never reports back (it can, after an audio route change), don't stall the guide.
        let limit = Duration.seconds(4 + Double(text.count) * 0.12)
        let watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.waiting.removeValue(forKey: id)?.resume()
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiting[id] = c
            synth.speak(u)
        }
        watchdog.cancel()
    }

    func cue(_ cue: GuideCue) {
        switch cue {
        case .tick:
            impact.impactOccurred()
            play([(1250, 0.035)], volume: 0.35)
        case .locked:
            notify.notificationOccurred(.success)
            play([(660, 0.11), (990, 0.18)], volume: 0.5)
        case .finished:
            notify.notificationOccurred(.success)
            play([(523, 0.1), (659, 0.1), (784, 0.1), (1047, 0.25)], volume: 0.5)
        case .problem:
            notify.notificationOccurred(.warning)
            play([(330, 0.16), (262, 0.22)], volume: 0.45)
        }
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
        // didCancel resumes waiters; resume any stragglers so no caller hangs.
        let pending = waiting
        waiting.removeAll()
        for c in pending.values { c.resume() }
    }

    fileprivate func finished(_ u: AVSpeechUtterance) {
        waiting.removeValue(forKey: ObjectIdentifier(u))?.resume()
    }

    // MARK: Tones

    private func play(_ notes: [(hz: Double, seconds: Double)], volume: Float) {
        guard active else { return }
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)
            guard let format else { return }
            if !engineReady {
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: format)
                try engine.start()
                engineReady = true
            }
            let total = notes.reduce(0) { $0 + $1.seconds }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total * format.sampleRate) + 1),
                  let ch = buffer.floatChannelData?[0] else { return }
            var i = 0
            for n in notes {
                let count = Int(n.seconds * format.sampleRate)
                for k in 0..<count {
                    let t = Double(k) / format.sampleRate
                    // Short attack/release so tones don't click.
                    let env = min(1, t / 0.004) * min(1, (n.seconds - t) / 0.02)
                    ch[i] = Float(sin(2 * .pi * n.hz * t) * env) * volume
                    i += 1
                }
            }
            buffer.frameLength = AVAudioFrameCount(i)
            player.scheduleBuffer(buffer, at: nil, options: .interrupts)
            if !player.isPlaying { player.play() }
        } catch {
            audioProblem = "Cue sounds are off: \(error.localizedDescription)"
        }
    }
}

extension GuideVoiceController: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        nonisolated(unsafe) let u = utterance
        Task { @MainActor in self.finished(u) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        nonisolated(unsafe) let u = utterance
        Task { @MainActor in self.finished(u) }
    }
}
