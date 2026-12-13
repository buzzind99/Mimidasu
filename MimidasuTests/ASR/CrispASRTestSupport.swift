import Foundation
@testable import Mimidasu

// Shared helpers for the `CrispASREngine` suites that drive the engine
// over the scripted fake library: mutex-guarded state reads, the
// utterance drivers, and the prepared-engine construction every such
// suite spelled identically.

/// Reads engine state under its mutex — jobs mutate it on their queues.
func crispEngineState<T>(
    _ engine: CrispASREngine, _ read: (CrispASREngine.State) -> T
) -> T {
    engine.state.withLock { current in read(current) }
}

func crispDiscardUtterance(in engine: CrispASREngine) {
    engine.state.withLock { current in engine.discardUtterance(&current) }
}

func crispFinalizeUtterance(in engine: CrispASREngine, through end: Int) {
    engine.state.withLock { current in engine.finalizeUtterance(&current, end: end) }
}

/// A prepared engine over `library` with its stream open, over a throwaway
/// model file in the caller's temporary directory.
func makePreparedCrispEngine(
    _ library: FakeCrispASRLibrary, in tmp: TemporaryDirectory
) throws -> CrispASREngine {
    let modelURL = try tmp.write(Data("gguf".utf8), named: "model.gguf")
    let engine = try CrispASREngine(modelPath: modelURL, library: library)
    try engine.prepare()
    try engine.openStream()
    return engine
}
