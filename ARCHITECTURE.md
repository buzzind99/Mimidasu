# Architecture

**Mimidasu** — a real-time Japanese livestream transcriber/translator for
macOS (Apple Silicon, 15.5+). Captures system audio via a Core Audio process
tap, streams it through a selectable ASR GGUF — **Lite** (SenseVoice-Small),
**Balanced** (Haas-ja-v1.5, default; existing Haas-ja-v1.0 installs keep
working and can opt in to the one-way update) or **Full** (FunASR-Nano) — via the
CrispASR 0.8.61 runtime with FireRedVAD endpointing, and translates
finalized sentences to a selectable target language (English by default)
with Apple's on-device Translation framework — or Apple Intelligence where
installed — or an optional cloud provider (Google Translate, DeepL, or a
first-class LLM provider) behind the
same provider seam (`TranslationEngine`). Ruby
annotations (romaji/furigana) and tap-to-lookup dictionary entries come
from a bundled IPADIC tokenizer plus a pinned JMDict/JMnedict SQLite DB,
which also powers a full-dictionary search (Japanese / romaji / English
gloss) in a two-mode reference window. Starred words persist to a
searchable Favorites store and render highlighted wherever Japanese text is
shown. Finalized sentences and their translations also persist to a local
SQLite **session archive** (Recent/Saved, multi-language re-translation)
that can be reopened, exported, and browsed without re-running capture, and
a live session can be paused and resumed without tearing down the capture
rig. A user-chosen audio or video file can be imported in its place and is
transcribed into an archived session through the same pipeline (see
File import).

## System overview

```
             system audio (whole mix minus Mimidasu)
                            │
                            ▼
             ┌─────────────────────────────┐
             │      SystemAudioCapture     │ Core Audio process tap;
             │  f32 mono 16 kHz, 160 ms    │ private aggregate device
             └──────────────┬──────────────┘
                            ▼
             ┌─────────────────────────────┐
             │        CrispASREngine       │ libcrispasr.dylib (dlopen);
             │  partials + endpoint finals │ FireRedVAD endpointing
             └──────────────┬──────────────┘
                            ▼
             ┌─────────────────────────────┐
             │        SentenceBuffer       │ one final = one sentence; session
             │                             │ sample-clock timestamps
             └──────────────┬──────────────┘
                            ▼
             ┌─────────────────────────────┐
             │       TranslationQueue      │ ja→target (EN default);
             │                             │ Apple on-device or cloud,
             │                             │ serialized
             └──────────────┬──────────────┘
                            ▼
             ┌─────────────────────────────┐
             │  AppModel + TranscriptPane  │ transcript, live partial,
             │        (@MainActor)         │ translations, meters, toasts
             └─────────────────────────────┘
```

Sidecars off the main flow:

- **ModelLocator / ModelVerifier / ModelDownloader** — resolve, SHA-256
  verify, and download the chosen GGUF.
- **ReadingAnnotator + DictionaryStore + JMDictLookup** — ruby annotation
  and tap-to-lookup over the tokenizer and dictionary DBs.
- **DictionarySearchEngine (+ FTS5 gloss index)** — full-dictionary search
  behind the reference window's Dictionary mode: a staged candidate ladder
  over the same prepared DB (exact / prefix / lemma-retry / gloss), with
  scope, Match kind, JLPT, POS, and name-type filters.
- **FavoritesStore / FavoritesDatabase / FavoriteIdentity /
  FavoritesPromotion** — starred words: SQLite persistence, one identity
  value behind star/highlight/promotion, transcript highlight matching,
  Favorite-first lookup ranking.
- **RetranslateCoordinator + RetranslateAppleSessions + the re-translate
  lane** — manual re-translate of a finalized Sentence through a selected
  provider (the two dedicated Apple sessions behind one arm module, the
  serialized lane, provenance stamps).
- **LiveRecording / ArchiveStore / ArchiveProjection / ArchiveTranslationJob** —
  the live session's ordered write path (one recording row, one write window,
  one failure verdict) plus every finalized sentence and landed translation
  persisting to `archives.sqlite`; Recent/Saved browsing, interrupted-session
  sweep, bulk multi-language re-translation, and archive-aware export.
- **FileImportJob / FileProbe / FileAudioDecoder** — file import: a
  user-chosen audio/video file is probed, decoded to 16 kHz mono, walked
  through the same ASR engine in windows, and landed as an archived
  session (`source_kind=file`); the original file is read in place.
- **SessionExporter** — TXT / SRT / VTT / JSON.
- **ToastCenter / NoticeCenter** — every error/status surface.

Native runtime: `crispasr/` (`libcrispasr.dylib` + ggml companions +
`firered-vad.gguf`) and `libdictionary.dylib` — dlopen'd, so the app builds
and launches before they exist. A DEBUG build without a loadable runtime runs
a clearly labeled mock driven by real audio; a Release build refuses the mock
— with a resolved model a Start fails with the captured load error, without a
model the app stays on the `.needsModel` onboarding path. Every native
artifact is built for the macOS floor (see Host compatibility). Dev checkouts
keep them in `local/frameworks/`; packaged apps in `Contents/Frameworks/`. The shipped `libcrispasr.dylib` is
an app-sized relink of the full runtime: its export list is generated from
the `dlsym` calls in `CrispASRLibrary`, so `-dead_strip` drops every unused
ASR/TTS backend while the full dylib stays in `local/frameworks/crispasr`
for the CLI and dev builds.

## Components

### SystemAudioCapture (`Audio/`)
- Core Audio process tap (macOS 15+): a global `CATapDescription` excluding
  Mimidasu's own process (`muteBehavior = .unmuted`, so playback is never
  muted), attached as the sole input of a private aggregate device; an IO
  block on a dedicated queue receives each cycle's PCM.
- Downmix to mono, resample to 16 kHz (`AVAudioConverter`), slice fixed
  160 ms chunks (2,560 samples). Whole-system mix — no app picker, no PID
  tracking.
- Pause/resume: `pause()` stops the tracked IOProc without rebuilding the
  tap or aggregate, clears the sample accumulator, and raises an `isPaused`
  fence that drops racing callbacks; `resume()` restarts the same IOProc and
  clears the fence only on success (a failed resume leaves capture paused).
  Teardown is idempotent for a paused rig.
- Permission: system-audio recording (TCC, separate from Microphone). The
  prompt fires on the aggregate's first IO; a refusal surfaces a pointer to
  System Settings.
- Failure: device death / tap removal listeners emit `.captureLost`
  (Restart capture toast); unreadable formats emit `.formatUnavailable`; output
  rate changes rebuild the converter live. `AudioCaptureHAL` owns the tap /
  aggregate / IOProc IDs and property listeners behind single-claim
  teardown (so `stop`, `deinit`, and dead-device paths can't
  double-destroy); `ProcessTapFactory` builds the tap + aggregate pair;
  `AudioLevels` shares the RMS math and the −60 dBFS silence floor used by
  the no-audio watchdog (the engine's RMS backstop carries its own
  equal-valued constant).

### CrispASREngine (`ASR/`)
- Swift wrapper over dlopen'd `libcrispasr.dylib` (stable C session ABI;
  vendored headers in `native/include/crispasr/`). The backend
  (`sensevoice` / `parakeet` / `funasr`) is detected from the GGUF header —
  a property of the chosen model, not the build — with a filename fallback
  when the detection symbol is missing or unparsable.
- The backends have no cache-aware streaming, so the sliding window lives
  in Swift: a rolling utterance buffer (12 s forced-final cap) plus a 10 s
  window for partial decodes.
- **FunASR cache workaround**: CrispASR 0.8.32+ caches the FunASR encoder
  graph by exact `T_lfr`; an equal-length replay returns a corrupted
  decode after the first one. The 10 s partial window reaches that state
  about 11 s into continuous speech, so `prepare` sets
  `CRISPASR_FUNASR_ENC_CACHE=0` before opening a `funasr` session. The
  runtime stays stock; the upstream defect is still open.
- **FireRedVAD** is dispatched on its own queue every 500 ms of *new*
  audio (push-gated, not timer-driven) and is the authoritative speech
  signal. Each pass re-analyzes the whole utterance and its latest span end
  replaces earlier ones. It gates partial decodes, and 1.0 s of analyzed
  audio past the last VAD speech span end finalizes the utterance (the VAD's
  own internal span-closing silence is 800 ms). Speechless buffers shorter
  than 2 s are kept for onset detection; longer ones are discarded without
  decoding. A cheap per-chunk RMS check is only a backstop (and covers
  degraded mode when the VAD model is unavailable).
- 1 s-step window decodes post `.partial` (HUD draft), gated on
  VAD-confirmed speech and a newer VAD speech end; a window decode is
  skipped while a final decode is airborne, and empty text posts nothing.
  The endpoint redecodes the buffered utterance PCM and posts one clean
  `.final`; an empty/failed final still closes the utterance without an
  event.
- Lifecycle: `dlopen` is process-cached, while each engine init calls
  `CrispASRLibrary.open()` and rebinds the symbol set. `prepare` reuses a
  warm open session and skips the GGUF reload → `openStream` → `push` per
  chunk → `poll` from a 60 ms timer → `finish` (drain + final flush; the
  session **stays warm**). `flushUtterance` is the non-latching pause
  variant: it drains, decodes the open utterance, closes it, and resumes
  cleanly. `close()` runs only when the resident owner evicts or retires
  the engine (model swap or quit), never on session stop. Decodes run on a dedicated serial
  queue so `poll` never blocks behind a multi-second decode; session
  teardown is capture stop → channel finish/drain (consuming any airborne
  pause flush — the flush final lands through the normal final path) →
  poll timer → translation drain.
- `ASREngine` protocol + factory: CrispASR when the runtime and model
  resolve. The factory is a pure builder returning an `ASREngineBuild` — the engine plus the real
  `ASREngineError` a stand-in replaces — so a load failure is never silently
  swallowed. A `FallbackPolicy` decides the fallback: DEBUG keeps the labeled
  mock transcriber (finals only, RMS-gated, randomized speech cadence) and
  records why; Release builds refuse it, so `begin` throws the captured
  `dlerror` before any capture starts. `ResidentASREngine` (one per
  `SessionController`) owns the path-keyed warm-engine cache, warmed-path
  readiness, the single warm-up chain, eviction, the `retired` latch, the
  runtime-poison latch for a leaked `close()`, the begin/checkout claims,
  and borrower leases: a live-session lease is recorded before the session
  acquires the engine and lasts through `stop`'s `finish` (or is released
  on an id-guarded failed acquire), and a file-import lease lasts until
  terminal/exit settlement (released once before terminal delivery).
  Eviction is refused while any lease is held, and eviction and quit-time
  retirement close the engine off the main actor; retirement latches
  without closing while a lease is active. A quit-time shutdown frees the
  process-cached VAD models the runtime exposes (the FireRedVAD cache stays
  resident until process exit).

### SentenceBuffer (`Session/`)
- One final = one sentence: each ASR final is emitted immediately as exactly
  one transcript sentence, never held open, merged, or re-split. Boundaries
  are audio-only — the FireRedVAD silence endpoint (~1 s of confirmed
  silence), the 12 s forced-final cap, and the pause/stop flush — so there
  is no terminal-punctuation close, no ~1 s silence timer, no 42-char cap,
  no clause-word (`けど` / `から` / `ので` / `って` / `、` / `,`) or
  inner-punctuation split, and no `flush()`, `tick()`, or `noteTrailing()`.
  A sentence's span is the final's own audio span: `startS`/`endS` from
  `startSample`/`endSample`, with the end clamped up to the start so a span
  never runs backwards; a final that reports no span still yields a
  zero-length row. Symbol-only finals (e.g. `...` or `・`/`ー`-only) are
  dropped.
- **Final gate:** only Japanese-script finals become sentences —
  `KanaClassification.containsJapanese`, kana included, because the final
  re-decode often renders kanji words as kana even when the partial showed
  kanji. Latin/symbol-only finals are dropped at the door.
- Timestamps from the session sample clock (chunk offsets ÷ 16 kHz): each
  sentence records `start_s`/`end_s`, ±160 ms granularity. Partials are
  never stamped.
- Output: immutable `Sentence` `{index, startS, endS, lang, text}` (JSON
  keys `start_s` / `end_s` / `transcript`) published to UI state and queued
  for translation.

### Translation (`Translation/`)
- **Seam:** `TranslationEngine` — ordered batch `translate`, `preferredBatchSize`,
  optional `onRetry`, a `transientBadResponse` flag (do malformed replies
  deserve a retry?), typed error taxonomy. `TranslationQueue.run(with:)`
  accepts any provider; `Translation/Providers/` holds the cloud adapters.
- **Coordination:** `TranslationSessionCoordinator` owns the live
  attach/retry/fallback/provider machinery and is the one live-translation
  authority: it stores a single `TranslationRuntime` value (`engine` ·
  `externalProvider` · `workerAttached` · `fallbackLatched`, plus
  the derived `isAppleFallbackLatched`) that only the coordinator's
  long-named accessors write (activation, fallback latch, worker attach,
  session begin), and it publishes the queue's status separately
  (`translationStatus`, plus the change-guarded `queueUnavailable` the
  transcript's retry gate reads) so the queue's per-batch
  `.translating`/`.ready` churn never invalidates the transcript rows. It
  also installs the queue's callbacks
  itself — `installQueueHandlers()`, once at the end of `init`, wires
  `result` (host row landing), `status` (`handleStatus`), and
  `workerChanged` (the runtime snapshot) — so worker truth is published at
  the source and nothing mirrors it through `AppModel`.
  `AppleTierAvailability` owns the
  pair-scoped Apple Intelligence evidence/token/strategy resolution shared
  with the lane; `RetranslateCoordinator` owns the lane. `AppModel` keeps
  phase, archive store/projection state, toasts, and the composed
  `TranscriptPane`, and forwards through façade extensions
  over `TranslationSessionPort` (`phase` · `toasts` · `applyTranslation` ·
  archive session/viewing language/running flag · `beginArchiveTranslation`),
  and publishes the live runtime to views as the one read-only
  `translationRuntime` snapshot.
- **Providers:** Apple on-device (`AppleSessionEngine` fed by SwiftUI's
  `.translationTask`, hosted in a process-lifetime 1×1 panel
  (`TranslationSessionPanelController`) so closing the main window can't
  cancel the task and strand the queue's pending sentences; the panel hands
  the session to `TranslationSessionCoordinator.sessionHandOver(_:)`, the one
  live hand-over entry point — it refuses unless the runtime's engine is
  Apple, so a stale Apple session can never steal the queue from an attached
  external engine, and it awaits `queue.run` inline, keeping the
  `TranslationSession` alive for the run's life and Apple runs parked across
  a stop; no view runs the queue itself; the default;
  OS prompts a one-time language pack), and eleven external providers: Google
  Translate, DeepL, and nine LLM providers — OpenRouter, OpenAI, Anthropic,
  Moonshot, Z.ai (GLM), DeepSeek, xAI, OpenCode Go, and OpenCode Console.
  On macOS 26.4+ the live session config requests the Apple Intelligence
  strategy, with silent framework fallback to Apple (NMT).
  `AppleTierAvailability` records pair-scoped evidence
  `(installed, targetCode)` behind a sequence token; the probe
  fires on Apple and external activation and on fallback, and a session end
  supersedes an airborne landing. Unknown pairs stay offered, but only an
  installed pair is labelled/available as "Apple Intelligence"; target-scoped
  `effectiveTier` degrades a known-missing pair to Apple (NMT). The same
  panel hosts two more lazily-armed `.translationTask` hosts dedicated to
  the re-translate lane (Apple (NMT) and Apple Intelligence), stacked in
  one view tree because multiple modifiers on one view are unreliable.
- **Cloud adapters:** Google Translate (batch REST), DeepL (batch REST,
  `:fx` free-tier host), and nine LLM providers on one generic engine —
  OpenRouter, OpenAI, Anthropic, Moonshot (Kimi model IDs), Z.ai (GLM),
  DeepSeek, xAI, OpenCode Go, and OpenCode Console — **one sentence per
  request** with a plain-text prompt parsed leniently (no JSON contract).
  Both clients decode and parse inside the retry ladder, so malformed output
  shares the transient budget; the engine owns ordering and the
  compatible-mode memory. A downgrade first seen by a live, lane, or archive
  engine is persisted for later engines, and a probe that succeeds in fast
  mode clears a stale entry. Eight speak OpenAI-compatible chat completions;
  Anthropic uses its native Messages API. `ProviderCatalog` holds one row per
  provider — tier resolution, transport route, engine identity, settings
  icon/short name, and the chat-model facts (endpoint, wire API, default
  model, fast-mode dialect, client-error posture, gateway headers such as
  OpenCode Go's per-run `x-opencode-session` — OpenCode Console's gateway
  needs none). `TranslationProvider`, `RetranslateEngine`, and
  `TranslationEngineKind` derive their identity from those rows (the external
  vocabularies share one persisted raw value), so a new chat-model provider is
  one catalog row plus a case in each identity enum. `LLMReasoningPolicy` is
  the pure fast-mode resolver over the row's dialect; `TranslationEngineFactory` is the single
  construction path (live queue, re-translate lane, connection tester) and
  constructs from the row's route. Fast mode —
  disable thinking where the model supports it, else the lowest reasoning
  effort — is the default; an unknown model sends no reasoning fields, and
  OpenRouter's request body is unchanged. A model override wins over the
  catalog default. Source is fixed `ja`; the target follows the selection.
  Provider switching is live: a verified selection re-attaches the provider
  mid-session (pending sentences replay via the queue's generation token;
  the Apple-fallback latch resets — an explicit change is user intent to
  re-engage), and a key save's connection test re-attaches an
  already-selected provider once it verifies (a fresh switch still completes
  through the disclosure sheet).
- **Target language:** `TargetLanguage` carries a BCP-47 entry code plus
  per-provider mappings (Google/DeepL API codes; LLM prompts name the
  language); the selection persists as `translation.targetLanguage` and is
  restart-only — the picker disables while a session is `.starting`,
  `.running`, `.paused`, `.stopping`, or `.sourceLost`.
  `AppleTranslationAvailability` normalizes `LanguageAvailability.supportedLanguages`
  (drops `ja`, collapses regional variants, drops unknown codes, dedupes,
  sorts by localized name); the static metadata table supplies the English
  name and per-provider codes, while display/native names are computed. A
  persisted code with no entry falls back to English on load. A
  non-English pick confirms `DictionaryEnglishNoticeSheet` first (word
  lookups stay English-glossed; re-raised on every non-English pick).
- **Queue:** strictly serialized `@MainActor` worker; untranslated
  sentences live in a plain array that survives cancellation; a generation
  token plus a session-epoch token retire cancelled runs and batches
  airborne across a session boundary; repeats are served from an
  app-run-scoped NSCache (200 entries); empty finals dropped at enqueue;
  in-flight IDs guard against double translation; a batch retired at the
  session boundary drops its results and publishes no `.ready`. On stop
  the queue drains with a 5 s bound so the session stays exportable.
- **Retry ladder:** transient failures (429 / 5xx / network) retry twice
  with backoff, honoring a capped `Retry-After`; invalid key, quota, and
  malformed output fail fast — except LLM providers, which retry malformed
  output (nondeterministic replies) while fixed-contract Google/DeepL never
  do. A rejected fast-mode field does not spend the transient budget: the
  same request retries once without reasoning fields (compatible mode)
  before surfacing a non-transient `.invalidConfiguration`.
  Settings' Test probes run zero-retry translation for every external
  provider — OpenRouter included — and the outcome persists per provider.
- **Failure ladder:** exhausted external errors latch Apple on-device for
  the rest of the session (one-way per session; `.degraded` published; the
  manual Reconnect action re-attempts the external provider and resets the
  latch). Apple itself failing publishes `.unavailable` with **no** provider
  swap — Reconnect is the only way back. A selected-but-unconfigured
  provider (key deleted) degrades to Apple at activation — no toast; the
  sidebar ENGINES card and the SESSION card's Translation row surface the
  state.
- **Keys:** `KeychainStore` (`Security/`, device-only accessibility);
  key material never reaches UserDefaults, logs, error strings, or export
  files — the settings store persists non-secrets only (provider
  selection, key-presence flags + hints, test outcomes, per-provider model
  overrides under `translation.model.<provider>` with the legacy
  `translation.openRouterModel` key migrated, a compatible-mode cache, DeepL
  free-tier). Dev builds pin the key store to a no-op, so development always
  runs Apple on-device.
- **Disclosure:** activating any cloud provider — for the live session, the
  re-translate lane, or a bulk archive run — requires confirming
  `CloudDisclosureSheet` with intent-aware copy ("sentences transcribed from
  your Mac's audio will be sent to \<provider\>" for a switch; only
  explicitly re-translated lines for the lane; the selected sentence count
  for a bulk run). `PendingCloudDisclosure` carries all three intents,
  raised on every switch to an external provider; audio itself never leaves
  the machine.
- **Re-translate lane:** a finalized Sentence can be re-translated through
  a selected provider (`session` / `appleFast` / `appleHighFidelity` /
  `google` / `deepl` / `openrouter` / `openai` / `anthropic` / `moonshot` /
  `zai` / `deepseek` / `xai` / `opencodeGo` / `opencodeConsole`, persisted as
  `translation.retranslateEngine`). Routes resolve at click time against
  the *lane target*: Settings' target for a live session, the open
  archive's viewing language for an archived Sentence.
  `RetranslateCoordinator` derives one immutable `RetranslateContext` from
  current observable state — surface, target, selection, the tier-degraded
  `effectiveSelection`, tier evidence, the live session's identity and
  queue attachment, the key facts, and the row facts — and one computed
  `RetranslatePlan` answers every question from it: the `route`
  (`.session` / `.lane(engine)` / `.unavailable`), `isAlternate`, the
  offered `options`, `displayedEngine` / `defaultEngine`, and the per-row
  `RetranslateRowPlan`. The row lane and the bulk archive job switch on
  `plan.route`; Settings, the archive picker, and the transcript only
  render the plan. Route eligibility tests a stored key (`hasKey`), while
  offerability in the picker and Settings requires a verified key
  (`isConfigured`). A live `.session` selection, an external selection
  equal to the attached provider, and an Apple selection the landed probe
  proves equal to the Session engine all route through the queue unstamped;
  everything else runs through a serialized lane of chained tasks with
  dedicated, lazily-armed Apple sessions (explicit `preferredStrategy`, so
  a lane can't silently duplicate the Session engine), and live Apple lanes
  defer behind the availability probe's landing (the landing re-plans from
  the click-time surface, target, and selection). Archive mode never uses
  the queue: `.session` maps to Apple (NMT), every re-translate is a
  dedicated alternate, and the probe gate is skipped. Dispatching drops any
  queued copy; landings stamp the SessionEntry's `engine` provenance, and
  seed the repeat cache only when the SessionEntry accepted the result
  (live only). Apple Intelligence picks degrade to Apple (NMT) below macOS
  26.4 or where the pair-scoped strategy is known unavailable; delivery is
  session-epoch-guarded (archive open/close bumps the epoch) and phase- or
  archive-open-guarded so a stale lane can't write into a new session;
  failures post yellow toasts. The two dedicated sessions live behind
  `RetranslateAppleSessions`: one arm per Apple kind owning its config, the
  target it pins, and the session handed over by its `.translationTask`
  host, with arming that invalidates-and-rebuilds only on a target change
  (the proven `.translationTask` re-fire path) and a teardown that rebuilds
  rather than nils. Waits are awaited members, not storage polls: a lane
  flight or the bulk run's engine resolution awaits the session hand-over,
  the activation probe's landing, or the lane chain going idle through
  continuations, and cancellation (a stopped lane, a torn-down generation,
  a cancelled bulk run) resolves them as cancelled. Lane waits are
  generation-scoped: a session begin or archive boundary cancels the per-row
  retry waits it makes stale while leaving the bulk run's resolution parked;
  a capture restart cancels the lane waits too (the phase parks in
  `.starting`), and a teardown (stop, Apple activation) cancels both. The
  marker sets, the epoch clock, and the lane chain are coordinator-owned with
  only the visible cue exposed; the host seam (`applyTranslation`, queue
  status, session/archive boundaries) mutates them, and the bulk job cancels its own
  engine-resolution task instead of polling an abort flag. Arming and
  teardown invalidate the stored config in place before reassigning a fresh
  one, the same re-fire shape the live session's refresh uses.
- **Status surface:** `TranslationPill.map(status:activeEngine:fallbackActive:)`
  is a pure tone mapping (a latched `.ready` reads yellow); the sidebar
  ENGINES card's provider row consumes its `tone` (there is no separate
  pill view). The sidebar titles the attached provider
  (`SidebarStatus.translationEngineName` — "Apple Intelligence" when the
  Apple Intelligence pair is installed, else "Apple", or the provider) over a
  detail line mirroring state ("On-device (fallback)", "Unavailable",
  "External"); Settings repeats it in its SESSION card's Translation row.
  Both mappers are fed from `model.translationRuntime` — one snapshot of
  engine, attached provider, status, worker attachment, and latch — so no
  surface assembles the picture from separate app-model fields, and the
  Apple-fallback latch reads as `runtime.isAppleFallbackLatched` instead of
  being re-derived per view.
  Retry/fallback/unavailable states surface as toasts.

### Reading annotation & dictionary lookup (`Text/`, `Dictionary/`)
- **Annotator:** `ReadingAnnotator` tokenizes via `DictionaryEngine`
  (dlopen'd `libdictionary.dylib`, bundled IPADIC) and emits segments
  `{surface, romaji, furigana, lemma, pos, isBound}` — one segmentation
  feeds both annotation modes and the Favorite matcher. The tokenizer
  payload carries `{text, start, end, reading, base, pos, bound}`; the
  runtime auto-detects the lexicon's feature scheme (bundled IPADIC;
  UniDic rows read with their pronunciation-style `ー` expanded), and
  `bound` marks non-self-standing words — 助動詞 outright, the 非自立
  detail rows, and 形容詞 rows lemmatizing to ない. Before segmentation,
  a run the tokenizer collapsed into one unknown node is re-decoded in
  short windows to recover the word boundaries inside it. Romaji derives
  from kana readings (Hepburn consonants, wapuro long vowels) with
  particle overrides (は/へ/を → wa/e/o), lexical spellings,
  numeral→counter fusion (`600回` → "roppyakkai"), and sokuon-span
  merging (`言って` → one segment). Furigana covers only kanji, aligned by
  walking the kana reading through the surface; tokens carry a curated
  reading per inflected surface, so conjugated forms annotate without
  re-inflection. A token-repair pass then a final fragmentation pass
  (threshold 8 chars: long enough, Japanese, whole surface missing from
  the dictionary) recover dictionary-backed pieces — sokuon-merged
  segments cut at their original token seams; the repair pass never
  consults the headword gate, probes that failed on infrastructure answer
  "has entry", and a pass that ran with the gate unreachable is not pinned
  in the segment cache (normal renders are).
- **Reading fallback:** kanji surfaces the tokenizer leaves reading-less
  consult JMDict's reading index, behind a miss-caching NSCache. Surfaces
  that survive both (names, rare ideographs, bare Latin) render
  self-transcribed and unannotated.
- **Fail-soft / readiness:** text rendering and lookups fail soft when an
  artifact is missing. Starting a session awaits `ensureDictionaryReady` —
  both databases must be adopted or built, and a failed install fails the
  start visibly (pressing Start retries) with a **"Dictionary unavailable"**
  card, never a session/capture failure: the title names the dictionary, the
  dictionary's own errors name the artifact, and an index-build fault also
  names the host versions (a raw file-system fault shows the underlying error).
  The *derived* gloss-index build is not part of that gate for the
  host-capability class: a host whose SQLite cannot create the index promotes
  the database index-less, Start proceeds, and a standing advisory reports
  that English-meaning (gloss) search is unavailable — headword and reading
  search, lookups and furigana keep working (see Dictionary search). Launch
  also kicks both prepares opportunistically and publishes the same advisory
  when it discovers the degradation.
- **Lookup data:** pinned JMDict_Extended (`1.4.1-auto-release-2026-09-01`)
  + JMnedict (`3.6.2+20260914172325`), build revision 7. The pins live in
  `Dictionary/JMDictPin.swift` and are asserted by
  `scripts/build_dictionary.sh`, whose format probe hard-fails on upstream
  drift. Both sources build into one `jmdict-<tag>.<rev>.sqlite`
  (entries/senses/headwords/meta); JMnedict names ride `ent_seq + 10M` in
  the same tables. Names whose types are all `unclass`/`place` are dropped;
  kept names carry every type badge, one sense, and no JLPT/pitch data.
  Sense glosses are stored joined with `U+001F` so display-side splitting
  can't shred glosses containing `"; "`, and the artifact bundles a
  partial case-headword index (`headwords` rows whose ASCII text differs
  from `lower(text)`, plus a non-ASCII primary-key range scan at load — the
  case-spelling rescue for search). The DB bundles as
  `jmdict-<tag>.<rev>.sqlite.zst` — the tag + build revision is the
  staleness key, stale prepared artifacts are swept. Both DBs prepare under
  Application Support on first launch (DEBUG checkouts resolve/promote
  `build/prepared/dictionaries` instead), where preparation additionally
  derives a contentless
  **FTS5 trigram index over glosses** (rowid-packed by entry, promoted
  only after a smoke probe) — derived, never bundled. The index declaration
  is resolved at runtime: the pinned tokenizer options (`case_sensitive 0`,
  `remove_diacritics 0`) when the linked SQLite accepts them, otherwise the
  fallback `trigram case_sensitive 0` clause, chosen by executing the
  declaration in an in-memory database (never by version arithmetic). A host
  that can create neither declaration still installs the database, with a
  recorded degradation reason instead of a failed install. A debug-only
  `jmdict-<tag>.<rev>.dev.sqlite` (the build script's index-carrying
  intermediate in `build/`, which debug checkouts and the live tests
  resolve; the script picks its tokenizer clause by probing the host
  `sqlite3`) sits outside the prepared directory and so is never swept.
- **Prepared-JMDict handle:** `Dictionary/PreparedJMDict` owns the resolution
  order (DEBUG `MIMIDASU_JMDICT` → prepared destination → DEBUG checkout),
  the adoption verdict (current gloss index, or a host that cannot build one —
  in which case the install records a degradation reason), the
  gloss-capability fact, and the typed open shared by Search and Lookup.
  `DictionaryStore` keeps prepare/decompress/index/smoke/sweep and delegates
  its resolver; each engine still owns its own read-only connection and
  `resolveDatabase:` test seam. The gloss stage runs only when the opened
  database reports a usable index, so an index-less database skips the stage
  instead of aborting the search.
- **Tap-lookup engine:** `JMDictLookup` — typed errors (a No hit is
  distinct from infrastructure failure; a headword row whose entry is missing reports
  `databaseCorrupt`), homograph entries ranked by four keys (tapped
  writing match, segment-reading match, common, `ent_seq`), sense
  restriction filters honored, NFKC folding at every SQL boundary.
  `JMDictExpansion` builds ≤9 ranked candidates per tap — the tapped
  surface, its lemma, a potential/passive unwrap (`作れる`/`作られる` → 作る,
  `される` → する), forward joins of up to 6 segments, then ≤3-char
  kanji-run splits run twice (over the tapped word and over the joined
  expansion text, so boundary-crossing words like 風呂+敷 → 呂敷 resolve) —
  resolved in that order, validated against the sentence's render text
  (drift fails closed: an un-re-anchorable tap becomes a No hit with no
  tapped query). A Join hit may
  lead the card (literal JOINED MATCH badge); a split-only tap resolves as
  not-found with the Split hits demoted to Related pills — a Split never
  presents itself as the tapped word.
- **Display module:** `LookupDisplay` is the `TapLookupResolving` resolver —
  a `Sendable` final class holding a `JMDictLookup`, running async queries on
  detached tasks, and turning one `TapLookupRequest` into a `LookupAnswer?`:
  `.found(result:also:origin:)` (the pinnable answer — display result,
  retained "also:" hits, origin label), `.notFound(surface:related:)` (the
  tapped word has no entry; split hits demoted to related),
  `.noHit(surface:)` (nothing resolved → the amber warning names the
  surface), or `.failure(DictionaryError)` (typed fault → toast, never a
  warning pill); nil means the tap was dropped or cancelled — silent, never
  toasted. `DictionaryError` is the one dictionary error type
  (`.annotatorUnavailable` / `.databaseMissing` / `.databaseClosed` /
  `.databaseCorrupt` / `.sqliteError(code:message:)` /
  `.internalError(message:)`) with a single `errorDescription` authority and
  a single `SQLiteDatabase.Error` mapper; unknown errors map to
  `.internalError`, never a forged SQLite error, and cancellation is
  intercepted upstream as a silent drop (the pure total map still routes it
  to `.internalError`). It owns resolution, defensive re-anchoring of the
  request's stored index when it disagrees with the segments it carries
  (drift fails closed), the found / join-lead / lemma-lead / split-only /
  bare-miss verdicts, and favorites promotion at resolve time — the display
  entry plus each related pill. It no longer owns fallback promotion or
  pager stepping: `LookupPresentation` holds those rules, and
  `TapLookupSession` applies them. Sense rows map stored POS tags through
  the name-type label vocabulary and dedupe equal labels (stored order),
  and the pinned card stacks a multi-tag sense's tags above its gloss.
- **Tap interaction:** cursor modes None / Dictionary / Copy. The tap site
  builds one `TapLookupRequest` from the row's rendered segments — all of
  them, the tapped index and surface, and the sentence text — so no second
  annotation pass runs; the host adds the `LookupAnchor`, and `LookupToken` is
  gone. `TapLookupSession` owns the rest: resolver dispatch,
  generation/staleness (a stale landing drops state and feedback), the one
  optional `LookupPresentation` (content, entry index, and an anchor that is
  nil when the popover is dismissed while the card keeps the content and page),
  fallback promotion, pager clamping, dismissal ownership (only the anchor that
  owns the popover clears it), and clearing at session and archive boundaries.
  The Presentation's content is a `LookupAnswer` holding only the pinnable
  `.found`/`.notFound` cases — a pinned presentation never stores
  `.noHit`/`.failure` (a tested invariant). The session applies the answer —
  `.noHit` warns, `.failure` toasts — and reports it through a weak
  `TapLookupFeedbackSink` carrying the `DictionaryError`; `AppModel`
  implements the sink with the fixed no-hit notice and the toast body from
  the one `errorDescription` authority. Tap and row expansion agree through
  that single authority and one shared bare-miss classifier — proven by
  `LookupCrossPathConsistencyTests`; the Favorites row keeps its own
  `.resolved`/`.notFound`/`.failed` phases — it queries a single candidate
  and can never produce the tap's full answer. Hosts read
  `lookupPresentation` (and `popoverItem(for:)` keyed
  by their `LookupAnchor`) and own no ordering: one popover exists app-wide,
  anchored at a transcript word or the live strip. Both hosts render through
  one shared pinned-content switch (`dictionaryPinnedContent`): the found
  entry goes through the one definition module with that host's plan
  (below), and neither keeps a content switch of its own. The state is one
  value. A tap pins the
  Pinned card in the sidebar plus that popover;
  homograph entries walk via the `◀ i/N ▶` pager, Also hits surface as capped
  (9) "also:" pills (a forward-Join *Display* lead wears the JOINED MATCH
  badge; split-only taps show "related:" pills), and selecting a pill promotes
  its chosen Entry as the Display (origin reset to the tapped word,
  `FavoritesPromotion` re-applied) while keeping the current anchor. A `.noHit`
  answer posts the amber notice pill naming the surface; a `.failure` posts
  its `DictionaryError` toast — never a warning pill.
  Name entries render type badges (SURNAME / GIVEN NAME / PLACE NAME / …) and
  drop the romanization-echo gloss. Favorite entries lead every pager via
  `FavoritesPromotion` (below).
- **Definition rendering:** `DictionaryEntryContentView` is the one
  definition module — fed a plan, the host's live data, and, from the card,
  a viewport — and all four definition surfaces render their found entry
  through it: the popover, the pinned card, the favorites row, and the
  search row. One mode enum, `DictionaryDefinitionMode`, names the surface
  being rendered (`.popover` / `.sidebarCard` / `.favoritesRow` /
  `.searchRow`); the `DictionaryDefinitionPlan` built from that mode
  replaces the per-host rendering flags and carries every rendering
  decision: entry selection (`DictionaryEntrySelectionPolicy`), pager
  visibility and placement (`DictionaryPagerPlacement`), headword and badge
  suppression, star style, copy placement, sense and gloss limits, and
  `wrapsSensePOS`.
  Entry selection is mode-owned: the popover and the card page together
  from `presentation.entryIndex`; the favorites row opens on the lead of
  its favorite-promoted list; the search row validates its stored page
  against the promoted lead and falls back to its own entry position — the
  plan's `rowValidatedFallback` rule in `displayEntryIndex`. Pager placement
  is mode-owned too:
  the popover draws it in the definition's header row, the card on its
  DICTIONARY label row, and neither list row draws one (the search row's
  header-row request is inert because it suppresses the headword). The
  plan carries no live state: the entry its selection resolved, the entry
  count/page, the "also:" hits, the badge origin, the star membership, the
  action closures, and — from the card — the viewport all arrive from the
  host, which also keeps its layout chrome. The card's `GeometryReader`,
  the `sensesViewportHeight` derived from its measured chrome, the three
  height probes the module reports through, and the `openWindow`/popover
  bindings stay where they are. The four mode rows of `init(mode:)` are
  pinned by `DictionaryDefinitionPlanTests`. The popover's and the card's
  duplicated content switches collapse into one shared
  `dictionaryPinnedContent` switch (total over `LookupAnswer`; its
  `.noHit`/`.failure` arms render blank because a stored presentation
  never holds them), their two identical `requestRemovalIfPending` helpers
  into one `AppModel` helper, and the card's own dead `onStepEntry` wiring
  is gone — the shared switch wires the module's pager once, and the
  card's plan places its pager on the label row. Nothing rendered moves:
  no string, layout, or visual change, host view signatures and mounts
  unchanged, and the one divergence — a found answer whose page lands
  nowhere renders blank in the popover but shows the card's `emptyHint`
  (the switch's `emptyDefinition`) — is preserved as-is.

### Dictionary search (`Dictionary/`, reference window)
- **Engine:** `DictionarySearchEngine` — a second read-only handle over
  the same prepared DB. Each query climbs a staged ladder, stopping when
  the result window saturates: exact PK seeks → bounded prefix B-tree
  range scans (20,000-row scan ceiling, 8,000 survivors kept for ranking,
  cancel-checked; the window itself pages 50 at a time to a 1,000-row
  ceiling) → a **lemma retry** (an unfiltered search runs it only when the
  headword stages came back empty; entry-level filters run it regardless,
  still requiring the exact Match kind and excluding name rows, since
  pre-join emptiness proves nothing: probe the Lemma first, then
  the potential unwrap, exact hits only — with a **romaji bridge** that
  converts a fully-consumed spelling (`tabetai`) to たべたい and
  lemmatizes the result) → a
  **gloss stage** over the FTS5 trigram index (Latin queries ≥3 chars,
  scope-filtered in SQL via rowid bounds; skipped when the opened database
  reports no usable index — a host that cannot build one, or a launch that
  degraded, with the standing search advisory explaining it). Candidate
  construction covers
  kana/katakana mirrors, fully-consumed romaji conversions plus
  trailing-onset expansion (`mak` → まか…まこ), literal digit/Latin
  spellings, script-switch prefixes, and the bundled case index
  (`activex` → ActiveX). Gloss hits grade into word-boundary / prefix /
  substring tiers with the matched gloss leading the preview. Window
  saturation skips stages that couldn't surface; exact totals re-run
  unbounded when a filter needs them. Ranking: tier → common →
  base-before-unwrap → matched length → `ent_seq`; unwrap rows drop when
  their base survives.
- **Filters:** scope (All / Words / Names), COMMON-only, Match kinds
  (exact / prefix / gloss — the last enabled can't be switched off), JLPT
  N1–N5, 11 rule-based POS groups, and 22 name-type badges. JLPT and POS
  are mutually exclusive with name types under All; every effective
  filter press re-runs the search against the debounced query and
  re-pages to page 1 (a no-op press writes nothing and re-runs nothing).
  All filter writes go through the pure `DictionaryFilterTransition` —
  `DictionarySearchState.apply(_:)` is the single funnel, and the
  transition owns the scope carry-over, the All-scope exclusions, the
  Match kind floor, and the COMMON-under-Names canonicalization.
- **Paging:** `DictionarySearchWindow` is the one depth value — the list's
  visible depth and the ladder's stage-skip horizon in a single window,
  clamped 0…1,000 and advanced 50 rows at a time, because a stage may be
  skipped only against the rows the user is guaranteed to see. The engine
  still returns the whole ranked `DictionarySearchOutcome` for the window
  it is asked for; `DictionarySearchPage` is a pure projection of
  `(outcome, window)`, computed by `DictionarySearchState.page` and never
  stored. It owns the visible prefix, the total, the floor, the footer
  kind, the next load-more action, and the empty state. Its `countText` is
  the header's `displayed / matched(+)`, and the footer's N is the same
  slice count.
- **Footer and empty state:** `.none` when the answer is complete and
  entirely visible; `.loadMore(.reveal)` when rows are already held below
  the window (a free reveal, no scan); `.loadMore(.rescan)` only when the
  answer saturated and the next window outgrows the held rows (one skipped
  stage re-run); `.ceiling` when a non-empty list has no page left while
  the answer is still a floor or holds rows below the slice — including a
  truncated answer below the 1,000-row cap. The ceiling line is "Showing
  top N — refine your search". An empty page whose total is a floor says
  "No matches in the scanned results — refine your search."; an empty
  complete answer keeps "No matches for …".
- **Reference window:** one fixed 460×775.6 window (`Window("Dictionary")`)
  with two persisted modes — **Dictionary** (default) and **Favorites** —
  flipped by a header button, one shared 150 ms search debounce, focus
  hand-off between the modes' fields, a `displayed / matched(+)` count in
  Dictionary mode (Favorites shows `N / 8192` or `N entries`), and
  close-time state reset for both modes. Opened from the floating
  book opener over the transcript or the pinned card's kicker.
  Hits render as Favorite-style cards (Match kind chip first, then
  COMMON / JLPT / name-type badges, scalar-offset match highlight, 2-line
  gloss preview, copy → star → chevron) that expand in place into the
  shared definition module; expansion is keyed by entry
  (`String(entSeq)`), so homograph rows sharing a headword expand
  independently, and an untouched row opens on its own entry rather than
  the lookup's ranked first. A starred entry written or read as the row's
  word is promoted to lead the expanded entry list (`FavoritesPromotion` —
  reorder only, count unchanged). Each mode runs its own
  lookup handle, so a slow row expansion can't stall a tap or the other
  mode. Load-more follows the page's footer — a free reveal of held rows,
  or a skipped stage re-run when a wider window can still add rows — and
  the ceiling shows "Showing top N — refine your search". A faulting query
  parks a typed `DictionaryError` in the search state and renders the
  hardcoded fault card — that card's copy is frozen. The window stays up
  until explicitly closed — it does not dismiss on outside clicks.

### Favorites (`Favorites/`)
- **Star surface:** the dictionary popover, the pinned card, the search
  surface, and the Favorites mode list all mount one
  `DictionaryFavoriteButton` (the pill star is the separate lead probe),
  keyed by the displayed Entry's headword (non-empty `keb`, else `reb`)
  — homographs share one star and one list row. Starring twice is
  idempotent; un-starring never happens silently — the press raises
  `FavoriteRemovalConfirmation`, one alert per window: the main window
  owns the question for the popover + pinned card, the reference window
  owns one for its search and Favorite rows, and a `.popover` never
  presents the alert. A not-found card carries no star; an `also:` pill
  stars only through its promoted lead Entry (the not-found host passes no
  Favorites probe).
- **Model + persistence:** `FavoriteWord`
  `{headword, reading, romaji, addedAt}` in
  `~/Library/Application Support/Mimidasu/favorites.sqlite` — authored user
  data, so it lives there in every configuration. `headword` is the primary
  key (`INSERT OR IGNORE`, so re-starring is a no-op; un-starring deletes
  every stored spelling whose normalized form matches — membership is
  probed normalized, rows are deleted as stored); rows order by
  epoch-millisecond `addedAt`, newest first (headword breaks ties). A hard
  cap of 8,192 rows refuses the next star with a visible notice — nothing
  is ever silently evicted. One immutable `FavoritesSnapshot` — rows,
  identity, computed count, availability — is the store's one publication;
  `add` and a confirmed `remove` are the only writes (re-adding an existing
  word reports `.unchanged`), and every consumer reads the snapshot. Its
  `FavoriteIdentity` carries normalized headword keys + kana-folded reading
  keys, and star, highlight matching, and promotion all read it. A store
  that cannot open or load degrades terminally for that instance: every
  mutation fails into one keyed persistent red toast, reads answer empty
  stubs, the snapshot's availability is `.unavailable` (distinct from a
  healthy empty list), and the window shows a degraded card (a relaunch
  builds a fresh store; deleting `favorites.sqlite` starts over).
- **Matching (render path):** a rendered segment matches when its surface
  equals a stored headword (NFKC-folded); or, for a non-bound lemma, when
  the lemma equals a stored headword, is an all-kana form whose kana fold
  equals a stored reading (もらって → もらう), or unwraps from a
  potential/passive shape to one (勝て → 勝てる → 勝つ, spelling or
  reading); or when an all-kana surface kana-folds onto a stored reading —
  starring 見る lights up 見た / 見ます / 見ている, starring 有難う lights
  up ありがとう; a kanji surface is never a reading match. The lemma arms
  skip bound tokens (`isBound`) — they lemmatize away from what is on
  screen, so starring ない must not light ねえ / なきゃ / なし; a bound
  token still matches on its exact surface. The hot path probes the
  identity's in-memory sets (`FavoriteIdentity.keys` / `.readings`) per
  rendered segment and never touches SQLite; `FavoritesStore.snapshot` is
  the observation value transcript rows read to repaint. Favorites render in
  `Theme.favoriteAccent` in the transcript, the live strip, and the HUD —
  wherever `RubyTextView` renders per-segment units: the dictionary path
  in every annotation mode (Favorite segments staying their own units even
  where nothing else is annotated) and Romaji/Furigana on the legacy path;
  None on the legacy path renders one plain uncolored surface.
- **Favorites mode (reference window):** the starred words live in the
  reference window's Favorites mode (see Dictionary search above) — one
  460×775.6 two-mode window, so Favorites and dictionary search share one
  footprint, one debounce, and one close-time reset. An explainer card, a
  debounced search against the SQLite list (LIKE with escaped wildcards
  across headword / reading / romaji), and Favorite rows
  (copy → star → chevron) that expand into the shared definition module via
  live `JMDictLookup` queries (`FavoritesLookupState` — row-keyed phases behind
  generation tokens: headword here, entry id in search; deliberately never
  the app-wide popover/card pipeline). Opened by the floating star over
  the transcript (top-trailing,
  sharing the toast stack's column beside the book opener); search,
  expansion set, and the pending removal question reset when the window
  closes.
- **Favorite-first lookup:** `FavoritesPromotion` reorders an
  already-resolved Lookup once so a starred Entry written or read as the
  looked-up word leads the Display's pager, every `also:` Hit's
  pager, and the entry list an expanded search row selects from — a fallback
  pill labels itself with its lead Entry, so the promotion is what makes an
  eligible pill readable and starred, and `selectAlsoPill` re-promotes the
  content it rebuilds. A starred sibling spelling — matched through another
  writing — stays where the engine ranked it. Not-found pins stay that way
  with no Display (a Split hit must never present itself
  as the tapped word), though each Related set is promoted the
  same way, so a buried eligible Favorite leads its pill before any
  re-select. The dictionary engine itself never learns Favorites exist.

### Model choice (`Model/`)
- `ASRModelChoice` — `.lite` / `.haas` / `.full`; each exposes a typed
  `ASRModelArtifact` (GGUF name, Hugging Face repo + pinned revision, pinned
  SHA-256, size) and resolves to a `ResolvedASRModel` (choice + artifact +
  URL + source). Current targets: Lite = `sensevoice-small-q8_0.gguf`
  (~250 MB), Balanced = Haas-ja-v1.5 (`haas-ja-v1.5-q8_0.gguf`, ~650 MB,
  default), Full = `funasr-nano-2512-q8_0.gguf` (~1.2 GB, kept for
  compatibility). Balanced also recognises the legacy Haas-ja-v1.0 Q8_0
  artifact (`haas-ja-v1.0-q8_0.gguf`) so existing installs keep working
  without a redownload; Lite and Full have no legacy artifact. Selection
  persists to UserDefaults key `"asr.model"` (raw values unchanged); all
  GGUFs live side-by-side in the shared models directory, and the resolved
  artifact's repo id doubles as the session file's `model` metadata
  (`Haas-ja-v1.0-GGUF` vs `Haas-ja-v1.5-GGUF`, frozen at session/import
  begin). The three cases are ordered Lite, Balanced, Full everywhere;
  Settings shows two cards at a time and scrolls to the in-use one.
- Resolution per choice: app-owned downloaded files directly in
  `~/Library/Application Support/Mimidasu/models/` → `Bundle.main` → dev
  checkout (DEBUG builds only), trying the current target before recognised
  legacy artifacts and verifying every candidate against its own SHA-256 pin.
  Available display labels come from the resolved artifact, so a surface
  naming what is installed shows v1.0 while a surface naming the target
  shows v1.5. `ModelVerifier` keeps a pin-aware two-tier positive-verdict
  cache keyed (pin, path, size, mtime) — an in-process hot set plus a
  persisted `verification-cache.json`; old unpinned entries are ignored and
  rehashed once. It also remembers digest mismatches in memory for
  (pin, path, size, mtime) so a corrupt sibling is hashed once rather than
  on every pass; read/I/O errors are never cached. Availability hashing and
  registry destination preflight run off the main actor.
- Model transfers: `AppModel` owns a `ModelTransferRegistry` (per-choice
  record, epoch token, one fresh `ModelDownloader`/URLSession per epoch)
  shared by Settings and onboarding. Fresh downloads verify at the temp
  location, move to the canonical destination, then refresh and auto-select.
  The Balanced v1.0 → v1.5 update is explicit, idle-only, and selection-neutral:
  it claims its gate synchronously (`.preparing`), joins and evicts only the
  v1.0 warm engine, downloads to a per-epoch staging file, and commits on the
  main actor (`.installing`, cancel no longer possible): move v1.5 into place,
  record its verdict, persist the one-way retirement marker, best-effort
  remove legacy v1.0, publish typed v1.5 availability (other refresh tails are
  deferred until then), clear the gate, warm the selected model, and post a
  toast. The persisted marker retires legacy v1.0 permanently, even if v1.5 is
  later deleted; launch housekeeping removes retired legacy files only inside
  the app models directory and never touches dev-checkout or bundled copies.
- Engine safety: update eviction is target-scoped, joins any in-flight target
  warm-up, checks the native close result, and leaves other models' warm
  engines untouched; while the gate is held another model's warm-up may not
  evict the updating target. A leaked native close or poisoned runtime latches
  a process-wide runtime quarantine (until relaunch) that refuses session
  start, import, warm-up, Retry and new updates. While an update is in flight,
  session start, import staging/press, selecting or warming the updating Haas
  choice, and delete mode are refused; other choices' transfers stay
  independent.
- A model must be downloaded **and verified** before selection. Selection
  is refused while a session exists — `.starting` / `.running` /
  `.sourceLost` / `.paused` / `.stopping` (Settings disables the rows);
  there is no queued mid-session switch. Download/Update/Retry stay dimmed
  until the first availability pass settles (`hasSettledModelAvailability`
  / `isCheckingModel`); a checking pass never classifies a fresh download.
  Completing a fresh download auto-selects (engines are built per session;
  the path-keyed warm-up re-arms on the new model so the next start loads it
  hot); completing an update never changes selection. No resolvable model →
  `.needsModel` and onboarding; a resolved model whose native runtime cannot
  load fails Start with the captured error in Release (DEBUG runs the labeled
  mock and records the reason). Installed app-owned models can be deleted from
  Settings when more than one is installed and no session, import, or model
  transfer is active; deleting the selected model falls back to another
  installed model. Trash controls appear only in a transient **delete mode**
  toggled from the speech-model card header (off on every Settings open,
  auto-exits when eligibility is lost); removal deletes the resolved
  artifact's file (legacy v1.0 or current v1.5) and best-effort cleans
  recognised legacy siblings.

### Onboarding
- First launch with no verified model swaps the main shell for
  `OnboardingView` (compact window footprint, restored on completion): a
  permission/privacy explainer (system-audio TCC, local processing) and a
  SPEECH MODEL card with one roomy 200pt card per choice (Settings keeps the
  regular card) — pick + download with progress / retry / cancel;
  completion auto-advances into the main UI. The model can be swapped later
  in Settings.

### AppModel + SessionController (`State/`, `Session/`)
- `AppModel` (@MainActor `@Observable`): session phase (including
  `.paused` and `.sourceLost`), the transcript pane module
  (`pane: TranscriptPane` — rows, sentence→position map, character total,
  viewed archive language, the open-record join, and the live/archive swap),
  the live translation runtime (one read-only `translationRuntime` value
  forwarded from the live-session coordinator — engine, attached provider,
  worker attachment, status, fallback latch), archive state (`archive` /
  `archiveProjection` / `liveRecording`, `archiveTranslationJob`), HUD pin,
  toast/notice
  stacks, audio level + latency, ASR model state, lookup state (popover +
  pinned card), the Favorites store (star outcomes + the segment matcher),
  session clock / loss / pause anchors, and the two translation
  coordinators — `translationSession` / `retranslate` — plus the shared
  `AppleTierAvailability` module. The coordinators own provider attach /
  fallback latch / lane machinery and the **three**
  `TranslationSession.Configuration`s (the live session's plus the
  re-translate lane's dedicated Apple (NMT) / Apple Intelligence pair,
  owned by `RetranslateAppleSessions`), read by their `.translationTask`
  hosts directly from the coordinators. The live runtime surface is the
  single read-only `translationRuntime` (every mutation happens inside
  `TranslationSessionCoordinator`, which also owns the queue's handler
  wiring — `AppModel` stores no live-runtime state); the re-translate lane
  exposes a read-only plan façade — `plan(surface:target:selection:)` and
  `rowPlan(for:surface:target:)` — plus its commands
  (`retranslateSentence`, `selectRetranslateEngine`, the session
  hand-over) and the two session configs, called on
  `model.retranslate` directly, with no lane forwarding properties on
  `AppModel`. Split into extensions
  (`Archive` / `ArchiveTranslation` / `Dictionary` / `Presentation` /
  `Session` / `SessionLifecycle` / `TapLookup` / `Translation`) —
  `Presentation` owns the overlay master switch, export,
  and the capture-warning cards; `Session` owns the start surface (guards,
  failure freeze, the dictionary-vs-session failure-card split, the
  phase-race guard where a `stop` during `begin` tears
  down whatever `begin` brought up, and the guard that drops a start failure
  landing after a raced teardown so it can't resurrect `.failed`),
  pause-span accounting and the resume/rebuild path, and stop; the quit-time
  latch lives in the phase machine, and `SessionLifecycle` hosts the ordered
  end seam. `TranscriptPane` owns the pane facts and their swaps; AppModel
  composes it and keeps the cross-surface effects (lookup anchors,
  HUD/overlay visibility, clock anchors, lane turnover) plus the
  `archiveViewingCode` derivation and archive write-back latch.
  Injectable test seams: a scripted `SessionController` (engine / capture
  / warm-up / watchdog-grace factories), a stubbed model resolver, the
  terminate-notification center, the HTTP translation transport, the
  Apple Intelligence probe, the translation/adapter settings, the archive
  store/read model, the Favorites store, and the dictionary engines.
- `SessionController`: engine creation through `ResidentASREngine` (which
  uses the pure `ASREngineFactory` builder) + background warm-up (path-keyed;
  a model switch re-arms it), capture wiring, the
  sentence buffer, the 60 ms poll timer, ASR event → sentence handling,
  mid-session capture restart (no model reload), and pause/resume.
  `pause()` freezes only capture: the in-flight utterance is flushed
  through the engine exactly once, the flush final lands as a sentence,
  and live surfaces clear, while the poll timer and translation keep running;
  `resume()` restarts the IOProc, re-arms a fresh watchdog grace, and
  resets the presence latch. Pause/resume/restart/stop are serialized on a
  main-actor transition tail; `stop` latches `stopRequested` synchronously
  and `hasStopped` makes teardown one-shot. `begin` is transactional:
  capture start, engine `prepare` (off-main), and `openStream` run inside one
  do/catch with a stop-latch check after every await. A throw or a stop
  latched mid-begin rolls the acquisition back — the capture is stopped, the
  engine / capture / buffer / metadata references drop, the poll timer stops,
  and live surfaces clear — without closing, finishing, or retiring the
  process-warm engine and without resetting an engine channel a queued stop
  may own; a cancelled begin throws `CancellationError`, which the phase
  machine refuses from the stop phases, so a handled stop never surfaces a
  failure card.
- The phase machine returns phase + category (`legal` / `refused` /
  `compensating`) plus, only for a capture loss while paused, the parked
  capture-error message. It carries no effect list; the ordered stop seam
  below is the only executor.
- Ordered end seam: `SessionLifecycle.end` (`Session/SessionLifecycle.swift`)
  owns the whole stop sequence — pause-span fold → controller drain → live
  coordinator end → re-translate lane end → end stamp + chrome clear +
  `.stopCompleted` → archive finalize → archived-Recent toast. `AppModel`
  is the host (`State/AppModel+SessionLifecycle.swift`); `performStop` is one
  delegation, and the two coordinator conformances live with the host rather
  than in the coordinator files.
- Teardown order: capture stop → watchdog disarm → `SessionEngineChannel`
  finish (consuming any airborne pause flush) off-main with drained events
  replayed → poll timer → bounded translation drain. The 60 ms poll tick
  also publishes latency (pushed − processed samples) and drains
  chunk RMS into the audio meter plus a one-shot audio-detected flag
  through `Mutex`-guarded handoffs. A one-shot silence watchdog surfaces a
  no-audio warning when a fresh capture stays below the silence floor (8 s
  grace, armed at the `.running` flip so the TCC prompt doesn't mis-warn,
  disarmed by pause/stop and re-armed by resume/restart); the first
  audible signal retires it. Capture lost flips the phase to
  `.sourceLost`, latches the loss anchor, and posts the Restart capture
  card; while
  paused the error is deferred to the resume path, where a failed rebuild
  enters `.sourceLost`. Restart rebuilds only the capture — engine, poll
  timer, buffer, session clock, and the fallback latch all survive.

### Session archive (`Archive/`)
- **Store:** `ArchiveStore` is a synchronous façade over `ArchiveDatabase`
  (SQLite at `Application Support/Mimidasu/archives.sqlite`;
  container-relative in the sandboxed Release build). Archive-mode and
  bulk-run writes call it from the main actor; the live session's writes
  reach it from `LiveRecording`'s detached consumer. One append is one
  transaction: the `recording` row a first sentence creates and that
  sentence land together or not at all. One schema creates `sessions`
  (status, timestamps, active `duration_ms`, `paused_ms`,
  target/model/chunk metadata, `saved`, `name`, provenance
  `source_kind`/`source_ext`/`file_size_bytes`), `sentences`
  (`(session_id, idx)` PK, spans, lang, transcript), `translations`
  (`(session_id, idx, lang)` PK, text, nullable `engine`), and
  `session_languages` membership, all with cascading deletes. The schema is
  idempotent DDL with no version/migration mechanism.
- **Live write module:** `LiveRecording` owns the live session's ordered,
  off-main write FIFO and the facts its writes are gated on — the recording
  row id, the write window, and the per-session first-loss latch. The
  producers (`persistSentence`, a landed translation, the pause sync) hand
  the module their work or are refused: the first successful append
  resolves the row, later writes target it, and the first lost write
  latches the session and reports one warning while transcription keeps
  running. `finalizeLiveSession` closes the window, drains the FIFO,
  forgets the row, then performs the archive finalize through the
  projection — the module owns the ordering; `AppModel` owns the finalize
  write, its cache refresh, and the warning copy.
- **Lifecycle:** the live session's first finalized sentence creates a
  `recording` row; later sentences are appended and landed translations
  are upserted through `LiveRecording`. Archive-mode and bulk-run writes go
  through the write-back seam (`AppModel.writeBackTranslation`). Stop
  finalizes the row as an unsaved Recent with pause-excluded duration;
  empty sessions create no row. A launch sweep flips abandoned `recording`
  rows to `interrupted` (the end is dated at the sweep, with duration
  derived from the last sentence when no finalized duration exists). The
  10-session Recent cap evicts oldest-first
  and exempts Saved and recording rows; Saved sessions have no cap. The cap
  stays best-effort and outside the finalize transaction.
- **Projection:** `ArchiveProjection` (@MainActor `@Observable`) owns the
  cached summary list, the one opened session's summary, and typed
  availability (`available` / `openFailed` / `readFailed`). The archive
  window and the opened banner read only cached rows; opening loads one
  session and reuses its summary for a listed row. Every landed write that
  affects a listed or open session performs exactly one summary read and
  updates both copies from that value; a write to neither reads nothing. A
  terminal open failure degrades every operation; per-operation read
  failures keep the prior rows and expose the typed state. `TranscriptPane`
  joins the projection's open summary with its rows for `openArchive`; the
  pane owns the entries, the sentence→position map, the character total, and
  the viewed language. `ArchiveProjection` keeps the one stored open
  summary. `AppModel` still owns the archive store/projection references and
  the write-back seam.
- **Language set:** `ArchiveLanguageSet` is the one pure value for a
  summary's ordered counts, sentence total, stored target, and the runtime
  OS target catalog. Count, completeness, send count, and addability all
  come from it; the add affordance waits for the catalog and is hidden when
  nothing is addable.
- **Bulk re-translation:** `ArchiveTranslationJob` is a main-actor state
  machine with a synchronous one-run-at-a-time claim, scopes `missing` /
  `all` / `failedOnly`, injected provider resolver and landing closures,
  and one provider call per sentence. It resolves the provider from the lane
  (Apple tiers wait for the lane chain / availability hand-over; external
  providers use stored keys and the disclosure sheet fires first), stamps
  every landed row's `engine`, and writes back through the same seam as
  live and per-row translation. Progress/summary is an `.info` toast card
  with Cancel / Retry failed; a failed write counts as a failed sentence.
  The job's transition state is a small `Activity` — `.idle`, `.claimed`,
  `.running` — carrying a `RunStatus` (`sessionID`, `lang`, `engine`) and
  nothing else; per-tick counts live in a separate `runProgress` observable,
  non-nil exactly while running, and every return to idle goes through one
  `endActivity()` that clears the transition, the progress, and the retained
  claim. `Request` (the sentence payload and translated snapshot) stays
  internal as the claim input and is retained by `lastRun` for Retry failed;
  it is not part of the observable activity. One scoped
  `isBusy(sessionID:lang:)` (a nil language matches any language; a foreign
  session never matches) plus a global `isBusy` answer the busy gates; eight
  UI gates plus seven model readers read the small status/progress surface
  instead of re-deriving the run. The archive row takes one `Activity` value,
  and a private progress bar child (`ArchiveRunProgressBar`) is the only view
  that reads `runProgress`, so a `runProgress` tick invalidates only that bar
  (and the progress toast, by design) while the banner toolbar, language picker,
  stop confirmation, and row body change on transitions. No user-visible change.
- **Window and pane:** a fixed 640×720 `Window("Session archive")` scene
  splits rows into RECENT and SAVED, newest first. Each row carries a date
  rail, a large title (the user's name, the quoted first sentence, or
  "Untitled session"), an excerpt under a renamed title, time/duration/sentence meta,
  language chips with completeness meters, interrupted badges,
  save/rename/delete actions, and a bulk-job progress bar; the window shows a
  live-session hint above the list. Opening an Archived session is gated while
  any Session is live. An Archived session fills the main pane with a banner
  (date/tier kicker, large title with rename, duration/sentence/character
  stats, and a toolbar for the viewed-language switch, the Translate provider
  picker, and the save bookmark) and archived SessionEntries that still
  support lookup, copy, export, and per-SessionEntry re-translation. Opening
  an Archived session resets the viewing language and dictionary/HUD anchors,
  clears the live-session clock anchors, and turns over the re-translate lane
  epoch; a bulk translation run already in flight keeps running (its airborne
  results still persist under their own session id). Closing clears the pane
  without restoring it. The rows and viewing language live in
  `TranscriptPane`; the open summary stays in `ArchiveProjection` and the
  pane joins it for display. Opening from the archive window and closing from
  the sidebar or the close-and-start confirmation make the swap.
- **Interactions:** an open Archived session blocks starting a new Session
  until it is closed (the UI offers to close it); pause updates the live
  row's `paused_ms` but never finalizes; stop from paused closes the pause
  span first. Export uses the normal exporter, with JSON metadata from the
  Archived session and the Session name as the filename stem.

### File import (`Audio/FileImport/`, `State/FileImport/`, `UI/FileImport*`)
- **Admission:** `FileProbe` classifies the chosen file (container/codec
  refusals, track pick, 6-hour duration cap with a 2-minute estimate
  band) and picks the decode route; `FileAudioDecoder` delivers 16 kHz
  mono float32, verifying the delivered format like the live resampler.
- **Run:** `FileImportJob` walks the file in 60-second windows (12-second
  pieces, 1-second pulls) through the selected ASR engine; sentences and
  translations land through `FileImportWriter` exactly as live ones do,
  stamped `source_kind=file` with `source_ext`/`file_size_bytes`. The
  original file is read in place under security-scoped access; only the
  transcript persists.
- **Staged import:** `StagedImport` is the one owner of the staged session
  facts, control phase, probe and press generations, pending press
  confirmation, the observed active run job, and computed press acceptance;
  `FileImportJob` reports only run-owned progress, prompt, restage, and
  terminal facts back to it. Views render the owner's published state and
  capability answers (press readiness also requires no run job still
  attached during the restage handoff). The job's checked-out engine holds
  its import lease through the run until terminal/exit settlement and
  releases it before terminal reporting.
- **UI:** the drop tile/surface stages a file, shows run progress (an ETA
  once five speech windows are measured), and opens the finished session
  in the archive; an interrupted run keeps its landed sentences.

### UI (`UI/`, SwiftUI `@MainActor`)
- **Main window:** fixed 282 pt sidebar — brand header (耳 mark, Mimidasu,
  "Japanese → \<target\>" subtitle, session archive button), session
  capsule with pause/resume and close-archive companions, ANNOTATION +
  CURSOR MODE pickers, card stack, toolbar — beside a virtualized
  transcript (gutter timestamps, `RubyTextView` JP, teal target-language
  translation, circular jump buttons) with the live partial strip pinned
  under it. In archive mode an `ArchiveBannerView` sits above the
  transcript, the live strip and SESSION card hide, the floating overlays
  are forced off and untogglable, and the capsule's close-archive button
  returns to the live pane. The card stack is cursor-mode-driven: ENGINES +
  AUDIO show together in None/Copy modes and are swapped for the DICTIONARY
  card in Dictionary mode; SESSION shows in live modes (Sentences /
  Duration / Characters / Lag). The toolbar holds the export menu (copy +
  TXT/SRT/VTT/JSON), the overlay master toggle, a UI-scale stepper, and the
  settings gear (a 500 ms debounce guards the gear's close-and-toggle).
- **Top-trailing column:** the toast stack shares one column with two
  floating openers — book (reference window, Dictionary mode) and star
  (Favorites mode) — laid out below the toasts.
- **SessionEntries:** hover reveals a circular re-translate button beside
  the translation; the button, the dim state, and the "· via \<provider\>"
  provenance suffix all render from one `RetranslateRowPlan`, so a row
  whose route is unavailable shows no button. The list uses a manual
  bottom-pin scroll model so follow-mode survives virtualization.
  `TranscriptPane` bumps `liveFeedRevision` only in `beginLiveSession()`;
  `PinnedScrollModel.applyLiveReplacement` consumes that live replacement
  to re-pin and re-anchor the new feed (abandoning stale archive jumps),
  and `TranscriptView` reconciles the signal on change and on appearance
  so a scroll model created mid-session still follows the tail. Archive
  opens still jump to the oldest sentence and stay unpinned.
- **State split:** high-frequency partials (`LivePartialState`), the audio
  level ring (`AudioLevelState`), and latency (`LatencyState`) are small
  standalone observables, so partial-rate updates never re-render the
  transcript. The transcript pane's rows, position map, character total,
  viewed language, and open record live in `TranscriptPane`; views read the
  pane directly, and `AppModel` composes the cross-surface swaps.
- **Floating HUD:** always-on-top, semi-transparent; padlock-locked it is
  click-through except its button cluster, unlocked it drags/resizes and
  its height auto-fits content (offscreen measurement host, top edge
  anchored). Header cluster: padlock, close, and the translation-overlay
  toggle. Single chevrons step its pin through translated entries
  (stepping to the newest clears the pin and re-follows), double chevrons
  jump to the ends — oldest pins the first entry, newest re-follows
  (`HUDHistory` holds the pure semantics). Saved placement/appearance
  defaults live in `OverlaySettings` (per-panel width, 9-anchor + offset
  clamped inside the active screen, locked-by-default; shared panel and
  background opacities) and are re-applied at every appearance — live
  drags/resizes/unlocks of the real panel never write back (opacity alone
  is live); height stays auto-fit.
- **Translation-only overlay:** an independently shown/hidden sibling of
  the HUD (`TranslationOverlayWindow`) — an always-on-top panel listing
  every finalized translation in a bottom-pinned scroll view with its own
  jump buttons and a translation-overlay toggle; padlock-locked it is click-through
  except for its button cluster, unlocked it drags/resizes. The sidebar's
  overlay master switch closes both overlays when any is open and reopens
  the HUD when none are (`toggleOverlays`). Its saved size/anchor/offset/
  lock follow the same apply-at-show rule, and whether it opens is
  re-decided from `translationOpenByDefault` at every HUD appearance
  (`AppModel.hudVisible` funnel). The Settings overlay card edits these
  defaults against two real draggable dummy panels (`OverlayDummyWindow`)
  whose drags/resizes are the only writers of anchor+offset; the card is
  collapsed on every Settings visit and the dummies hide with the window.
- **Reference window:** the two-mode Dictionary/Favorites surface described
  under Dictionary search and Favorites.
- **Settings:** its own window that auto-closes on resign-key (click
  outside) and hides its title chrome; card stack: privacy/external-
  processing notice, provider card (probe-then-select key verification),
  conditional key card, RE-TRANSLATE card (provider picker in a custom
  popover listing only non-duplicate, available options — `.session`
  always, Apple (NMT) unless provably already live, Apple Intelligence
  only when offered — plus the provenance-marker toggle), TARGET LANGUAGE
  card (runtime-discovered catalog, disabled while a session is live or
  paused), appearance card, OVERLAY card (collapsed per visit; expanded it
  edits the overlay placement/opacity defaults against the dummy panels),
  SPEECH MODEL card with a Re-check action and delete for downloaded models,
  SESSION diagnostics (Entries / Engine / a Translation row naming the
  attached provider), and an App Store write-review link in the footer.
- **Onboarding:** the main shell's pre-model state (see Onboarding above).
- **Toasts & notices:** `ToastCenter` — deduped, capped (3 visible) stack
  in four styles: auto-dismissing yellow, persistent yellow, persistent
  red, and a neutral `.info` card (bulk-job progress/summary, with a
  progress payload and conditional closability). Some persistent red cards
  carry a fix action (Restart capture, Reconnect, or Open System Settings for
  the no-audio case); the session-start failure and dictionary-install cards
  are informational, and session teardown sweeps the non-standing cards, while a
  standing card survives that sweep and never auto-dismisses. Over the cap
  the oldest non-standing card is evicted first; a stack made entirely of
  standing cards is still bounded by the hard cap. `NoticeCenter` — a single
  transient pill (teal confirmations like "Text copied", amber No hit
  notice), 2 s auto-dismiss, rendered only while its window is key (mounted
  in the main and reference windows).
- **Theming & scale:** `Theme.swift` centralizes tokens (`SharedTokens`
  primitives shared with Settings; light warm-paper and dark sakura values
  resolved per appearance); `AppearanceSetting` (system/light/dark,
  a `DynamicProperty` wrapper with a system-scheme observer) applies via
  `.preferredColorScheme`; reading-annotation and cursor modes are plain
  `@AppStorage` enums read per-view. `UIScale` (75–200 %) scales the
  transcript pane (its rows and the archive banner above them), the live
  strip, the HUD and the translation overlay together from one persisted
  value; the sidebar column, the archive list window, the archive banner's
  popovers and rename alert, and the settings/reference windows keep fixed
  metrics at every scale.
  `RubyTextView` renders inline romaji or furigana; in dictionary mode
  with a host lookup handler it renders one tappable unit per segment.

### SessionExporter (`Export/`)
- Plain text (`HH:MM:SS  text`, `MM:SS` under 1 h), SRT/VTT subtitles
  (comma vs dot ms delimiter; cues carry translations only — the JP
  transcript never appears in a cue), and the JSON session file (below).
  Languages are read from fields, never assumed; session metadata included.
  An opened archive supplies the JSON metadata and the sanitized filename
  stem; every format exports the transcript pane's entries.

## Threading model

| Thread/queue | Work |
|---|---|
| Main actor | UI state (`AppModel` + `TranscriptPane`), session mechanics (`SessionController`), the serialized pause/resume/restart/stop transition tail and `SessionEngineChannel`, published transcripts/translations, 60 ms `poll()` loop, translation worker |
| Capture (tap IO queue, separate listener queue) | IO-block callback: extract PCM, downmix, track sample clock, slice 160 ms chunks; `SessionController` pushes to the engine and stages RMS/presence |
| ASR decode queue (serial, dedicated) | Window partials + endpoint redecodes; jobs snapshot the session handle under the engine's `Mutex` |
| VAD queue (serial, dedicated) | FireRedVAD passes; speech/silence verdicts feed endpointing |
| Channel tasks (detached) | `flushUtterance` / `finish` pause and teardown drains, replaying events on the main actor |
| Translation | Provider translate calls (suspend without blocking the main actor) |

Rules: the ASR session is single-threaded (one recognizer per session);
decode and VAD jobs coordinate through the engine's `Mutex`, serial queues,
`prepareMutex`, and the finish semaphore, and the C library serializes its
own VAD work. Cross-thread handoff uses value types at the Swift boundaries;
opaque C handles stay inside the engine and HAL ownership types.

## Data flow (sentence lifecycle)

1. SystemAudioCapture slices the tap PCM stream into a 160 ms f32 chunk
   and emits it; `SessionController` forwards it to `ASREngine.push` and
   stages RMS/presence on the capture thread.
2. Polling yields partials (HUD draft; transcript untouched) or finals.
3. Each final carrying Japanese word content immediately emits exactly one
   `Sentence`, stamped with the final's own sample span (end clamped to the
   start); finals with no Japanese script, or only standalone kana marks,
   are dropped.
4. The immutable `Sentence` is appended to the transcript pane (JP
   SessionEntry), enqueued for translation, and persisted (the first
   Sentence creates the archive's `recording` row).
5. `TranslationQueue` resolves → translation published (translated
   SessionEntry), landed on the pane's row, and upserted into the
   archive.
6. On Pause: the IOProc stops, the in-flight utterance flushes through the
   engine channel as a final, the poll timer and translation keep running,
   and the pause span is excluded from duration. Resume restarts the IOProc.
7. On Stop: capture stops, engine finish/drain, translation queue drains
   (bounded), and the archive row is finalized as a Recent; the session
   becomes exportable.
8. File import skips capture: `FileImportJob` feeds decoded windows to
   the same engine and lands sentences and translations through the same
   archive writes, with `source_kind=file`.

## JSON session file (authoritative interchange format)

```jsonc
{
  "schema_version": 1,
  "session": {
    "started_at": "2026-08-27T05:32:05Z",
    "source_lang": "ja",           // fixed ja today (nullable in the schema
                                   // for a future ASR auto-detect)
    "target_lang": "en",           // the session's selected target (BCP-47;
                                   // English is the default)
    "model": "sensevoice-small-GGUF",   // the resolved artifact's modelID
                                        // ("Haas-ja-v1.5-GGUF" for Balanced,
                                        // or "Haas-ja-v1.0-GGUF" for legacy;
                                        // "funasr-nano-GGUF" for Full;
                                        // "mock" for the mock transcriber)
    "chunk_ms": 160
  },
  "sentences": [
    {
      "index": 0,
      "start_s": 12.48,
      "end_s": 15.04,
      "lang": "ja",                // per-sentence
      "transcript": "今日はいい天気ですね。",
      "translations": [
        { "lang": "en", "text": "Nice weather today, isn't it?" }
        // a manual re-translate replaces the entry in place (one per
        // language), stamped with its lane provider:
        // { "lang": "en", "text": "…", "engine": "deepl" }
      ]
    }
  ]
}
```

Invariants: consumers read languages from fields (never assume); a
SessionEntry carries at most one Translation per language — a re-translate replaces
its language's entry in place, it never appends; `schema_version` governs
evolution; sentence `index` is stable and keys JP↔translation alignment.

A translation entry may carry an optional `engine` field — the provider
that produced it through the re-translate lane or an archive bulk run
(`appleFast` / `appleHighFidelity` / `google` / `deepl` / `openrouter` /
`openai` / `anthropic` / `moonshot` / `zai` / `deepseek` / `xai` /
`opencodeGo` / `opencodeConsole`; only Apple Intelligence is gated to
macOS 26.4+ — the Apple (NMT) lane exists on every supported OS, and is a
genuine alternate while an external provider is live). Live queue results
never carry the field (absent = the Session engine), so old documents and
fresh live-captions-only sessions are byte-identical; archive runs stamp
every result, including an archive `.session` re-translate that maps to
Apple (NMT). The field is additive under schema v1. Whether re-translated
SessionEntries also show the provider inline in the UI is a Settings toggle
(`translation.retranslateMarker`, default on).

## App bundle layout

```
Mimidasu.app/
  Contents/
    MacOS/Mimidasu                      # Swift binary
    Frameworks/
      crispasr/                         # app-sized libcrispasr.dylib (dlsym
                                        # export whitelist) + ggml companions
                                        # + firered-vad.gguf, @loader_path rpath
      libdictionary.dylib               # dictionary tokenizer (C FFI)
    Resources/
      system.dic.zst                    # IPADIC tokenizer model (~8 MB),
                                        # decompressed once on first launch
      jmdict-<tag>.<rev>.sqlite.zst     # JMDict + JMnedict lookup DB,
                                        # versioned by pin tag + build revision
      (Assets.car, PrivacyInfo.xcprivacy, README.txt,
       THIRD_PARTY_NOTICES.txt, LICENSE.txt)
      # MAS swaps LICENSE.txt for LICENSE-MAS.txt, omits README.txt, and
      # places the profile at Contents/embedded.provisionprofile
```

Distribution: `scripts/package.sh` builds the release DMG (ULMO-compressed;
dictionary data bundled, ASR model downloaded on first launch) signed so
system-audio recording grants persist; `scripts/notarize.sh` re-packages
with a Developer ID identity and notarizes. `scripts/package_mas.sh`
builds the sandboxed Mac App Store pkg. Shared staging
(`scripts/lib/staging.sh`) hard-fails when the ASR runtime, dictionary
dylib, or bundled dictionary data is missing, and when `project.yml`'s
deployment target drifts from the floor or any Mach-O in the bundle (the
gate scans every regular file, not only the dylibs the app expects) reports a
`minos` above it.

## Host compatibility (macOS floor)

The shipped floor is **macOS 15.5 on Apple Silicon**, and it is enforced
rather than assumed: nothing about the app may depend on the machine that
built it.

- **One floor constant:** `scripts/lib/macos_floor.sh` (`MACOS_FLOOR=15.5`)
  is the single source of truth. Every deployment target `project.yml` states
  (`MACOSX_DEPLOYMENT_TARGET` and the `deploymentTarget` forms, unquoted or a
  quoted YAML key) must match it, and the packaging gate fails on drift.
- **Native artifacts are built for it:** `scripts/build_runtime.sh` configures
  CMake with `CMAKE_OSX_DEPLOYMENT_TARGET` and
  `GGML_METAL_MACOSX_VERSION_MIN` at the floor and `GGML_NATIVE=OFF` (baseline
  CPU ISA, no `-mcpu=native`), so no shipped dylib carries the builder's
  `minos` or chip tuning. It records the effective `GGML_NATIVE` in a
  `.ggml_native` marker next to the staged runtime, and packaging refuses an
  `ON` marker (or, when no marker exists, a build tree carrying
  `-mcpu/-march/-mtune`) so a tuned local build cannot ship silently. The
  app-sized relink inherits the link flags, and
  `scripts/build_tokenizer.sh` sources `scripts/lib/macos_floor.sh` and
  exports `MACOSX_DEPLOYMENT_TARGET="${MACOS_FLOOR}"` before `cargo build`,
  so a fresh dictionary tokenizer dylib is stamped with the floor's `minos`
  (a pre-existing local artifact can still report an older value such as the
  Rust default 11.0 — below the floor, so it still loads).
- **Packaging refuses violations:** `require_runtime_artifacts` checks every
  staged runtime dylib plus `libdictionary.dylib` before any copy, and
  `require_bundled_minos_floor` re-checks the built bundle (every regular file,
  every symlink, and the main executable). A violating file names its actual
  `minos` and stops the package; a Mach-O carrying a slice for a non-macOS
  platform, a dangling or bundle-escaping symlink, and a reused
  `SKIP_PACKAGE=1` DMG (via `require_dmg_minos_floor` in `scripts/notarize.sh`)
  are all refused the same way.
- **Host SQLite is a capability, not a version check:** the FTS5 gloss-index
  declaration is probed by execution (`SQLiteDatabase.accepts` /
  `supportsTrigramDiacriticPin`), so a Mac whose system SQLite predates the
  pinned trigram option installs the dictionary with the fallback declaration —
  search still works on the same fold. Only a host that can create neither
  declaration installs it index-less, with the recorded degradation and
  standing advisory. No OS/version string decides behaviour.
- **Availability-gated OS features:** Apple Intelligence high-fidelity
  translation is behind `#available`/`LanguageAvailability` probes (see
  Translation), and the deployment target makes any unguarded newer-OS API a
  compile error.
- **Metal shaders are compiled on the user's machine:** `GGML_METAL_EMBED_LIBRARY`
  embeds MSL source (no metallib is built), so the shader library cannot
  carry the builder's OS version; the deployment-target flag is kept for
  configurations that do build a metallib.
- **Verified per host, not per build machine:** Core Audio TCC behaviour on
  the floor OS and the runtime-compiled Metal path are checked by running the
  packaged app on that OS, not inferred from the build host.

## Dependencies

| Component | License | Notes |
|---|---|---|
| CrispASR runtime (+ ggml) | MIT | Embedded dylib set (0.8.61); dlopen'd, Metal backend |
| FireRedVAD (GGUF) | Apache-2.0 | Bundled beside the dylibs, endpointing |
| SenseVoice-Small GGUF (Q8_0) — Lite | Apache-2.0 | First-launch download, SHA-256 pinned, lightweight choice |
| Haas-ja-v1.5 GGUF (Q8_0) — Balanced | Apache-2.0 | First-launch download, SHA-256 pinned, default choice; legacy Haas-ja-v1.0 recognised for existing installs and opt-in one-way update |
| FunASR-Nano GGUF (Q8_0) — Full | Apache-2.0 | First-launch download, SHA-256 pinned (HF LFS oid), compatibility choice |
| Dictionary tokenizer (vendored vibrato runtime) | Apache-2.0 OR MIT | Embedded as `libdictionary.dylib`; crate tracked under `ffi/vibrato-ffi/` |
| IPADIC v2.7.0 dictionary model | Custom permissive (NAIST et al.) | Bundled as `system.dic.zst`; decompressed on first launch |
| JMdict (EDRDG, via JMDict_Extended) | CC BY-SA 4.0 (data); MIT (compile) | Pinned lookup DB; full terms in THIRD_PARTY_NOTICES |
| JMnedict (EDRDG, via jmdict-simplified) | CC BY-SA 4.0 | Pinned names asset, ingested into the same DB |
| Apple Translation framework | Platform | macOS 15+, on-device; Apple Intelligence strategy on 26.4+ |
| Core Audio process tap | Platform | macOS 15+; requires system-audio recording permission |

Compatibility: Apple Silicon, macOS 15.5+.

## Latency budget (expected)

| Stage | Cost |
|---|---|
| ASR chunk (algorithmic) | 160 ms fixed |
| Partial decode | step-spaced (1 s) window decodes; fast on the non-AR backends (Lite's SenseVoice and Balanced's Haas: hundreds of ms; Full's FunASR ~3–4× slower but still real-time) |
| Sentence close + translation | ~2–4 s after sentence end |
| **End-to-end vs. live** | **multi-second** (dominated by decode latency + sentence completion) |
