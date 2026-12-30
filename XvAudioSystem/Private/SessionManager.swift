import AVFoundation

class SessionManager {
    static let sharedInstance = SessionManager()
    private init() {
        setup()
    }

    private func setup() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            //try session.setPreferredSampleRate(48000)
            try activate(session)

            print("XvAudioSystem: Session: Sample rate set:", session.sampleRate)
            
            // Add interruption observer
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleSessionInterruption),
                name: AVAudioSession.interruptionNotification,
                object: session
            )
        } catch {
            print("Error setting up audio session: \(error.localizedDescription)")
        }
    }

    /* SWITCHING THE SESSION ON, OFF THE MAIN THREAD (30 Dec 2026, Jason: two purple warnings in Xcode, "This
     method can lead to UI unresponsiveness if called on the main thread"). Both callers run on the main
     thread at launch and need the session on before the next line (the engine is built right after), so
     the call is made on a background thread and the caller waits for it. The order of start-up is
     exactly as it was; the wait is the few milliseconds it always took. From any other thread it is
     called directly. */
    private func activate(_ session: AVAudioSession) throws {
        guard Thread.isMainThread else { try session.setActive(true); return }
        var failure: Error?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            do { try session.setActive(true) } catch { failure = error }
            done.signal()
        }
        done.wait()
        if let failure { throw failure }
    }

    /* THE IO BUFFER (Odyssey, 12 Oct 2026, additive). How much audio the render thread makes per
     cycle, in seconds. The system's default is short (a few ms); a large graph (dozens of
     channels with pitch and EQ units, reverb, delay) can then miss cycles under load, which
     CoreAudio logs as "skipping cycle due to overload" and the ear hears as pops. A longer
     buffer gives each cycle more time at the cost of that much output latency. Returns the
     duration the system actually granted. */
    @discardableResult
    func set(preferredIOBufferDuration seconds: TimeInterval) -> TimeInterval {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setPreferredIOBufferDuration(seconds)
            try activate(session)
        } catch {
            print("XvAudioSystem: Session: could not set the IO buffer duration: \(error.localizedDescription)")
        }
        /* ASKED AGAIN WHEN THE SYSTEM GAVE MUCH LESS (30 Dec 2026). The session is already on when this is
         called (setup above), and a preference set on a live session is not always taken up: Jason's
         iPhone logged "IO buffer 0.01 s (asked for 0.02 s)", half the room per render cycle, where the
         iPad gives 0.02. So when the answer is under three quarters of what was asked, and the engine
         is not running yet (nothing is sounding, so nothing can be interrupted), the session is switched
         off and on once with the preference in place. Some outputs (Bluetooth headphones) fix their own
         buffer and will still answer with theirs; the log line below says what was given. */
        if session.ioBufferDuration < seconds * 0.75, !Engine.sharedInstance.isRunning() {
            do {
                try session.setActive(false)
                try session.setPreferredIOBufferDuration(seconds)
                try activate(session)
                print("XvAudioSystem: Session: IO buffer asked for again with the session off and on")
            } catch {
                print("XvAudioSystem: Session: could not ask again for the IO buffer duration: \(error.localizedDescription)")
                try? activate(session) //never left off
            }
        }
        print("XvAudioSystem: Session: IO buffer", session.ioBufferDuration, "s (asked for", seconds, "s)")
        return session.ioBufferDuration
    }

    @objc private func handleSessionInterruption(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            XvmAudioSystem.sharedInstance.beginInterruption()
        case .ended:
            XvmAudioSystem.sharedInstance.endInterruption()
        @unknown default:
            break
        }
    }
}

