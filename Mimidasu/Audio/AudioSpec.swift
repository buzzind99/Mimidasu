/// The mono sample rate the capture pipeline delivers and the ASR engines
/// consume. Single owner: the capture target rate, the engine's integer
/// rate, and the session clock all derive from this value.
enum AudioSpec {
    static let sampleRate: Double = 16000
}
