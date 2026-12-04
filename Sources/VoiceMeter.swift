import AVFoundation

/// Microphone level against an adaptive noise floor: drives the level bars and the
/// silence auto-stop for every engine.
struct VoiceMeter {
    private var floorDB: Float?

    /// The level for the HUD (0...1) and whether the buffer sounds like voice.
    mutating func measure(_ buf: AVAudioPCMBuffer) -> (level: Double, voice: Bool)? {
        guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return nil }
        let n = Int(buf.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += ch[i] * ch[i] }
        let db = 10 * log10(max(sum / Float(n), 1e-10))
        // The floor starts at the first buffer's level, drops immediately to quieter
        // levels, and rises slowly (~1.2 dB/s at 4096-frame buffers) to absorb steady noise.
        var floor = floorDB ?? db
        floor = db < floor ? db : floor + 0.1
        floorDB = floor
        // A quiet input stays calm; actual voice energy expands the ribbon smoothly.
        let relative = max(0, (db - max(-60, floor + 3)) / 30)
        let absolute = max(0, (db + 60) / 45) * 0.25
        return (Double(min(1, max(relative, absolute))), db > floor + 10 && db > -55)
    }
}
