enum FileImportJobState: Equatable, Sendable {
    case staged
    case preflight
    case checkingOut
    case preparing
    case transcribing
    case cancelling
    case prompting
    case finalizing
    case done
}

struct FileImportPicks: Equatable, Sendable {
    var modelChoice: ASRModelChoice
    var translateAfter: Bool = true
    var targetLang: String
    var provider: RetranslateEngine
}

struct FileImportProgress: Equatable, Sendable {
    var jobState: FileImportJobState
    var processedMS: Int
    var totalMS: Int
    var sentencesSaved: Int?
    var etaSeconds: Int?
    var isIndeterminate: Bool
    var elapsedSeconds: Int
}

struct FileImportStaging: Equatable, Sendable {
    var probeOutcome: FileProbeOutcome?
    var isProbing: Bool
    var picks: FileImportPicks
    var jobState: FileImportJobState
    var progress: FileImportProgress?
    var noticeTitle: String?
    var noticeBody: String?
    var phase2Running: Bool
    var failureReason: FileProbeFailure?
    var fileName: String
    var trackReadout: String?
    var formatReadout: String?
    var durationMS: Int?
    var fileSizeBytes: Int64?
    var swapRejection: FileProbeFailure?
}
