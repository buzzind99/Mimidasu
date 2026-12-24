import Foundation
@testable import Mimidasu
import Testing

@MainActor
final class UpdateAsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    private(set) var isEntered = false

    func wait() async {
        if isOpen { return }
        isEntered = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

struct UpdateFixture {
    let model: AppModel
    let directory: URL
    let staging: URL
    let retirement: ModelLegacyRetirement
    let root: URL
}

@MainActor
func makeUpdateFixture(
    suite: String,
    includeLite: Bool = false,
    legacyPresent: Bool = false,
    currentPresent: Bool = false
) throws -> UpdateFixture {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("mimidasu-update-\(UUID().uuidString)", isDirectory: true)
    let directory = root.appendingPathComponent("models", isDirectory: true)
    let staging = root.appendingPathComponent("model-staging", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    if legacyPresent {
        try Data("legacy".utf8).write(
            to: directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
        )
    }
    if includeLite {
        try Data("lite".utf8).write(
            to: directory.appendingPathComponent(ASRModelArtifact.senseVoiceSmall.ggufFileName)
        )
    }
    if currentPresent {
        try Data("v15".utf8).write(
            to: directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
        )
    }
    let retirement = ModelLegacyRetirement(
        defaults: UserDefaults(suiteName: "test.\(suite).\(UUID().uuidString)")!
    )
    let model = makeIdleModel(
        suite: suite,
        makeSessionController: { live, latency, _, translationQueue in
            SessionController(
                live: live, latency: latency, translationQueue: translationQueue,
                quarantine: ASRRuntimeQuarantine()
            )
        },
        initialResolvedModelResolve: updateTestResolver(
            directory: directory, includeLite: includeLite
        ),
        modelFilesDirectory: directory,
        legacyRetirement: retirement,
        modelStagingDirectory: staging
    )
    return UpdateFixture(
        model: model, directory: directory, staging: staging,
        retirement: retirement, root: root
    )
}

@MainActor
func stubDownloaders(_ model: AppModel) {
    let verdicts = model.modelVerdictStore
    model.modelTransfers.hooks.makeDownloader = { choice, artifact, epoch, mode in
        ModelDownloader(
            choice: choice, artifact: artifact, epoch: epoch, mode: mode,
            verdictStore: verdicts,
            makeSession: { delegate in
                URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            },
            makeTask: { _ in nil }
        )
    }
}

@MainActor
func updateTestResolver(
    directory: URL, includeLite: Bool
) -> @Sendable (ASRModelChoice) -> ResolvedASRModel? {
    { choice in
        switch choice {
        case .haas:
            let current = directory.appendingPathComponent(ASRModelArtifact.haasV15.ggufFileName)
            if FileManager.default.fileExists(atPath: current.path) {
                return ResolvedASRModel(
                    choice: .haas, artifact: .haasV15, url: current, source: .downloaded
                )
            }
            let legacy = directory.appendingPathComponent(ASRModelArtifact.haasV10.ggufFileName)
            if FileManager.default.fileExists(atPath: legacy.path) {
                return ResolvedASRModel(
                    choice: .haas, artifact: .haasV10, url: legacy, source: .downloaded
                )
            }
            return nil
        case .lite:
            guard includeLite else { return nil }
            let url = directory.appendingPathComponent(
                ASRModelArtifact.senseVoiceSmall.ggufFileName
            )
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return ResolvedASRModel(
                choice: .lite, artifact: .senseVoiceSmall, url: url, source: .downloaded
            )
        case .full:
            return nil
        }
    }
}

enum UpdateTestError: Error {
    case moveFailed
}

extension ModelTransferRegistry.TransferState {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}
