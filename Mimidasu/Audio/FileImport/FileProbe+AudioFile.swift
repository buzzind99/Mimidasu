import AVFoundation
import Foundation

extension FileProbe {

    /// Header probe for files the asset layer cannot open but the
    /// sequential audio-file reader can (lossless and ADTS audio).
    /// Refusals are classified by what is known: a container family the
    /// platform cannot demux at all is unsupported; when the asset
    /// layer did open the file, the container parsed and the codec is
    /// at fault; when neither layer opened a file whose extension names
    /// a supported format, the file is corrupt; anything else is an
    /// unsupported container.
    static func probeAudioFile(
        url: URL, fileSize: Int64, assetOpened: Bool
    ) -> FileProbeOutcome {
        let pathExt = url.pathExtension.lowercased()
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            if knownUnsupportedExtensions.contains(pathExt) {
                return .failed(.unsupportedContainer(ext: pathExt))
            }
            if knownSupportedExtensions.contains(pathExt) {
                return .failed(assetOpened ? .undecodableCodec : .corruptAfterHeader)
            }
            if assetOpened {
                return .failed(.undecodableCodec)
            }
            return .failed(.unsupportedContainer(ext: pathExt.isEmpty ? nil : pathExt))
        }

        guard let durationMS = audioFileDurationMS(audioFile) else {
            return .failed(.corruptAfterHeader)
        }
        switch durationVerdict(
            estimateMS: durationMS, preciseMS: durationMS, providesPrecise: true
        ) {
        case .accept:
            break
        case .overCap:
            return .failed(.overDurationCap)
        case .unknown:
            return .failed(.durationUnknown)
        }
        guard readFirstAudioFileBuffer(audioFile) else {
            return .failed(.corruptAfterHeader)
        }

        let formatID = audioFile.fileFormat.streamDescription.pointee.mFormatID
        let sourceExt = extMap(
            avType: fourCCString(formatID), fileExtension: url.pathExtension
        )
        let result = FileProbeResult(
            url: url,
            durationMS: durationMS,
            sourceExt: sourceExt,
            fileSizeBytes: fileSize,
            trackReadout: "Audio · \(codecName(subtype: formatID))",
            formatReadout: sourceExt.uppercased()
        )
        return .ready(result, route: .audioFile)
    }

    /// Duration implied by the audio-file header, or nil when the
    /// header carries no usable frame count or rate.
    private static func audioFileDurationMS(_ audioFile: AVAudioFile) -> Int? {
        let frames = audioFile.length
        let sampleRate = audioFile.fileFormat.sampleRate
        guard frames > 0, sampleRate > 0, sampleRate.isFinite else { return nil }
        return clampedDurationMS(fromSeconds: Double(frames) / sampleRate)
    }

    /// Reads one buffer from the head of the file. True only when
    /// samples actually arrive.
    private static func readFirstAudioFileBuffer(_ audioFile: AVAudioFile) -> Bool {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: audioFile.processingFormat, frameCapacity: 4096
        ) else {
            return false
        }
        do {
            _ = try audioFile.read(into: buffer)
        } catch {
            return false
        }
        return buffer.frameLength > 0
    }
}
