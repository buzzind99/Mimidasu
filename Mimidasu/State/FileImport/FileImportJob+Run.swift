import Foundation

/// Everything one producer pass carries between its stages: the checked-out
/// engine lane, the decode lane once it opens, the sibling writer, the
/// frozen press snapshot, the seams, the run latches, and the per-run
/// mapping state (sentence indexes, raw count, ETA smoothing). The decoder
/// slot stays empty until the decode lane opens; a classification reached
/// before that (decoder-init failure) reads only the writer and seams.
private struct FileImportRunContext {
    var decoder: (any FileImportDecoding)?
    var engine: any FileImportASR
    var writer: FileImportWriter
    var prepared: PreparedPress
    var seams: FileImportJobSeams
    var flags: FileImportRunFlags
    var anchorSeconds: Double = 0
    var mapper = FileImportMapper()
    var eta = FileImportETA()
}

extension FileImportJob {
    /// Producer tuning: 60-second decode windows, 12-second forced pieces,
    /// one-second decode pulls, and the decoded-samples backstop at the
    /// six-hour cap plus a five-percent margin.
    nonisolated static let windowSamples = 60 * 16000
    nonisolated static let pieceCapSamples = 12 * 16000
    nonisolated static let chunkPullSamples = 16000
    nonisolated static let backstopSamples = 6 * 3600 * 16000 * 105 / 100

    private struct Piece {
        var startS: Double
        var endS: Double
    }

    /// Records the failure that raced a cancellation so the app model can
    /// surface its reason after the prompt resolves.
    func noteProducerFailure(_ notice: FileImportCopy.Notice) {
        pendingFailureNotice = notice
    }

    /// The stopped-rail state behind the keep/discard prompt: the drained
    /// persist count is the number the prompt asks about.
    func showPrompting(savedCount: Int, notice: FileImportCopy.Notice?) {
        publish { current in
            current.jobState = .prompting
            current.progress = self.makeProgress(FileImportProgressDraft(
                state: .prompting,
                processedMS: current.progress?.processedMS ?? 0,
                totalMS: current.durationMS ?? 0,
                saved: savedCount,
                eta: nil,
                indeterminate: false
            ))
            current.noticeTitle = notice?.title
            current.noticeBody = notice?.body
        }
    }

    // MARK: - Producer

    /// The single producer pass: checkout, streaming decode, then the
    /// drained classification. Runs detached; every staging write hops to
    /// the main actor, every finalize verb is awaited there too.
    nonisolated func runProducer(
        prepared: PreparedPress, url: URL, seams: FileImportJobSeams,
        flags: FileImportRunFlags
    ) async {
        let writer = FileImportWriter(store: seams.store, appendFn: seams.appendFn)
        writer.begin(metadata: Self.metadata(for: prepared, url: url))
        let engine: any FileImportASR
        do {
            engine = try await seams.checkoutFn(prepared.modelURL) { !flags.isCancelled }
        } catch {
            await checkoutFailed(flags: flags, seams: seams)
            return
        }
        guard await publishPreparingIfNotStopped(writer: writer, flags: flags) else { return }
        // Identity revalidation: the file on disk must still be the file
        // the press stat captured — a swap since checkout restages before
        // a single sample decodes.
        guard seams.statFn(url) == prepared.stat else {
            await restageFileUnavailable(writer: writer, flags: flags)
            return
        }
        if await cancelBeforeTranscribing(decoder: nil, writer: writer, flags: flags) {
            return
        }
        var context = FileImportRunContext(
            decoder: nil, engine: engine, writer: writer,
            prepared: prepared, seams: seams, flags: flags
        )
        do {
            context.decoder = try await seams.makeDecoder(prepared.probe, prepared.route, url)
        } catch {
            if await cancelBeforeTranscribing(
                decoder: context.decoder, writer: writer, flags: flags
            ) {
                return
            }
            await classify(death: .decode, context: context)
            return
        }
        guard await publishTranscribingIfNotStopped(
            decoder: context.decoder, writer: writer, flags: flags
        ) else { return }
        if await cancelBeforeTranscribing(
            decoder: context.decoder, writer: writer, flags: flags
        ) {
            return
        }
        await runDecodeLoop(context: &context)
    }

    private nonisolated func checkoutFailed(
        flags: FileImportRunFlags, seams: FileImportJobSeams
    ) async {
        if flags.isQuitRequested {
            return
        }
        if flags.isCancelled {
            await hop { [weak self] in
                self?.showRestage(notice: FileImportCopy.cancelledWhileLoading)
            }
        } else {
            await hop { [weak self] in
                self?.showRestage(notice: FileImportCopy.modelLoadFailed)
            }
        }
        await fireTerminal(.restaged)
    }

    private nonisolated func runDecodeLoop(
        context: inout FileImportRunContext
    ) async {
        guard let decoder = context.decoder else {
            await classify(death: .decode, context: context)
            return
        }
        context.anchorSeconds = await decoder.startOffsetSeconds
        var death: FileImportCauseKind?
        do {
            try await streamWindows(context: &context)
        } catch let signal as FileImportRunSignal {
            if case let .producerDied(kind) = signal {
                death = kind
            }
        } catch {
            death = .decode
        }
        await context.decoder?.cancel()
        await classify(death: death, context: context)
    }

    /// One streaming pass: pull one-second chunks into the window buffer,
    /// process full 60-second windows as they fill, then the partial tail
    /// window at end of stream. The cancel token is checked between chunks
    /// and between pieces; the decoded-samples backstop aborts the pass.
    private nonisolated func streamWindows(
        context: inout FileImportRunContext
    ) async throws {
        guard let decoder = context.decoder else {
            throw FileImportRunSignal.producerDied(.decode)
        }
        var buffer: [Float] = []
        buffer.reserveCapacity(Self.windowSamples)
        var windowStartSample = 0
        var sourceEnded = false
        while !sourceEnded {
            if context.flags.isCancelled {
                throw FileImportRunSignal.cancelled
            }
            let chunk: [Float]?
            do {
                chunk = try await decoder.nextChunk(maxSamples: Self.chunkPullSamples)
            } catch {
                throw FileImportRunSignal.producerDied(.decode)
            }
            guard let chunk else {
                sourceEnded = true
                break
            }
            buffer.append(contentsOf: chunk)
            if await decoder.totalHandedOut > Self.backstopSamples {
                throw FileImportRunSignal.producerDied(.backstop)
            }
            while buffer.count >= Self.windowSamples {
                let window = Array(buffer.prefix(Self.windowSamples))
                try await processWindow(
                    window, windowStartSample: windowStartSample, context: &context
                )
                buffer.removeFirst(Self.windowSamples)
                windowStartSample += Self.windowSamples
            }
        }
        guard !buffer.isEmpty else { return }
        try await processWindow(
            buffer, windowStartSample: windowStartSample, context: &context
        )
    }

    /// One window: VAD spans (or the forced-piece degradation when VAD is
    /// unavailable), per-piece decode and mapping into the writer, then the
    /// progress publication. Silent forced pieces skip their decode; the
    /// window's progress numerator advances regardless.
    private nonisolated func processWindow(
        _ window: [Float], windowStartSample: Int,
        context: inout FileImportRunContext
    ) async throws {
        let started = ContinuousClock.now
        let windowStartS = Double(windowStartSample) / 16000
        let windowDurationS = Double(window.count) / 16000
        var vadAbsent = false
        let pieces: [Piece]
        if !Self.hasLoudSlice(window) {
            // A window whose every second sits at the silence floor cannot
            // carry speech: skip the VAD pass entirely. Progress below
            // still advances past it.
            pieces = []
        } else {
            do {
                let spans = try context.engine.vadSpans(pcm: window)
                pieces = Self.pieces(fromSpans: spans, windowDurationS: windowDurationS)
            } catch {
                vadAbsent = true
                pieces = Self.pieces(fromSpans: [(startS: 0, endS: windowDurationS)],
                                     windowDurationS: windowDurationS)
            }
        }
        var decodedAnyPiece = false
        for piece in pieces {
            if context.flags.isCancelled {
                throw FileImportRunSignal.cancelled
            }
            let pcm = Self.slice(window, piece)
            guard !pcm.isEmpty else { continue }
            if vadAbsent, !Self.hasLoudSlice(pcm) {
                continue
            }
            decodedAnyPiece = true
            let segments: [DecodedSegment]
            do {
                segments = try context.engine.decodeSpan(pcm: pcm)
            } catch {
                throw FileImportRunSignal.producerDied(.spanDecode)
            }
            let sentences = context.mapper.map(
                segments: segments,
                pieceStartS: windowStartS + piece.startS,
                anchorS: context.anchorSeconds
            )
            try enqueue(sentences, writer: context.writer, flags: context.flags)
        }
        let processedMS = (windowStartSample + window.count) * 1000 / 16000
        let remainingSeconds = Double(
            max(0, context.prepared.probe.durationMS - processedMS)
        ) / 1000
        let etaSeconds = context.eta.update(
            mediaSeconds: windowDurationS,
            elapsed: ContinuousClock.now - started,
            isSpeechWindow: decodedAnyPiece,
            remainingSeconds: remainingSeconds
        )
        let saved = context.writer.persistedCount
        let state: FileImportJobState = context.flags.isCancelled ? .cancelling : .transcribing
        await hop { [weak self] in
            self?.showProgress(
                state: state, processedMS: processedMS, saved: saved,
                eta: etaSeconds, indeterminate: false
            )
        }
    }

    private nonisolated func enqueue(
        _ sentences: [Sentence], writer: FileImportWriter, flags: FileImportRunFlags
    ) throws {
        guard !sentences.isEmpty else { return }
        if flags.isCancelled {
            throw FileImportRunSignal.cancelled
        }
        if writer.isFailed {
            throw FileImportRunSignal.producerDied(.store)
        }
        guard writer.append(batch: sentences) else {
            throw FileImportRunSignal.producerDied(.store)
        }
    }

    // MARK: - Classification

    /// The drained terminal decision. Quit wins silently; a latched cancel
    /// token wins over producer death; otherwise the persisted count
    /// splits failures, and a clean pass classifies by raw segment count.
    private nonisolated func classify(
        death: FileImportCauseKind?, context: FileImportRunContext
    ) async {
        let writer = context.writer
        let seams = context.seams
        let flags = context.flags
        await hop { [weak self] in
            self?.showProgress(
                state: .finalizing, processedMS: self?.staging.progress?.processedMS ?? 0,
                saved: writer.persistedCount, eta: nil, indeterminate: false
            )
        }
        await writer.closeAndDrain()
        let ack = writer.persistedCount
        let row = writer.sessionID
        // The drained count is authoritative now: republish the finalizing
        // readout with it before classifying.
        await hop { [weak self] in
            self?.showProgress(
                state: .finalizing, processedMS: self?.staging.progress?.processedMS ?? 0,
                saved: ack, eta: nil, indeterminate: false
            )
        }
        // A writer failure the producer never raced (its latch landed after
        // the last enqueue check) still classifies as the store failure it
        // is, split by the same persisted count — including when a cancel
        // token raced ahead of the next enqueue.
        let effectiveDeath = death ?? (writer.isFailed ? FileImportCauseKind.store : nil)
        if flags.isQuitRequested {
            await settleForQuit(ack: ack, row: row, seams: seams)
            return
        }
        if flags.isCancelled {
            await cancelSequence(
                death: effectiveDeath, ack: ack, row: row, seams: seams, flags: flags
            )
            return
        }
        if let effectiveDeath {
            await failureSequence(death: effectiveDeath, context: context)
            return
        }
        await cleanSequence(context: context)
    }

    private nonisolated func settleForQuit(
        ack: Int, row: Int64?, seams: FileImportJobSeams
    ) async {
        if ack > 0, let row {
            _ = await seams.finalizeInterruptedFn(row)
        } else if let row {
            _ = await seams.deleteFn(row)
        }
    }

    /// Quit latched at a fire point: settle the row silently for quit
    /// instead of firing a terminal into a terminating model. Returns
    /// true when settled.
    private nonisolated func settledForQuit(
        flags: FileImportRunFlags, ack: Int, row: Int64?, seams: FileImportJobSeams
    ) async -> Bool {
        guard flags.isQuitRequested else { return false }
        await settleForQuit(ack: ack, row: row, seams: seams)
        return true
    }

    /// No token, producer died: zero persisted restages with the cause's
    /// copy; landed sentences finalize interrupted and auto-open.
    private nonisolated func failureSequence(
        death: FileImportCauseKind, context: FileImportRunContext
    ) async {
        let seams = context.seams
        let flags = context.flags
        let ack = context.writer.persistedCount
        let row = context.writer.sessionID
        if ack == 0 {
            if !flags.isQuitRequested {
                await hop { [weak self] in self?.showRestage(notice: death.notice) }
            }
            if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
                return
            }
            await fireTerminal(.restaged)
            return
        }
        guard let row else {
            await hop { [weak self] in
                self?.noteProducerFailure(
                    FileImportCopy.interruptionReason(death, savedCount: ack)
                )
            }
            if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
                return
            }
            await fireTerminal(.discarded)
            return
        }
        var landed = await seams.finalizeInterruptedFn(row)
        if !landed {
            landed = await seams.finalizeInterruptedFn(row)
        }
        if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
            return
        }
        await fireTerminal(landed ? .failedWithLanded(sessionID: row) : .finalizeLost)
    }

    /// Clean end of stream: no persisted sentences restages by raw count;
    /// otherwise the complete finalize runs (one retry), and its loss is
    /// the finalize-lost terminal.
    private nonisolated func cleanSequence(
        context: FileImportRunContext
    ) async {
        let seams = context.seams
        let flags = context.flags
        let ack = context.writer.persistedCount
        let row = context.writer.sessionID
        let prepared = context.prepared
        let rawCount = context.mapper.rawCount
        if ack == 0 {
            let notice = rawCount == 0
                ? FileImportCopy.noSpeech
                : FileImportCopy.noJapaneseSpeech
            if !flags.isQuitRequested {
                await hop { [weak self] in self?.showRestage(notice: notice) }
            }
            if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
                return
            }
            await fireTerminal(.restaged)
            return
        }
        guard let row else {
            if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
                return
            }
            await fireTerminal(.discarded)
            return
        }
        var landed = await seams.finalizeCompleteFn(row, prepared.probe.durationMS)
        if !landed {
            landed = await seams.finalizeCompleteFn(row, prepared.probe.durationMS)
        }
        if flags.isQuitRequested {
            // A landed complete finalize stands as-is; a lost one gets
            // the quit settle's interrupted finalize as its last chance.
            if !landed {
                await settleForQuit(ack: ack, row: row, seams: seams)
            }
            return
        }
        await fireTerminal(landed ? .completed(sessionID: row) : .finalizeLost)
    }

    /// Token latched: direct discard at zero persisted, otherwise the
    /// drain-then-prompt sequence. A racing producer failure is noted for
    /// the app model to surface after the prompt resolves.
    private nonisolated func cancelSequence(
        death: FileImportCauseKind?, ack: Int, row: Int64?,
        seams: FileImportJobSeams, flags: FileImportRunFlags
    ) async {
        if ack == 0 {
            await discardForCancel(
                death: death, ack: ack, row: row, seams: seams, flags: flags
            )
            return
        }
        guard let row else {
            await discardForCancel(
                death: death, ack: ack, row: row, seams: seams, flags: flags
            )
            return
        }
        let notice = death.map { cause in
            FileImportCopy.interruptionReason(cause, savedCount: ack)
        }
        // Install the answer continuation BEFORE publishing the prompt:
        // the answer can only be given once the prompt is up, and by then
        // the continuation is guaranteed to be waiting — no lost resume.
        let keep = await withCheckedContinuation { continuation in
            flags.setPromptContinuation(continuation)
            // Quit may have latched — and its hook's take already run —
            // between the classify check and this install: reclaim the
            // continuation here so the producer never parks on a prompt
            // that will never be presented. Take-first keeps the later
            // hook attempt from double-resuming.
            if flags.isQuitRequested {
                flags.takePromptContinuation()?.resume(returning: true)
            }
            Task { @MainActor [weak self] in
                // Termination already owns the surface: never present the
                // prompt into a teardown that has cleared it. The
                // continuation is installed, so the quit hook's
                // take-resume still reaches the parked producer.
                guard let self, !flags.isQuitRequested else { return }
                if let notice {
                    noteProducerFailure(notice)
                }
                showPrompting(savedCount: ack, notice: notice)
                onPromptRequest?(ack)
            }
        }
        if keep {
            await settlePromptKeep(row: row, ack: ack, seams: seams, flags: flags)
        } else {
            await settlePromptDiscard(row: row, ack: ack, seams: seams, flags: flags)
        }
    }

    /// Prompt answered keep: finalize the interrupted row (one retry), then
    /// let a quit latched during the finalize settle silently ahead of the
    /// terminal.
    private nonisolated func settlePromptKeep(
        row: Int64, ack: Int, seams: FileImportJobSeams, flags: FileImportRunFlags
    ) async {
        if flags.isQuitRequested {
            _ = await seams.finalizeInterruptedFn(row)
            return
        }
        var landed = await seams.finalizeInterruptedFn(row)
        if !landed {
            landed = await seams.finalizeInterruptedFn(row)
        }
        if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
            return
        }
        await fireTerminal(landed ? .interruptedKeep(sessionID: row) : .finalizeLost)
    }

    /// Prompt answered discard: honored even if quit latched while the
    /// producer was waking; a delete that keeps failing routes to the
    /// finalize-lost outcome (or a silent quit settle).
    private nonisolated func settlePromptDiscard(
        row: Int64, ack: Int, seams: FileImportJobSeams, flags: FileImportRunFlags
    ) async {
        let deleted = await deleteRowForDiscard(row: row, seams: seams)
        if deleted {
            await fireTerminal(.discarded, evenIfQuit: true)
            return
        }
        if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
            return
        }
        await fireTerminal(.finalizeLost)
    }

    /// Deletes one partial row at discard, retrying once like the finalize
    /// verbs. Returns whether the row is gone.
    private nonisolated func deleteRowForDiscard(
        row: Int64, seams: FileImportJobSeams
    ) async -> Bool {
        var deleted = await seams.deleteFn(row)
        if !deleted {
            deleted = await seams.deleteFn(row)
        }
        return deleted
    }

    /// The promptless cancel resolutions: at zero persisted the partial
    /// row deletes and a racing producer failure is noted first; either
    /// way quit settles silently ahead of the discard fire.
    private nonisolated func discardForCancel(
        death: FileImportCauseKind?, ack: Int, row: Int64?,
        seams: FileImportJobSeams, flags: FileImportRunFlags
    ) async {
        if let row {
            let deleted = await deleteRowForDiscard(row: row, seams: seams)
            if !deleted {
                if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
                    return
                }
                await fireTerminal(.finalizeLost)
                return
            }
        }
        if ack == 0, let death {
            await hop { [weak self] in self?.noteProducerFailure(death.notice) }
        }
        if await settledForQuit(flags: flags, ack: ack, row: row, seams: seams) {
            return
        }
        await fireTerminal(.discarded)
    }

    // MARK: - Piece arithmetic

    /// Whether any one-second slice of the buffer rises above the silence
    /// floor. A whole-buffer RMS average would dilute a short quiet
    /// utterance under the floor and skip its decode, so both the window
    /// gate and the forced-piece pre-gate read the peak slice instead —
    /// same total multiply-adds, early exit on the first loud slice.
    private nonisolated static func hasLoudSlice(_ window: [Float]) -> Bool {
        let sliceSamples = 16000
        var start = 0
        while start < window.count {
            let end = min(window.count, start + sliceSamples)
            var energy: Float = 0
            for sample in window[start ..< end] {
                energy += sample * sample
            }
            let rms = (energy / Float(end - start)).squareRoot()
            if rms > AudioLevels.silenceFloorRMS {
                return true
            }
            start = end
        }
        return false
    }

    /// Clamps spans to the window and splits each over the piece cap into
    /// sequential pieces from the span's start. Invalid spans drop out.
    private nonisolated static func pieces(
        fromSpans spans: [(startS: Double, endS: Double)], windowDurationS: Double
    ) -> [Piece] {
        let capS = Double(pieceCapSamples) / 16000
        var output: [Piece] = []
        for span in spans {
            var start = max(0, span.startS)
            let end = min(windowDurationS, span.endS)
            guard end > start else { continue }
            while end - start > capS {
                output.append(Piece(startS: start, endS: start + capS))
                start += capS
            }
            output.append(Piece(startS: start, endS: end))
        }
        return output
    }

    private nonisolated static func slice(_ window: [Float], _ piece: Piece) -> [Float] {
        let start = min(window.count, max(0, Int((piece.startS * 16000).rounded())))
        let end = min(window.count, max(start, Int((piece.endS * 16000).rounded())))
        guard end > start else { return [] }
        return Array(window[start ..< end])
    }

    private nonisolated static func metadata(for prepared: PreparedPress, url: URL) -> SessionMetadata {
        SessionMetadata(
            startedAt: prepared.pressedAt,
            sourceLang: TargetLanguage.japaneseCode,
            targetLang: prepared.storedTarget,
            model: prepared.picks.modelChoice.modelID,
            chunkMS: 160,
            name: url.lastPathComponent,
            sourceKind: .file,
            sourceExt: prepared.probe.sourceExt,
            fileSizeBytes: prepared.probe.fileSizeBytes
        )
    }

    // MARK: - Main-actor hops

    nonisolated func hop(_ body: @MainActor @escaping () -> Void) async {
        await MainActor.run { body() }
    }

    nonisolated func fireTerminal(
        _ outcome: FileImportTerminal, evenIfQuit: Bool = false
    ) async {
        await MainActor.run { [weak self] in
            guard let self else { return }
            if !evenIfQuit, flags.isQuitRequested {
                return
            }
            onTerminal?(outcome)
        }
    }
}
