import Foundation
@testable import Mimidasu

/// A fresh verdict store at a temporary URL (never the shared one).
func makeVerdictStore(
    in temporary: TemporaryDirectory, name: String = "verdicts.json"
) -> ModelVerifier.VerdictStore {
    ModelVerifier.VerdictStore(url: temporary.fileURL(name))
}
