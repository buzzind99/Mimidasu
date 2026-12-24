import Foundation

/// One file-identity snapshot taken at the Transcribe press, so a later
/// identity check can tell whether the file on disk is still the file that
/// was preflighted.
struct FileImportFileStat: Equatable, Sendable {
    var sizeBytes: Int64
    var modificationDate: Date?
    var pathExtension: String

    /// The on-disk identity of one URL, or nil when the file is gone or
    /// unreadable.
    static func capture(_ url: URL) -> FileImportFileStat? {
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        } catch {
            return nil
        }
        guard let size = values.fileSize else { return nil }
        return FileImportFileStat(
            sizeBytes: Int64(size),
            modificationDate: values.contentModificationDate,
            pathExtension: url.pathExtension.lowercased()
        )
    }
}

/// The decode lane the import job drives: 16 kHz mono float32 chunks in
/// stream order, plus the two timeline facts the mapper anchors on.
protocol FileImportDecoding: Sendable {
    func nextChunk(maxSamples: Int) async throws -> [Float]?
    var totalHandedOut: Int { get async }
    var startOffsetSeconds: Double { get async }
    func cancel() async
}

extension FileImportDecoding {
    /// Default teardown for decoders that hold no resources to release.
    func cancel() async {}
}

/// The ASR lane the import job drives: span decode and VAD over one PCM
/// buffer. Segment times are centiseconds relative to the buffer handed in.
protocol FileImportASR: Sendable {
    func decodeSpan(pcm: [Float]) throws -> [DecodedSegment]
    func vadSpans(pcm: [Float]) throws -> [(startS: Double, endS: Double)]
}

extension FileAudioDecoder: FileImportDecoding {
    /// The actor's own counter under the lane's name.
    var totalHandedOut: Int {
        totalSamplesDecoded
    }
}

extension CrispASREngine: FileImportASR {
    /// Span decode always runs in the source language: imports are
    /// Japanese by definition.
    func decodeSpan(pcm: [Float]) throws -> [DecodedSegment] {
        try decodeSpan(pcm: pcm, languageCode: TargetLanguage.japaneseCode)
    }
}

/// One checked-out import engine with the release of the borrower lease that
/// keeps it resident for the whole producer run. The producer awaits
/// `release` on every exit after a successful checkout.
struct CheckedOutImportEngine: Sendable {
    let engine: any FileImportASR
    let release: @Sendable () async -> Void
}

/// Every collaborator the import job reaches outside itself, injected so
/// tests drive the job against scripted fakes. The finalize verbs run on
/// the main actor because they mutate the archive projection's cache.
struct FileImportJobSeams: Sendable {
    var probeFn: @Sendable (URL, Bool) async -> FileProbeOutcome
    var makeDecoder: @Sendable (FileProbeResult, FileRoute, URL) async throws -> any FileImportDecoding
    var checkoutFn: @Sendable (URL, @escaping @Sendable () -> Bool) async throws -> CheckedOutImportEngine
    var resolveModel: @MainActor @Sendable (ASRModelChoice) -> ResolvedASRModel?
    var store: ArchiveStore
    /// The writer's durable batch landing, mirroring the store's batch
    /// append shape: every sentence of one piece lands or the call fails.
    var appendFn: @Sendable ([Sentence], Int64?, SessionMetadata) -> Int64?
    var statFn: @Sendable (URL) -> FileImportFileStat?
    var isStoreDegraded: @Sendable () -> Bool
    var finalizeCompleteFn: @MainActor (Int64, Int) -> Bool
    var finalizeInterruptedFn: @MainActor (Int64) -> Bool
    var deleteFn: @MainActor (Int64) -> Bool
}
