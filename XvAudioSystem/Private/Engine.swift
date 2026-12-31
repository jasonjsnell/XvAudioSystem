import AVFoundation
import Accelerate

public protocol EngineDelegate: AnyObject {
    func fftDidUpdate(withDecibelArray:[Float])
}

/* THE MISSED-CHUNK WATCH (30 Dec 2026, XvmAudioSystem.logMissedChunks). Two notes are taken on the render
 thread, around every chunk the output asks for:
   SKIPPED  the output's sample clock jumped ahead of where the last chunk ended: the system dropped
            one or more chunks (what CoreAudio calls "skipping cycle due to overload").
   LATE     making the chunk took longer than the chunk lasts.
 The render thread only counts, into memory set aside at the start: it never prints, locks or
 allocates. A timer on the main thread reads the counts twice a second and prints what is new. The
 counts are read without a lock; a reading one behind is caught by the next. */
/* THE CLICK WATCH (31 Dec 2026, XvmAudioSystem.logClicks). In the same render notify, after each chunk is
 made, its samples (the first channel) are read. For each sample the watch works out how far it sits from
 the straight line through its two neighbours (x[n] - 2 x[n-1] + x[n-2]). Smooth sound keeps that small; a
 break in the wave makes one large value. A sample is a click when that value is over clickFloor, over
 clickRatio times the average of the 64 samples before it, and over clickRatio times the average of the
 64 samples after it. The last test is what tells a click from a bright note starting, which stays
 jagged afterwards. Only counted on the render thread; printed by the same timer as the missed chunks. */
/* WHAT THE FRAMEWORK LAST DID (31 Dec 2026, for the click lines). Channel notes each start, each stop of a
 channel that was not silent, and each step of 0.05 or more in a channel's volume. Never touched by the
 render thread. Nothing is noted with logClicks false. */
enum SoundNotes {
    struct Note { var channel: Int; var detail: String; var at: UInt64 }
    private static let lock = NSLock()
    private static var labels: [Int: String] = [:]
    private static var lastStart: Note?
    private static var lastStop: Note?
    private static var lastStep: Note?
    static let stepSize: Float = 0.05

    static func label(channel: Int, as name: String) {
        lock.lock(); labels[channel] = name; lock.unlock()
    }
    static func started(channel: Int, atVolume volume: Float) {
        guard XvmAudioSystem.logClicks else { return }
        lock.lock(); labels[channel] = nil
        lastStart = Note(channel: channel, detail: String(format: "at volume %.2f", volume), at: mach_absolute_time()); lock.unlock()
    }
    static func stopped(channel: Int, atVolume volume: Float) {
        guard XvmAudioSystem.logClicks, volume > 0.001 else { return }
        lock.lock(); lastStop = Note(channel: channel, detail: String(format: "at volume %.2f", volume), at: mach_absolute_time()); lock.unlock()
    }
    static func volume(channel: Int, from: Float, to: Float) {
        guard XvmAudioSystem.logClicks, abs(to - from) >= stepSize else { return }
        lock.lock(); lastStep = Note(channel: channel, detail: String(format: "%.2f to %.2f", from, to), at: mach_absolute_time()); lock.unlock()
    }
    ///The three notes as text, each with how long before `host` it happened (only those in the 2 s before it).
    static func describe(before host: UInt64, nanosPerTick: Double) -> String {
        lock.lock(); defer { lock.unlock() }
        func line(_ title: String, _ note: Note?) -> String? {
            guard let note, note.at <= host else { return nil }
            let ms = Double(host - note.at) * nanosPerTick / 1_000_000
            guard ms <= 2000 else { return nil }
            let name = labels[note.channel].map { " (\($0))" } ?? ""
            return String(format: "%@ %.0f ms before, channel %d%@, %@", title, ms, note.channel, name, note.detail)
        }
        let parts = [line("a sound started", lastStart), line("a sounding channel was stopped", lastStop), line("a volume step", lastStep)].compactMap { $0 }
        return parts.isEmpty ? "nothing started, stopped or stepped in the 2 s before" : parts.joined(separator: "; ")
    }
}

final class RenderWatch {
    static let shared = RenderWatch()
    static let clickFloor: Float = 0.003   //of full scale: a loud low pad's own curve is about 0.0005
    static let clickRatio: Float = 8      //6 would call a click about five times a minute in steady white noise (the tension sounds); 8 does not
    static let clickWindow: Int32 = 64     //samples after the jump that must be smooth again

    struct Counts {
        //the click watch
        var clicksOn = false
        var x1: Float = 0
        var x2: Float = 0
        var average: Float = 0
        var candidate: Float = 0
        var candidateLeft: Int32 = 0
        var candidateSum: Float = 0
        var candidateHost: UInt64 = 0
        var clicks: Int64 = 0
        var biggest: Float = 0
        var clickHost: UInt64 = 0
        var samplesRead: Int64 = 0
        var expectedSampleTime: Float64 = -1
        var startedAt: UInt64 = 0
        var skips: Int64 = 0
        var skippedFrames: Float64 = 0
        var lates: Int64 = 0
        var worstNanos: UInt64 = 0
        var chunkNanos: UInt64 = 0
        var sampleRate: Float64 = 48000
        var nanosPerTickNumer: UInt64 = 1
        var nanosPerTickDenom: UInt64 = 1
    }
    private let counts: UnsafeMutablePointer<Counts>
    private var timer: Timer?
    private var printed: (skips: Int64, lates: Int64) = (0, 0)
    private var printedClicks: Int64 = 0
    private var reports = 0
    private var saidNoSamples = false
    private var isWatching = false
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.S"
        return formatter
    }()

    private init() {
        counts = UnsafeMutablePointer<Counts>.allocate(capacity: 1)
        counts.initialize(to: Counts())
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        counts.pointee.nanosPerTickNumer = UInt64(timebase.numer)
        counts.pointee.nanosPerTickDenom = UInt64(max(timebase.denom, 1))
    }

    func watch(_ unit: AudioUnit) {
        guard !isWatching else { return }
        isWatching = true
        counts.pointee.sampleRate = AVAudioSession.sharedInstance().sampleRate
        counts.pointee.clicksOn = XvmAudioSystem.logClicks
        let status = AudioUnitAddRenderNotify(unit, { refCon, flags, timeStamp, _, frames, ioData in
            let counts = refCon.assumingMemoryBound(to: RenderWatch.Counts.self)
            let now = mach_absolute_time()
            if flags.pointee.contains(.unitRenderAction_PreRender) {
                let sampleTime = timeStamp.pointee.mSampleTime
                let expected = counts.pointee.expectedSampleTime
                if expected >= 0, sampleTime > expected + 0.5 {
                    counts.pointee.skips += 1
                    counts.pointee.skippedFrames += sampleTime - expected
                }
                counts.pointee.expectedSampleTime = sampleTime + Float64(frames)
                counts.pointee.startedAt = now
                counts.pointee.chunkNanos = UInt64(Float64(frames) / counts.pointee.sampleRate * 1_000_000_000)
            } else if flags.pointee.contains(.unitRenderAction_PostRender), counts.pointee.startedAt > 0 {
                let nanos = (now - counts.pointee.startedAt) * counts.pointee.nanosPerTickNumer / counts.pointee.nanosPerTickDenom
                if nanos > counts.pointee.chunkNanos {
                    counts.pointee.lates += 1
                    if nanos > counts.pointee.worstNanos { counts.pointee.worstNanos = nanos }
                }
                //the click watch: the first channel of the chunk just made, 32-bit float samples only
                if counts.pointee.clicksOn, let ioData, ioData.pointee.mNumberBuffers > 0 {
                    let buffer = ioData.pointee.mBuffers
                    let stride = Int(max(buffer.mNumberChannels, 1))
                    if let data = buffer.mData, Int(buffer.mDataByteSize) == Int(frames) * 4 * stride {
                        let samples = data.assumingMemoryBound(to: Float.self)
                        var c = counts.pointee
                        for frame in 0..<Int(frames) {
                            let x = samples[frame * stride]
                            let jump = abs(x - 2 * c.x1 + c.x2)
                            c.x2 = c.x1; c.x1 = x
                            if c.candidateLeft > 0 {
                                c.candidateLeft -= 1
                                if c.candidateLeft < RenderWatch.clickWindow - 3 { c.candidateSum += jump } //the jump's own echo, 3 samples, is not counted
                                if c.candidateLeft == 0, c.candidateSum / Float(RenderWatch.clickWindow - 3) * RenderWatch.clickRatio < c.candidate {
                                    c.clicks += 1
                                    c.clickHost = c.candidateHost
                                    if c.candidate > c.biggest { c.biggest = c.candidate }
                                }
                            } else {
                                if jump > RenderWatch.clickFloor, jump > RenderWatch.clickRatio * c.average {
                                    c.candidate = jump; c.candidateLeft = RenderWatch.clickWindow; c.candidateSum = 0; c.candidateHost = now
                                }
                                c.average += (jump - c.average) / 64
                            }
                        }
                        c.samplesRead += Int64(frames)
                        counts.pointee.x1 = c.x1; counts.pointee.x2 = c.x2; counts.pointee.average = c.average
                        counts.pointee.candidate = c.candidate; counts.pointee.candidateLeft = c.candidateLeft
                        counts.pointee.candidateSum = c.candidateSum; counts.pointee.candidateHost = c.candidateHost
                        counts.pointee.clicks = c.clicks; counts.pointee.biggest = c.biggest
                        counts.pointee.clickHost = c.clickHost; counts.pointee.samplesRead = c.samplesRead
                    }
                }
            }
            return noErr
        }, counts)
        guard status == noErr else {
            print("AUDIO | the missed-chunk watch could not be set up (status \(status))")
            return
        }
        print(XvmAudioSystem.logClicks ? "AUDIO | watching for missed chunks and for clicks in the output" : "AUDIO | watching for missed chunks")
        DispatchQueue.main.async {
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in self.report() }
        }
    }

    private func report() {
        let now = counts.pointee
        reportClicks(now)
        let newSkips = now.skips - printed.skips, newLates = now.lates - printed.lates
        guard newSkips > 0 || newLates > 0 else { return }
        printed = (now.skips, now.lates)
        let chunkMs = Double(now.chunkNanos) / 1_000_000
        var parts: [String] = []
        if newSkips > 0 { parts.append("\(newSkips) skipped by the system (\(Int(now.skippedFrames)) samples lost so far)") }
        if newLates > 0 { parts.append(String(format: "%d made late (the slowest so far took %.1f ms)", Int(newLates), Double(now.worstNanos) / 1_000_000)) }
        print("AUDIO | MISSED CHUNK | \(clock.string(from: Date())) | " + parts.joined(separator: ", ") + String(format: " | a chunk is %.1f ms", chunkMs))
    }

    private func reportClicks(_ now: Counts) {
        guard now.clicksOn else { return }
        reports += 1
        if !saidNoSamples, reports == 20, now.samplesRead == 0 { //10 s in and nothing could be read
            saidNoSamples = true
            print("AUDIO | CLICK | the click watch cannot read the output's samples on this device: no click lines will come")
        }
        let new = now.clicks - printedClicks
        guard new > 0 else { return }
        printedClicks = now.clicks
        counts.pointee.biggest = 0 //the next line's own biggest
        let nanosPerTick = Double(now.nanosPerTickNumer) / Double(now.nanosPerTickDenom)
        let ago = Double(mach_absolute_time() - now.clickHost) * nanosPerTick / 1_000_000_000
        let stamp = clock.string(from: Date().addingTimeInterval(-ago))
        print(String(format: "AUDIO | CLICK | %@ | %d in the output, the largest a jump of %.1f dB | ", stamp, Int(new), 20 * log10(Double(max(now.biggest, 0.000001))))
              + SoundNotes.describe(before: now.clickHost, nanosPerTick: nanosPerTick))
    }
}

class Engine {
    
    public weak var delegate: EngineDelegate?
    
    // Singleton instance
    static let sharedInstance = Engine()
    
    // The AVAudioEngine instance
    private let audioEngine = AVAudioEngine()
    
    // Nodes
    private let mainMixer: AVAudioMixerNode
    private let delayNode: AVAudioUnitDelay
    private let reverbNode: AVAudioUnitReverb
    private let lpfNode: AVAudioUnitEQ
    
    // Channels
    private var channels: [Channel] = []

    /* DRY BUS (29 Sep 2026, opt-in, see XvmAudioSystem.setup(...enableDryBus:)). Only
     built when asked for; without it the graph is exactly as before. With it, every
     channel feeds two places at once: the main mixer (then the master low-pass, delay and
     reverb) and this dry mixer, which skips the effects. Both meet again in the output
     mixer. Each channel sets how much it sends to each (Channel.setSends). */
    private var dryMixer: AVAudioMixerNode?
    private var outputMixer: AVAudioMixerNode?
    private(set) var hasDryBus = false

    /* DELAY BUS (7 Oct 2026, opt-in, additive). Without it the delay sits in the one
     effects chain (low-pass, delay, reverb) and everything wet goes through it. With it
     the delay becomes its own send and return, beside the reverb: channels feed this
     delay mixer at their own level (setSends delay:), the delay runs echo-only (wet 100)
     and its echoes go straight to the output, NOT through the reverb (an echo that went
     into a fully wet reverb was never heard as an echo). The plain wet path skips the
     delay. Turning the bus on changes nothing until a channel sends to it. */
    private var delayMixer: AVAudioMixerNode?
    private(set) var hasDelayBus = false
    ///The reverb's input mixer, once a bus has made one (the delay bus, or the spatial bus below).
    private var reverbIn: AVAudioMixerNode?

    /* SPATIAL REVERB BUS (18 Oct 2026, opt-in, additive). A second reverb beside the main
     one, placed around the listener's head. The reverb's input is split: one copy goes to
     the main reverb as before, the other to this spatial reverb, whose return is summed to
     mono and rendered through an AVAudioEnvironmentNode with head-related transfer
     functions (HRTF, headphones only; on a speaker it plays as plain stereo). Two gain
     mixers in front of the reverbs set the split (set(spatialMix:), equal power), and
     setSpatial(azimuthDegrees:elevationDegrees:) moves the position. The environment's own
     reverb and distance attenuation are off: this is a reverb that is positioned, not a
     positioned sound with a room. Turning the bus on changes nothing until the mix is
     moved off 0. Costs one more reverb and one HRTF render. */
    private var spatialReverb: AVAudioUnitReverb?
    private var spatialSource: AVAudioMixerNode?
    private var environment: AVAudioEnvironmentNode?
    private var reverbGain: AVAudioMixerNode?
    private var spatialGain: AVAudioMixerNode?
    private(set) var hasSpatialBus = false

    /* MASTER (8 Oct 2026, additive): the last stage before the output, whatever graph is
     built above it: a mixer for the master gain, then a peak limiter. Gain 0 dB and the
     limiter bypassed to start, so nothing changes until an app asks. */
    private let masterMixer = AVAudioMixerNode()
    private var limiter: AVAudioUnitEffect?
    /* MASTER EQ (29 Dec 2026, additive): five bands between the master gain and the limiter, so a
     boost is still caught by the limiter. Bypassed to start, so nothing changes until an app asks. */
    private var masterEQ: AVAudioUnitEQ?

    private func connectToOutput(_ node: AVAudioNode, format: AVAudioFormat) {
        if limiter == nil {
            let description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                        componentSubType: kAudioUnitSubType_PeakLimiter,
                                                        componentManufacturer: kAudioUnitManufacturer_Apple,
                                                        componentFlags: 0, componentFlagsMask: 0)
            let unit = AVAudioUnitEffect(audioComponentDescription: description)
            unit.bypass = true
            let eq = AVAudioUnitEQ(numberOfBands: 5)
            eq.bypass = true
            for band in eq.bands { band.bypass = true }
            audioEngine.attach(masterMixer)
            audioEngine.attach(eq)
            audioEngine.attach(unit)
            audioEngine.connect(masterMixer, to: eq, format: format)
            audioEngine.connect(eq, to: unit, format: format)
            masterEQ = eq
            audioEngine.connect(unit, to: audioEngine.outputNode, format: format)
            limiter = unit
        }
        audioEngine.disconnectNodeOutput(node)
        audioEngine.connect(node, to: masterMixer, fromBus: 0, toBus: masterMixer.nextAvailableInputBus, format: format)
    }

    /* OUTPUT METER (8 Oct 2026, additive, for tuning): a tap on the very last node reports
     the loudest peak and the average level of each second, in dB full scale, on the
     audio thread. nil removes the tap. */
    private var meterPeak: Float = 0
    private var meterSquares: Double = 0
    private var meterFrames: Int = 0
    private var meterSeconds: Double = 1

    func set(outputMeter: ((_ peakDb: Float, _ rmsDb: Float) -> Void)?, everySeconds seconds: Double) {
        guard let limiter else { return }
        limiter.removeTap(onBus: 0)
        guard let outputMeter else { return }
        meterSeconds = max(seconds, 0.1)
        meterPeak = 0; meterSquares = 0; meterFrames = 0
        let format = limiter.outputFormat(forBus: 0)
        limiter.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, let data = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength), channels = Int(buffer.format.channelCount)
            for channel in 0..<channels {
                let samples = data[channel]
                for frame in 0..<frames {
                    let value = abs(samples[frame])
                    if value > self.meterPeak { self.meterPeak = value }
                    self.meterSquares += Double(value * value)
                }
            }
            self.meterFrames += frames * channels
            let due = Int(format.sampleRate * self.meterSeconds) * channels
            if self.meterFrames >= due {
                let rms = sqrt(self.meterSquares / Double(self.meterFrames))
                let db: (Double) -> Float = { $0 > 0 ? Float(20 * log10($0)) : -120 }
                outputMeter(db(Double(self.meterPeak)), db(rms))
                self.meterPeak = 0; self.meterSquares = 0; self.meterFrames = 0
            }
        }
    }

    ///The master gain in dB (-60 to +24), on everything the app plays.
    func set(masterGainDb: Float) {
        masterMixer.outputVolume = powf(10, min(max(masterGainDb, -60), 24) / 20)
    }
    ///The master EQ on or off (off to start). Off, the sound passes through untouched.
    /* THE SPECTRUM AFTER THE ROOM EQ (30 Dec 2026, additive, for the Odyssey EQ page): a tap on the EQ's
     output hands each buffer's power spectrum to the caller, on the tap's own thread: one value for
     each bin from 0 Hz to half the sample rate, with the sample rate. nil removes the tap, and no
     FFT runs while there is none. The size is the largest power of two the buffer holds, 4096 at
     most. The level meter's tap is on the limiter, a different node, so the two do not collide. */
    func set(outputSpectrum: ((_ power: [Float], _ sampleRate: Double) -> Void)?) {
        guard let masterEQ else { return }
        masterEQ.removeTap(onBus: 0)
        guard let outputSpectrum else { return }
        let format = masterEQ.outputFormat(forBus: 0)
        var fft: FFTProcessor?
        var fftSize = 0
        masterEQ.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            let frames = Int(buffer.frameLength)
            guard frames >= 256 else { return }
            let size = min(4096, 1 << Int(log2(Double(frames))))
            if size != fftSize {
                fft = FFTProcessor(bufferSize: size)
                fftSize = size
            }
            guard let fft else { return }
            outputSpectrum(fft.performFFT(buffer: buffer), format.sampleRate)
        }
    }

    func set(masterEQEnabled: Bool) {
        masterEQ?.bypass = !masterEQEnabled
    }
    ///One band of the master EQ (0 to 4): its shape, centre or corner frequency, gain in dB and, for a bell, its width in octaves.
    func set(masterEQBand index: Int, type: AVAudioUnitEQFilterType, frequency: Float, gainDb: Float, bandwidthOctaves: Float) {
        guard let eq = masterEQ, eq.bands.indices.contains(index) else { return }
        let band = eq.bands[index]
        band.filterType = type
        band.frequency = min(max(frequency, 20), 20000)
        band.gain = min(max(gainDb, -24), 24)
        band.bandwidth = min(max(bandwidthOctaves, 0.05), 5)
        band.bypass = false
    }
    ///The peak limiter on the output, on or off (off to start).
    func set(limiterEnabled: Bool) {
        limiter?.bypass = !limiterEnabled
    }
    /* The delay's return mixer (a mixer, since only a mixer can set a level per
     destination) and its two destinations: the output (clean echoes) and, at its own
     level, the reverb. */
    private var delayReturn: AVAudioMixerNode?
    private var delayReturnToOutput: (mixer: AVAudioMixerNode, bus: AVAudioNodeBus)?
    private var delayReturnToReverb: (mixer: AVAudioMixerNode, bus: AVAudioNodeBus)?

    /* REVERB RETURN HIGH-PASS (30 Sep 2026, dry bus only). Sits after the reverb, on the
     return, so the reverb's low end does not muddy the mix. Two 12 dB/octave high-pass
     bands at the same frequency: 24 dB/octave. Bypassed until a frequency is set, so
     turning the dry bus on does not change the sound by itself. Not available without the
     dry bus: there the reverb carries the dry signal too, and this would thin everything. */
    private var reverbHighPass: AVAudioUnitEQ?
    
    //FFT
    private var enableFFT: Bool = false
    private var fftProcessor: FFTProcessor? = nil
    
    private init() {
        
        //main mixer
        mainMixer = audioEngine.mainMixerNode
        
        //delay
        delayNode = AVAudioUnitDelay()
        delayNode.delayTime = 0.28
        delayNode.feedback = 60.0
        delayNode.wetDryMix = 0
        delayNode.lowPassCutoff = 15000
        
        //reverb
        reverbNode = AVAudioUnitReverb()
        reverbNode.loadFactoryPreset(.cathedral)
        reverbNode.wetDryMix = 0
        
        //lpf
        lpfNode = AVAudioUnitEQ(numberOfBands: 1)
        // Configure low-pass filter
        if let filterParams = lpfNode.bands.first {
            filterParams.filterType = .lowPass
            filterParams.frequency = 20000 // Set initial cutoff frequency
            filterParams.bandwidth = 0.5    // Bandwidth in octaves
            filterParams.bypass = false
        }
        
        // Attach nodes to the engine
        audioEngine.attach(lpfNode)
        audioEngine.attach(delayNode)
        audioEngine.attach(reverbNode)
        
        // Connect nodes in the desired order
        audioEngine.connect(mainMixer,  to: lpfNode, format: mainMixer.outputFormat(forBus: 0))
        audioEngine.connect(lpfNode,    to: delayNode, format: mainMixer.outputFormat(forBus: 0))
        audioEngine.connect(delayNode,  to: reverbNode, format: mainMixer.outputFormat(forBus: 0))
        connectToOutput(reverbNode, format: mainMixer.outputFormat(forBus: 0))
    }
    
    func setup(
        withChannelTotal: Int,
        withPitchMode:String = XvAudioConstants.kXvPitchModeTimePitch,
        enableFFT:Bool = false,
        enableDryBus:Bool = false,
        enableDelayBus:Bool = false,
        enableSpatialBus:Bool = false,
        contentSampleRate:Double? = nil //the rate the app's recordings are at (23 Oct 2026, additive): the players run at it
    ) -> AudioUnit? {
        
        // Set up FFT processor if needed
        if enableFFT {
            setupFFT()
        }


        //the dry bus, only when asked for: reverb and dry mixer meet in an output mixer
        if enableDryBus {
            let dry = AVAudioMixerNode()
            let output = AVAudioMixerNode()
            audioEngine.attach(dry)
            audioEngine.attach(output)
            let format = mainMixer.outputFormat(forBus: 0)
            let highPass = AVAudioUnitEQ(numberOfBands: 2)
            for band in highPass.bands {
                band.filterType = .highPass
                band.frequency = 20
                band.bypass = true
            }
            audioEngine.attach(highPass)
            audioEngine.disconnectNodeOutput(reverbNode)
            audioEngine.connect(reverbNode, to: highPass, format: format)
            audioEngine.connect(highPass, to: output, fromBus: 0, toBus: 0, format: format)
            reverbHighPass = highPass
            audioEngine.connect(dry, to: output, fromBus: 0, toBus: 1, format: format)
            connectToOutput(output, format: format)
            dryMixer = dry
            outputMixer = output
            hasDryBus = true
        }

        /* The delay bus: the delay comes out of the effects chain (low-pass straight to
         reverb) and becomes its own send and return, meeting the reverb and the dry bus in
         the output mixer. Made after the dry bus, so it can use its output mixer; without
         a dry bus it makes one. */
        if enableDelayBus {
            let format = mainMixer.outputFormat(forBus: 0)
            let delayIn = AVAudioMixerNode()
            audioEngine.attach(delayIn)
            audioEngine.disconnectNodeOutput(lpfNode)
            audioEngine.disconnectNodeOutput(delayNode)
            //the reverb's input mixer: the wet path, and the delay's echoes at their own level
            let reverbIn = AVAudioMixerNode()
            audioEngine.attach(reverbIn)
            audioEngine.connect(lpfNode, to: reverbIn, fromBus: 0, toBus: 0, format: format)
            audioEngine.connect(reverbIn, to: reverbNode, format: format)
            let output: AVAudioMixerNode
            if let existing = outputMixer {
                output = existing
            } else {
                output = AVAudioMixerNode()
                audioEngine.attach(output)
                audioEngine.disconnectNodeOutput(reverbNode)
                audioEngine.connect(reverbNode, to: output, fromBus: 0, toBus: 0, format: format)
                connectToOutput(output, format: format)
                outputMixer = output
            }
            let delayOut = AVAudioMixerNode()
            audioEngine.attach(delayOut)
            audioEngine.connect(delayIn, to: delayNode, format: format)
            audioEngine.connect(delayNode, to: delayOut, format: format)
            let outputBus = output.nextAvailableInputBus
            let reverbBus = reverbIn.nextAvailableInputBus
            audioEngine.connect(delayOut, to: [
                AVAudioConnectionPoint(node: output, bus: outputBus),
                AVAudioConnectionPoint(node: reverbIn, bus: reverbBus)
            ], fromBus: 0, format: format)
            delayReturn = delayOut
            delayReturnToOutput = (output, outputBus)
            delayReturnToReverb = (reverbIn, reverbBus)
            set(delayReverbSend: 0) //clean echoes until asked otherwise
            delayNode.wetDryMix = 100 //echoes only: the sound itself arrives by the wet and dry buses
            delayMixer = delayIn
            hasDelayBus = true
            self.reverbIn = reverbIn
        }

        /* The spatial reverb bus (see the properties above). Made after the other buses, so
         it can use their reverb input and output mixers; without them it makes its own. */
        if enableSpatialBus {
            let format = mainMixer.outputFormat(forBus: 0)
            //the reverb's input mixer: the delay bus made one; otherwise one goes in between the delay and the reverb
            let input: AVAudioMixerNode
            if let existing = reverbIn {
                input = existing
            } else {
                input = AVAudioMixerNode()
                audioEngine.attach(input)
                audioEngine.disconnectNodeOutput(delayNode)
                audioEngine.connect(delayNode, to: input, fromBus: 0, toBus: 0, format: format)
                audioEngine.connect(input, to: reverbNode, format: format)
                reverbIn = input
            }
            //the output mixer: the dry or delay bus made one; otherwise one goes in after the reverb
            let output: AVAudioMixerNode
            if let existing = outputMixer {
                output = existing
            } else {
                output = AVAudioMixerNode()
                audioEngine.attach(output)
                audioEngine.disconnectNodeOutput(reverbNode)
                audioEngine.connect(reverbNode, to: output, fromBus: 0, toBus: 0, format: format)
                connectToOutput(output, format: format)
                outputMixer = output
            }
            //the split: a gain mixer in front of each reverb (only a mixer has a level of its own)
            let toReverb = AVAudioMixerNode()
            let toSpatial = AVAudioMixerNode()
            let spatial = AVAudioUnitReverb()
            spatial.loadFactoryPreset(.cathedral)
            spatial.wetDryMix = 100 //reverb only: the sound itself arrives by the other buses
            let source = AVAudioMixerNode()
            let env = AVAudioEnvironmentNode()
            for node in [toReverb, toSpatial, spatial, source, env] as [AVAudioNode] { audioEngine.attach(node) }
            audioEngine.disconnectNodeOutput(input)
            audioEngine.connect(input, to: [
                AVAudioConnectionPoint(node: toReverb, bus: 0),
                AVAudioConnectionPoint(node: toSpatial, bus: 0)
            ], fromBus: 0, format: format)
            audioEngine.connect(toReverb, to: reverbNode, format: format)
            audioEngine.connect(toSpatial, to: spatial, format: format)
            audioEngine.connect(spatial, to: source, format: format)
            //the environment takes one mono source per input; the mixer sums the reverb's stereo return to mono
            let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1) ?? format
            audioEngine.connect(source, to: env, format: mono)
            audioEngine.connect(env, to: output, fromBus: 0, toBus: output.nextAvailableInputBus, format: format)
            source.renderingAlgorithm = .HRTFHQ
            source.reverbBlend = 0
            source.position = AVAudio3DPoint(x: 0, y: 0, z: -1) //straight ahead, one unit away
            env.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
            env.listenerVectorOrientation = AVAudio3DVectorOrientation(forward: AVAudio3DVector(x: 0, y: 0, z: -1), up: AVAudio3DVector(x: 0, y: 1, z: 0))
            env.reverbParameters.enable = false
            env.distanceAttenuationParameters.distanceAttenuationModel = .exponential
            env.distanceAttenuationParameters.rolloffFactor = 0 //no attenuation by distance: the mix below does that
            env.distanceAttenuationParameters.referenceDistance = 1
            reverbGain = toReverb
            spatialGain = toSpatial
            spatialReverb = spatial
            spatialSource = source
            environment = env
            hasSpatialBus = true
            set(spatialMix: 0) //all main reverb until asked otherwise
        }

        let channelFormat = contentSampleRate.flatMap { AVAudioFormat(standardFormatWithSampleRate: $0, channels: 2) }
        // Create channels
        for i in 0..<withChannelTotal {
            let channel = Channel(id: i, pitchMode: withPitchMode)
            channels.append(channel)
            
            // Attach channel nodes to the engine
            channel.attachNodes(to: audioEngine)
            
            // Connect channel nodes (to both buses when there is a dry bus, and the delay bus when there is one)
            channel.connectNodes(to: mainMixer, dryMixer: dryMixer, delayMixer: delayMixer, format: channelFormat)
        }
        if let channelFormat, let first = channels.first {
            print("XvAudioSystem: channels run at", channelFormat.sampleRate, "Hz; player output", first.playerOutputDescription, "; output mixer", mainMixer.outputFormat(forBus: 0).sampleRate, "Hz")
        }
        
        // Start the audio engine
        do {
            try audioEngine.start()
        } catch {
            print("Error starting audio engine: \(error.localizedDescription)")
        }
        if XvmAudioSystem.logMissedChunks || XvmAudioSystem.logClicks, let unit = audioEngine.outputNode.audioUnit { RenderWatch.shared.watch(unit) }
        
        return audioEngine.outputNode.audioUnit
    }
   
    
    func getChannels() -> [Channel] {
        return channels
    }
    
    func isRunning() -> Bool {
        return audioEngine.isRunning
    }
    
    func startEngine() {
        if !audioEngine.isRunning {
            do {
                try audioEngine.start()
            } catch {
                print("Error starting audio engine: \(error.localizedDescription)")
            }
        }
    }
    
    func stopEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
    }
    
    //MARK: - FX
    func setLowPassFilter(frequency: Float) {
        if let filterParams = lpfNode.bands.first {
            filterParams.frequency = frequency
        }
    }
    
    func set(delayWetDryMix:Float) {
        delayNode.wetDryMix = delayWetDryMix * 100
    }
    func setDelayBpm(bpm: Double, subdivision: Double = 1.0) {
        // Ensure BPM is valid
        guard bpm > 0 else {
            print("Engine: Error: Invalid BPM")
            return
        }
        
        // Calculate seconds per beat
        let secondsPerBeat = 60.0 / bpm
        
        // Calculate delay time based on the subdivision (e.g., quarter note, eighth note)
        let delayTime = secondsPerBeat / subdivision
        
        if (delayTime > 2.0) {
            print("Engine: Error: Delay time cannot be more than 2.0")
            return
        }
        
        // Ensure delay time is within the allowable range
        delayNode.delayTime = delayTime
    }
    func set(delayFeedback:Float) {
        delayNode.feedback = delayFeedback
    }
    ///How much of the delay's return also goes into the reverb, 0 to 1 (delay bus only).
    func set(delayReverbSend:Float) {
        guard let delayReturn, let delayReturnToReverb else { return }
        delayReturn.destination(forMixer: delayReturnToReverb.mixer, bus: delayReturnToReverb.bus)?.volume = max(0, min(1, delayReverbSend))
        if let delayReturnToOutput {
            delayReturn.destination(forMixer: delayReturnToOutput.mixer, bus: delayReturnToOutput.bus)?.volume = 1
        }
    }
    ///The delay's own low-pass on its echoes, in Hz (10 to 22050): each echo darker than the last.
    func set(delayLowPassHz:Float) {
        delayNode.lowPassCutoff = min(max(delayLowPassHz, 10), 22050)
    }
    func set(reverbWetDryMix:Float) {
        reverbNode.wetDryMix = reverbWetDryMix * 100
    }
    func set(reverbMode:AVAudioUnitReverbPreset) {
        reverbNode.loadFactoryPreset(reverbMode)
    }

    ///The reverb return's high-pass, 24 dB/octave (dry bus only). nil or 0 bypasses it.
    func setReverbHighPass(frequency: Float?) {
        guard let highPass = reverbHighPass else { return }
        for band in highPass.bands {
            if let frequency, frequency > 0 {
                band.frequency = frequency
                band.bypass = false
            } else {
                band.bypass = true
            }
        }
    }

    /* The reverb unit's own parameters (Apple's Reverb2), beyond the preset and the mix.
     Loading a preset sets all of them, so set these AFTER choosing a preset. */
    func setReverbParameter(_ parameter: AudioUnitParameterID, value: Float) {
        AudioUnitSetParameter(reverbNode.audioUnit, parameter, kAudioUnitScope_Global, 0, value, 0)
    }

    //MARK: - Spatial reverb bus (18 Oct 2026)

    /* How the reverb input is split, 0 to 1: 0 all to the main reverb, 1 all to the spatial
     reverb, equal power between. Spatial bus only. */
    func set(spatialMix: Float) {
        guard let reverbGain, let spatialGain else { return }
        let mix = min(max(spatialMix, 0), 1)
        let angle = mix * Float.pi / 2
        reverbGain.outputVolume = cos(angle)
        spatialGain.outputVolume = sin(angle)
    }

    /* Where the spatial reverb sits around the head: the azimuth in degrees clockwise from
     straight ahead (0 ahead, 90 right, 180 behind, 270 left), the elevation in degrees up
     from the ear line, one unit away. Spatial bus only. */
    func setSpatial(azimuthDegrees: Float, elevationDegrees: Float) {
        guard let spatialSource else { return }
        let azimuth = azimuthDegrees * Float.pi / 180
        let elevation = min(max(elevationDegrees, -90), 90) * Float.pi / 180
        //the listener faces -z; x is right, y is up
        spatialSource.position = AVAudio3DPoint(x: sin(azimuth) * cos(elevation),
                                                y: sin(elevation),
                                                z: -cos(azimuth) * cos(elevation))
    }

    ///The spatial reverb's preset (spatial bus only). As with the main reverb, set its finer parameters after this.
    func set(spatialReverbMode: AVAudioUnitReverbPreset) {
        spatialReverb?.loadFactoryPreset(spatialReverbMode)
    }

    ///The spatial reverb unit's own parameters (Apple's Reverb2), as setReverbParameter for the main reverb.
    func setSpatialReverbParameter(_ parameter: AudioUnitParameterID, value: Float) {
        guard let spatialReverb else { return }
        AudioUnitSetParameter(spatialReverb.audioUnit, parameter, kAudioUnitScope_Global, 0, value, 0)
    }
    
    //MARK: - FFT
    private func setupFFT() {
        let bufferSize: AVAudioFrameCount = 1024
        fftProcessor = FFTProcessor(bufferSize: Int(bufferSize))
        
        mainMixer.installTap(onBus: 0, bufferSize: bufferSize, format: mainMixer.outputFormat(forBus: 0)) { [weak self] buffer, _ in
            guard let self = self, let fft = self.fftProcessor else { return }

            // Step 1: Get magnitudes (power spectrum)
            let magnitudes = fft.performFFT(buffer: buffer)

            // Step 2: Convert to dB
            var dbValues = [Float](repeating: 0.0, count: magnitudes.count)
            var zeroRef: Float = 1.0 // Reference value, usually 1.0
            vDSP_vdbcon(magnitudes, 1, &zeroRef, &dbValues, 1, vDSP_Length(magnitudes.count), 0) // 0 = power

            // Step 3 (optional): Clamp to visible range
            let minDb: Float = -80
            let maxDb: Float = 0
            let clampedDb = dbValues.map { max(min($0, maxDb), minDb) }

            //let avgDb = clampedDb.prefix(10).reduce(0, +) / Float(clampedDb.prefix(10).count)
            //print("FFT dB Avg (first 10 bins):", avgDb, "Count:", clampedDb.count)
            
            //send to parent
            delegate?.fftDidUpdate(withDecibelArray: clampedDb)
        }
    }

    
    func disableFFT() {
        mainMixer.removeTap(onBus: 0)
        fftProcessor = nil
    }

}

