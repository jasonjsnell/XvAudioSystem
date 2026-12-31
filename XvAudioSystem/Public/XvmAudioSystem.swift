import Foundation
import AudioToolbox
import AVFoundation

public protocol XvAudioSystemDelegate: AnyObject {
    func soundDidPlay(name: String, volume: Float, pitch: Float, pan: Float, filterCutoff:Float)
    func fftDidUpdate(withDecibelArray:[Float])
}

public class XvmAudioSystem: EngineDelegate {
    
    public weak var delegate: XvAudioSystemDelegate?

    ///CHANNEL | a line when a channel is handed to a new sound while its last one is still sounding and has to be cut (26 Oct 2026, additive, testing).
    public static var logChannelCuts = false

    /* AUDIO | a line when the render thread misses a chunk (30 Dec 2026, additive, testing; Jason: pops that
     "musicians pick up on"). Sound is made in chunks (the IO buffer); a chunk that is not finished in
     time, or that the system skips, is a gap in the output, heard as a pop. With this true, set
     before setup, the output is watched and a line is printed within half a second of each miss,
     with the time of day. No line at a pop means the pop is in a sound itself, not a missed chunk. */
    public static var logMissedChunks = false

    /* AUDIO | CLICK | a line when the finished output itself has a click in it (31 Dec 2026, additive, testing;
     Jason: pops in a journey with no missed chunk and no cut channel in the log). With this true, set
     before setup, the samples going out to the speaker are read one by one (RenderWatch, in Engine.swift).
     A click is one sample that jumps away from the smooth line of the samples around it, far more than
     the sound just before it and just after it does. It is found however loud the music is, which the
     app's own level meter could not do. Each line gives the time of day, the size of the jump, and what
     the framework last did before it: the last sound started, the last sound stopped while it was not
     silent, and the last large step in a channel's volume, each with how long before the click. A soft
     thump with no sharp edge is not found by this. label(channel:as:) gives a channel a name for these lines. */
    public static var logClicks = false

    ///Names what is playing on a channel, for the AUDIO | CLICK | lines only (31 Dec 2026, additive). Costs nothing with logClicks false.
    public func label(channel index: Int, as name: String) {
        guard XvmAudioSystem.logClicks else { return }
        SoundNotes.label(channel: index, as: name)
    }
    
    private let debug:Bool = false

    // Singleton instance
    public static let sharedInstance = XvmAudioSystem()
    private init() {}
    
    //pitch mode can be TimePitch (time stretch) or Varispeed (no time stretch)
    private var pitchMode:String = XvAudioConstants.kXvPitchModeTimePitch

    //init session
    private let sessionManager:SessionManager = SessionManager.sharedInstance
    
    // Engine and channels
    private let engine = Engine.sharedInstance
    private var channels: [Channel] = []

    // Channel management
    private var channelTotal: Int = 1

    //unchanged: the graph as it has always been, every channel through the effects
    public func setup(
        withChannelTotal: Int,
        withPitchMode:String = XvAudioConstants.kXvPitchModeTimePitch,
        enableFFT:Bool = false
    ) -> AudioUnit? {
        return setup(withChannelTotal: withChannelTotal, withPitchMode: withPitchMode, enableFFT: enableFFT, enableDryBus: false)
    }

    /* SEND AND RETURN (29 Sep 2026, opt-in). With enableDryBus, every channel feeds both
     the effects (low-pass, delay, reverb) and a dry bus that skips them, at levels set per
     sound (the wet/dry playSound, or set(wet:dry:forChannel:)). Sounds played with the
     ordinary playSound are fully wet and not dry, which sounds exactly as without it.
     Existing projects that call the setup above are unaffected. */
    public func setup(
        withChannelTotal: Int,
        withPitchMode:String = XvAudioConstants.kXvPitchModeTimePitch,
        enableFFT:Bool = false,
        enableDryBus:Bool
    ) -> AudioUnit? {
        return setup(withChannelTotal: withChannelTotal, withPitchMode: withPitchMode, enableFFT: enableFFT,
                     enableDryBus: enableDryBus, enableDelayBus: false)
    }

    /* DELAY SEND (7 Oct 2026, opt-in, additive). With enableDelayBus the delay is its own
     send and return beside the reverb: each sound sets how much of itself goes to it (the
     delay: of playSound, playBuffer or set(wet:dry:delay:forChannel:)), the delay runs
     echo-only, and its echoes go straight to the output, clean of the reverb. The plain
     wet path no longer passes through the delay. Sounds that send nothing to it are unchanged.
     Tempo: setDelayBpm; echoes: set(delayFeedback:); tone: set(delayLowPassHz:). */
    public func setup(
        withChannelTotal: Int,
        withPitchMode:String = XvAudioConstants.kXvPitchModeTimePitch,
        enableFFT:Bool = false,
        enableDryBus:Bool,
        enableDelayBus:Bool
    ) -> AudioUnit? {
        return setup(withChannelTotal: withChannelTotal, withPitchMode: withPitchMode, enableFFT: enableFFT,
                     enableDryBus: enableDryBus, enableDelayBus: enableDelayBus, enableSpatialBus: false)
    }

    /* SPATIAL REVERB (18 Oct 2026, opt-in, additive). With enableSpatialBus a second reverb
     sits beside the main one and is placed around the listener's head with HRTF rendering
     (headphones). set(spatialMix:) splits the reverb input between the two, equal power;
     setSpatial(azimuthDegrees:elevationDegrees:) moves the position. Nothing changes until
     the mix is moved off 0. See Engine for the graph. */
    public func setup(
        withChannelTotal: Int,
        withPitchMode:String = XvAudioConstants.kXvPitchModeTimePitch,
        enableFFT:Bool = false,
        enableDryBus:Bool,
        enableDelayBus:Bool,
        enableSpatialBus:Bool,
        contentSampleRate:Double? = nil //the rate the app's recordings are at (23 Oct 2026, additive); nil leaves the players at their default
    ) -> AudioUnit? {

        channelTotal = withChannelTotal
        pitchMode = withPitchMode

        // Setup the engine and channels
        if let remoteIOUnitForAudioBus:AudioUnit = engine.setup(withChannelTotal: channelTotal, withPitchMode: pitchMode, enableFFT: enableFFT, enableDryBus: enableDryBus, enableDelayBus: enableDelayBus, enableSpatialBus: enableSpatialBus, contentSampleRate: contentSampleRate) {
            
            if (enableFFT){
                engine.delegate = self
            }
            channels = engine.getChannels()
            
            return remoteIOUnitForAudioBus
            
        } else {
            print("XvAudioSystem: Error: Unable to get remoteIOUnitForAudioBus")
            return nil
        }
    }
    
    /* THE PLAYERS' FORMAT (23 Oct 2026, additive). What every channel's player plays at: a
     buffer in any other format is converted on each play (Channel.matched), which costs a
     resample every time. An app that keeps its buffers should convert them once with
     matchedToPlayers and keep the result. nil before setup. */
    public var playerFormat: AVAudioFormat? {
        channels.first?.playerOutputFormat
    }
    public func matchedToPlayers(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard let playerFormat else { return buffer }
        return Channel.matched(buffer, to: playerFormat)
    }

    public func isChannelAvailable() -> Bool {
        return getAvailableChannel() != nil
    }

    //play sound with pitch as a String
    public func playSound(
        name: String,
        volume: Float = 1.0,
        pitch: String = "C3",
        pan: Float = 0.0,
        loop: Bool = false,
        filterCutoff: Float = 20000
    ) -> Int {
        
        var convertedPitch:Float = 0.0
        
        if (pitchMode == XvAudioConstants.kXvPitchModeTimePitch){
            
            //time stretch uses pitch cents
            convertedPitch = 0.0 //pitch cents default, C3
            if let _pitchCents:Float = Utils.pitchShiftCents(target: pitch) {
                convertedPitch = _pitchCents
            }
            
        } else if (pitchMode == XvAudioConstants.kXvPitchModeVarispeed) {
            
            //varispeed uses rate
            convertedPitch = 1.0 //rate default, C3
            if let _rate:Float = Utils.varispeedRate(target: pitch) {
                convertedPitch = _rate
            }
        }
        
        return playSound(name: name, volume: volume, pitch: convertedPitch, pan: pan, loop: loop, filterCutoff: filterCutoff)
    }
    
    // Play sound
    //play sound with pitch as Float
    @discardableResult
    
    public func playSound(
        name: String,
        volume: Float = 1.0,
        pitch: Float = 0.0,
        pan: Float = 0.0,
        loop: Bool = false,
        filterCutoff: Float = 20000
    ) -> Int {
        //fully through the effects, as always
        return playSound(name: name, volume: volume, pitch: pitch, pan: pan, loop: loop, filterCutoff: filterCutoff, wet: 1.0, dry: 0.0)
    }

    /* The same, choosing how much goes through the effects (wet) and around them (dry),
     each 0 to 1. Needs the dry bus (setup with enableDryBus: true); without it the sound
     goes through the effects whatever wet and dry say. */
    @discardableResult
    public func playSound(
        name: String,
        volume: Float = 1.0,
        pitch: Float = 0.0,
        pan: Float = 0.0,
        loop: Bool = false,
        filterCutoff: Float = 20000,
        wet: Float,
        dry: Float,
        delay: Float = 0,
        highPassCutoff: Float = 20,
        fromSeconds: Double = 0 //27 Oct 2026, additive: start this far into the file (an interrupted line carries on)
    ) -> Int {

        guard let channel = getAvailableChannel() else {
            if debug { print("AUDIO SYS: All channels are busy.") }
            return -1
        }

        //make sure engine is running before calling the channel to play
        if !engine.isRunning() {
            engine.startEngine()
        }

        //channels are reused, so every sound sets its sends and its high-pass (9 Oct 2026, additive: 20 is none)
        if engine.hasDryBus || engine.hasDelayBus { channel.setSends(wet: wet, dry: dry, delay: delay) }
        channel.setHighPassFilter(frequency: highPassCutoff)

        if channel.playSound(name: name, volume: volume, pitch: pitch, pan: pan, loop: loop, filterCutoff: filterCutoff, fromSeconds: fromSeconds) {
            delegate?.soundDidPlay(name: name, volume: volume, pitch: pitch, pan: pan, filterCutoff: filterCutoff)
            return channel.id
        } else {
            return -1
        }
    }
    

    /* Plays audio the caller prepared in memory, instead of a named file (30 Sep 2026,
     additive). Returns the channel, or -1. Same settings as playSound; wet and dry need the
     dry bus. The buffer should be in the format a file of that kind loads in
     (AVAudioFile.processingFormat). */
    /// at (12 Oct 2026, additive): the host time to start at (AVAudioTime(hostTime:)), so several
    /// sounds asked for at different moments start on the same sample. Nil: as before.
    @discardableResult
    public func playBuffer(
        _ buffer: AVAudioPCMBuffer,
        volume: Float = 1.0,
        pitch: Float = 0.0,
        pan: Float = 0.0,
        loop: Bool = false,
        filterCutoff: Float = 20000,
        wet: Float = 1.0,
        dry: Float = 0.0,
        delay: Float = 0,
        highPassCutoff: Float = 20,
        at startTime: AVAudioTime? = nil
    ) -> Int {
        guard let channel = getAvailableChannel() else { return -1 }
        if !engine.isRunning() { engine.startEngine() }
        if engine.hasDryBus || engine.hasDelayBus { channel.setSends(wet: wet, dry: dry, delay: delay) }
        channel.setHighPassFilter(frequency: highPassCutoff) //channels are reused (9 Oct 2026, additive)
        return channel.playBuffer(buffer, volume: volume, pitch: pitch, pan: pan, loop: loop, filterCutoff: filterCutoff, at: startTime)
            ? channel.id : -1
    }

    // Get an available channel (not one that is reserved, 26 Oct 2026)
    private func getAvailableChannel() -> Channel? {
        return channels.first { !$0.isReserved() && $0.isAvailable() }
    }

    /* A CHANNEL OF ITS OWN (Odyssey, 26 Oct 2026, additive). A sound that repeats, such as a
     heartbeat, can be given one channel: reserveChannel takes a free channel out of the pool
     and returns its id (-1 if none is free), playBuffer(onChannel:) plays on it, and
     releaseChannel gives it back. Every beat then goes through the same player, pitch node,
     filters and sends, set once and left alone, instead of a different channel each time with
     its settings switched over from whatever sounded on it last. As on any channel, a sound
     still sounding when the next is played on it is cut off. No existing call changes: the
     pool simply no longer hands a reserved channel out. */
    public func reserveChannel() -> Int {
        guard let channel = getAvailableChannel() else { return -1 }
        channel.setReserved(true)
        return channel.id
    }

    public func releaseChannel(_ index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].setReserved(false)
    }

    ///Whether this channel is free to play (26 Oct 2026, additive): for a caller choosing among the channels it reserved.
    public func isAvailable(channel index: Int) -> Bool {
        guard index >= 0 && index < channels.count else { return false }
        return channels[index].isAvailable()
    }

    @discardableResult
    public func playBuffer(
        _ buffer: AVAudioPCMBuffer,
        volume: Float = 1.0,
        pitch: Float = 0.0,
        pan: Float = 0.0,
        loop: Bool = false,
        filterCutoff: Float = 20000,
        wet: Float = 1.0,
        dry: Float = 0.0,
        delay: Float = 0,
        highPassCutoff: Float = 20,
        at startTime: AVAudioTime? = nil,
        onChannel index: Int
    ) -> Int {
        guard index >= 0 && index < channels.count else { return -1 }
        let channel = channels[index]
        if !engine.isRunning() { engine.startEngine() }
        if engine.hasDryBus || engine.hasDelayBus { channel.setSends(wet: wet, dry: dry, delay: delay) }
        channel.setHighPassFilter(frequency: highPassCutoff)
        return channel.playBuffer(buffer, volume: volume, pitch: pitch, pan: pan, loop: loop, filterCutoff: filterCutoff, at: startTime)
            ? channel.id : -1
    }

    /* Frees one channel, by the id playSound returned (added 29 Sep 2026, additive: no
     existing call changes). Meant for a channel that has already been faded to silence
     with set(volume:forChannel:), such as a loop that has faded out, so the channel can be
     reused. Calling it on a sounding channel cuts it off. */
    public func stop(channel index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].stopPlayback()
    }

    ///A sounding channel's sends, each 0 to 1 (dry bus only; delay needs the delay bus).
    public func set(wet: Float, dry: Float, delay: Float = 0, forChannel index: Int) {
        guard engine.hasDryBus || engine.hasDelayBus, index >= 0 && index < channels.count else { return }
        channels[index].setSends(wet: wet, dry: dry, delay: delay)
    }

    /* A sounding channel's own low-pass filter, in Hz (20000 is open). Every channel has
     one; playSound sets it as a sound starts, and this moves it while the sound plays, e.g.
     to darken a long drone. Added 30 Sep 2026, additive. */
    public func set(filterCutoff: Float, forChannel index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].setLowPassFilter(frequency: filterCutoff)
    }

    /* A sounding channel's pitch (added 30 Sep 2026, additive). In varispeed mode this is
     the playback rate (1 as recorded, 2 an octave up, 0.5 an octave down); in time-pitch
     mode it is cents. Changing it while the sound is audible is heard as a jump, so set it
     while the channel is silent. */
    public func set(pitch: Float, forChannel index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].setPitch(pitch)
    }

    /* A sounding channel's own high-pass filter, in Hz (7 Oct 2026, additive). Every
     channel has one, bypassed until this is called; 20 or under bypasses it again. */
    public func set(highPassCutoff: Float, forChannel index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].setHighPassFilter(frequency: highPassCutoff)
    }

    ///A sounding channel's pan, -1 (left) to 1 (right). Added 30 Sep 2026, additive.
    public func set(pan: Float, forChannel index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].setPan(Swift.min(Swift.max(pan, -1), 1))
    }

    // Set volume for a channel
    public func set(volume: Float, forChannel index: Int) {
        guard index >= 0 && index < channels.count else { return }
        channels[index].setVolume(volume)
    }

    // FX
    public func set(reverbWetDryMix: Float) {
        engine.set(reverbWetDryMix: reverbWetDryMix)
    }
    public func set(reverbMode:AVAudioUnitReverbPreset) {
        engine.set(reverbMode: reverbMode)
    }
    /* THE REVERB'S FINER CONTROLS (30 Sep 2026, additive). A preset (set(reverbMode:)) sets
     all of these, so call them after choosing the preset. */

    ///How long low frequencies ring, in seconds (0.001 to 20).
    public func set(reverbDecayLowSeconds: Float) {
        engine.setReverbParameter(kReverb2Param_DecayTimeAt0Hz, value: min(max(reverbDecayLowSeconds, 0.001), 20))
    }
    ///How long high frequencies ring, in seconds (0.001 to 20). Shorter than the low decay sounds darker.
    public func set(reverbDecayHighSeconds: Float) {
        engine.setReverbParameter(kReverb2Param_DecayTimeAtNyquist, value: min(max(reverbDecayHighSeconds, 0.001), 20))
    }
    ///The shortest and longest early reflection delays, in seconds (0.0001 to 1): the size of the space.
    public func set(reverbMinDelaySeconds: Float, maxDelaySeconds: Float) {
        engine.setReverbParameter(kReverb2Param_MinDelayTime, value: min(max(reverbMinDelaySeconds, 0.0001), 1))
        engine.setReverbParameter(kReverb2Param_MaxDelayTime, value: min(max(maxDelaySeconds, 0.0001), 1))
    }
    ///The reverb's output level, in dB (-20 to 20).
    public func set(reverbGainDb: Float) {
        engine.setReverbParameter(kReverb2Param_Gain, value: min(max(reverbGainDb, -20), 20))
    }
    ///Which pattern of reflections the reverb uses (1 to 1000). A setting, not chance at
    ///play time: the same value always gives the same reverb.
    public func set(reverbReflectionPattern: Int) {
        engine.setReverbParameter(kReverb2Param_RandomizeReflections, value: Float(min(max(reverbReflectionPattern, 1), 1000)))
    }
    /* A 24 dB/octave high-pass on the reverb's return, in Hz, to keep its low end from
     muddying the mix. Needs the dry bus (setup with enableDryBus: true); nil or 0 turns
     it off, which is how it starts. */
    public func set(reverbHighPassFrequency: Float?) {
        engine.setReverbHighPass(frequency: reverbHighPassFrequency)
    }

    //MARK: Spatial reverb (18 Oct 2026, additive; needs setup with enableSpatialBus: true)

    ///Whether the spatial reverb bus was built.
    public var hasSpatialBus: Bool { engine.hasSpatialBus }
    ///How the reverb input is split, 0 to 1: 0 all main reverb, 1 all spatial, equal power between.
    public func set(spatialMix: Float) {
        engine.set(spatialMix: spatialMix)
    }
    ///The spatial reverb's position: azimuth in degrees clockwise from ahead (90 right, 180 behind, 270 left), elevation in degrees up.
    public func setSpatial(azimuthDegrees: Float, elevationDegrees: Float = 0) {
        engine.setSpatial(azimuthDegrees: azimuthDegrees, elevationDegrees: elevationDegrees)
    }
    ///The spatial reverb's preset. Set its decay and gain after it, as with the main reverb.
    public func set(spatialReverbMode: AVAudioUnitReverbPreset) {
        engine.set(spatialReverbMode: spatialReverbMode)
    }
    public func set(spatialReverbDecayLowSeconds: Float) {
        engine.setSpatialReverbParameter(kReverb2Param_DecayTimeAt0Hz, value: min(max(spatialReverbDecayLowSeconds, 0.001), 20))
    }
    public func set(spatialReverbDecayHighSeconds: Float) {
        engine.setSpatialReverbParameter(kReverb2Param_DecayTimeAtNyquist, value: min(max(spatialReverbDecayHighSeconds, 0.001), 20))
    }
    public func set(spatialReverbGainDb: Float) {
        engine.setSpatialReverbParameter(kReverb2Param_Gain, value: min(max(spatialReverbGainDb, -20), 20))
    }

    /* MASTER (8 Oct 2026, additive). A gain on everything the app plays, in dB (0 to
     start), and a peak limiter after it (off to start) that stops a loud moment from
     clipping. Use the gain to set the app's overall level; turn the limiter on with it. */
    public func set(masterGainDb: Float) {
        engine.set(masterGainDb: masterGainDb)
    }
    /// The render thread's buffer length in seconds (12 Oct 2026, additive): longer gives each render
    /// cycle more time (fewer dropped cycles and pops under load) for that much more latency. Call
    /// before or after setup. Returns what the system granted.
    @discardableResult
    public func set(ioBufferDuration seconds: TimeInterval) -> TimeInterval {
        return SessionManager.sharedInstance.set(preferredIOBufferDuration: seconds)
    }

    public func set(limiterEnabled: Bool) {
        engine.set(limiterEnabled: limiterEnabled)
    }
    /* MASTER EQ (29 Dec 2026, additive). Five bands on everything the app plays, after the master
     gain and before the limiter. Off to start: an app that never calls these hears no change.
     Each band is a low shelf, a bell or a high shelf, with a frequency in Hz, a gain in dB
     (-24 to 24) and, for a bell, a width in octaves (0.05 to 5). */
    public enum MasterEQShape { case lowShelf, bell, highShelf }
    /* The power spectrum of the sound after the master EQ (30 Dec 2026, additive): called for each audio
     buffer, about ten times a second, off the main thread, with one value per bin from 0 Hz to half
     the sample rate. Pass nil to stop; nothing is computed while it is nil. */
    public func set(outputSpectrum: ((_ power: [Float], _ sampleRate: Double) -> Void)?) {
        engine.set(outputSpectrum: outputSpectrum)
    }

    public func set(masterEQEnabled: Bool) {
        engine.set(masterEQEnabled: masterEQEnabled)
    }
    public func set(masterEQBand index: Int, shape: MasterEQShape, frequency: Float, gainDb: Float, bandwidthOctaves: Float = 1) {
        let type: AVAudioUnitEQFilterType
        switch shape {
        case .lowShelf: type = .lowShelf
        case .bell: type = .parametric
        case .highShelf: type = .highShelf
        }
        engine.set(masterEQBand: index, type: type, frequency: frequency, gainDb: gainDb, bandwidthOctaves: bandwidthOctaves)
    }
    /* A meter on the output (8 Oct 2026, additive, for tuning): called every so many
     seconds, on the audio thread, with that stretch's loudest peak and average level in
     dB full scale. nil turns it off. */
    public func set(outputMeter: ((_ peakDb: Float, _ rmsDb: Float) -> Void)?, everySeconds seconds: Double = 1) {
        engine.set(outputMeter: outputMeter, everySeconds: seconds)
    }

    public func set(delayWetDryMix:Float) {
        engine.set(delayWetDryMix: delayWetDryMix)
    }
    public func setDelayBpm(bpm: Double, subdivision: Double = 1.0) {
        engine.setDelayBpm(bpm: bpm, subdivision: subdivision)
    }
    public func set(delayFeedback:Float) {
        engine.set(delayFeedback: delayFeedback)
    }
    /* How much of the delay's echoes also go into the reverb, 0 to 1 (delay bus only). The
     echoes always reach the output clean; this adds a reverberated copy of them on top. */
    public func set(delayReverbSend:Float) {
        engine.set(delayReverbSend: delayReverbSend)
    }
    ///The delay's low-pass on its echoes, in Hz (10 to 22050). Each echo comes back darker.
    public func set(delayLowPassHz:Float) {
        engine.set(delayLowPassHz: delayLowPassHz)
    }
    public func setLowPassFilter(frequency: Float) {
        engine.setLowPassFilter(frequency: frequency)
    }

    // Handle interruptions
    public func beginInterruption() {
        engine.stopEngine()
    }

    public func endInterruption() {
        engine.startEngine()
    }

    //callback from Engine FFT
    public func fftDidUpdate(withDecibelArray: [Float]) {
        delegate?.fftDidUpdate(withDecibelArray: withDecibelArray)
    }
    // Shutdown
    public func shutdown() {
        // Fade out and stop channels
        for channel in channels {
            channel.setVolume(0.0)
            channel.stopPlaybackNow() //the engine stops next, so every player must be stopped first (14 Oct 2026)
        }
        engine.stopEngine()
    }
    
    //status debug
    public func getPercentageOfBusyChannels() -> Int {
        let total = channels.count
        guard total > 0 else { return 0 }
        let busy = channels.filter { !$0.isAvailable() }.count
        let percentage = (Double(busy) / Double(total)) * 100.0
        return Int(percentage.rounded())
    }
    
    public func outputStatus(){
        let engineState = engine.isRunning() ? "running" : "stopped"
        let total = channels.count
        let free = channels.filter { $0.isAvailable() }
        let active = channels.filter { !$0.isAvailable() }

        let activeIDs = active.map { String($0.id) }.joined(separator: ", ")
        let freeIDs = free.map { String($0.id) }.joined(separator: ", ")

        print("[AUDIO SYS] engine=\(engineState) | pitchMode=\(pitchMode) | channels total=\(total) | active=\(active.count) | free=\(free.count)")
        print("[AUDIO SYS] active IDs: \(activeIDs.isEmpty ? "none" : activeIDs)")
        print("[AUDIO SYS] free IDs: \(freeIDs.isEmpty ? "none" : freeIDs)")
    }
}

