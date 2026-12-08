# Local Whisper vocabulary conditioning

The app supplies dictionary spellings to the Whisper decoder. This applies to the Whisper models only; Parakeet, the default for English, takes no prompt. `WhisperService.transcribe(audioPath:language:vocabulary:)` and its `samples:` twin (`Sources/Sayzen/Providers.swift`) build `DecodingOptions` with `WhisperVocabularyPrompt`, tokenizes using the loaded model's own tokenizer, and passes those options directly into `pipeline.transcribe`. The normal recording and history retry callers pass vocabulary snapshots owned by that operation. Only the final transcription is conditioned: the live preview runs without a prompt, which shifted its word timings. The helper does not send dictionary data to an API provider.

This is supported by the pinned Argmax/WhisperKit 1.1.1 source (checkout commit `1bbc57cb7fe6410248a685b1c5a3c6d56adc2ed4`):

- `Core/Configurations.swift:153` documents `promptTokens` as decoder conditioning; its initializer accepts the token IDs at line 209.
- `Core/TranscribeTask.swift:90` applies the prefill; `Core/TextDecoder.swift:198` prepends a previous-text token plus the supplied text tokens before the usual task/language tokens.
- `Core/TextDecoder.swift:199` caps the prompt to `(Constants.maxTokenContext / 2) − 1`; the pinned `Constants.maxTokenContext` is 224, giving **111 conditioning tokens**.
- `Core/Models.swift:1171` exposes the model tokenizer's actual `encode(text:)` method. No alternative tokenizer or estimated word count is used in production.

`WhisperVocabularyPrompt` (`Sources/Sayzen/WhisperVocabularyPrompt.swift`) prefers an entry's written/canonical form and falls back to the spoken phrase for canonical-only entries. It normalizes whitespace/control characters, preserves Unicode spelling/case, deduplicates canonical terms case-insensitively, and considers at most the first 100 entries. Individual terms over 128 characters are skipped. It adds complete terms while the model tokenizer's result fits the budget, skipping a term that does not fit so a later shorter term can still be included. The budget is 72 tokens (`promptBudget`), well under the SDK's 111: a long list slows decoding and, over silence, makes the model recite the list back. The vocabulary arrives in priority order, the Dictionary's own words first and then project names, most recently used first. Total candidate text is capped at 4096 characters. The loaded Whisper tokenizer wraps ordinary text in special tokens; the helper strips those wrappers, matching the SDK prefill behavior, before counting the text-token budget. Negative IDs and decoder special tokens cannot enter this conditioning prompt. Empty vocabularies produce no prompt.

The prompt opens with one short sentence that names the coding agents, "Ask Claude, Claude Code, or Codex." (`agentPrompt`), so the budget never drops them; the vocabulary follows it, comma-separated, without the names that sentence already says. There is no synthetic transcription prefix. A transcript that only repeats the prompt (`isEcho`) is treated as no speech. It is supplied through `promptTokens`; `prefixTokens` remains nil. This influences recognition rather than guaranteeing a spelling or forcing those words into the transcript. Deterministic post-transcription alias/casing rules remain a separate step. Dictionary lists beyond the decoder context budget cannot all condition one utterance; whole terms are retained in existing list order rather than cutting a spelling halfway through.

## Automatic language correction

The same change fixes an existing Auto-language configuration error. WhisperKit's `DecodingOptions` defaults to `usePrefillPrompt=true`, and its default `detectLanguage` is the inverse of that option (`Configurations.swift:228`–229). Passing a nil language alone therefore left detection disabled and selected the default English prefill. `TranscribeTask.swift:341` only performs language detection when both `language==nil` and `detectLanguage==true`.

The helper now explicitly sets `detectLanguage=true` for nil, blank, or `auto` language and keeps prefill enabled for vocabulary conditioning. An explicitly selected language disables detection and is preserved after whitespace trimming.

## Validation

Deterministic `WhisperVocabularyPromptTests` cover canonical-only and alias forms, Unicode normalization and case deduplication, complete-phrase budgeting, invalid and special token rejection, entry and text bounds, and the SDK options for automatic versus explicit language. They use an injected tokenizer and load no weights, use no network and no microphone.

The opt-in cached-model check (`WhisperCachedVocabularyTests`, real Core ML on the Tiny model) was removed from the suite on 2026-10-25; the result below is from its last run.

Its last real cached-model result was written to `.build/whisper-vocabulary-smoke/result.json`: the model recognized “Whisper transcribes this sentence locally on my Mac.” exactly, ignoring punctuation/case; automatically detected `en`; and consumed **2 actual text conditioning tokens** for the canonical dictionary term. Cache/model loading took **0.583 s**, transcription **0.154 s**. The tokenizer is loaded through the SDK's strictly local-folder path and original adapter, with model downloading disabled. This validates the real decoder-options route and caught the tokenizer's special wrappers, which are now covered by a deterministic regression. It does not establish a measured accuracy improvement, arbitrary vocabulary coverage, native microphone behavior, or live API behavior.
