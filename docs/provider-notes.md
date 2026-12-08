# Provider implementation notes

A dated record from 2026-10-21, not current rules; see AGENTS.md.

Verified against official upstream sources on 2026-10-21.

- WhisperKit is now a product of `argmaxinc/argmax-oss-swift`. The app pins v1.1.1. Its manifest supports macOS 13; upstream's development prerequisites recommend macOS 14 and Xcode 16. Only WhisperKit is linked, not the speech synthesis or speaker diarization products. [Release](https://github.com/argmaxinc/argmax-oss-swift/releases/tag/v1.1.1), [manifest](https://github.com/argmaxinc/argmax-oss-swift/blob/v1.1.1/Package.swift).
- Whisper weights download from `argmaxinc/whisperkit-coreml` into Sayzen's Application Support folder. The resolved folder is remembered and passed as `modelFolder` with `download: false` on subsequent preparations. Model loading and transcription use Core ML on this Mac. First preparation can still download tokenizer files required by the model. The API does not send microphone recordings to a transcription server. Upstream recommends `large-v3-v20240930_626MB` for multilingual accuracy; `tiny` makes a smaller smoke test. [WhisperKit API](https://github.com/argmaxinc/argmax-oss-swift/blob/v1.1.1/Sources/WhisperKit/Core/WhisperKit.swift), [model selection](https://github.com/argmaxinc/argmax-oss-swift/tree/v1.1.1#model-selection).
- Anthropic calls go directly to `https://api.anthropic.com/v1/messages`, authenticated through `x-api-key` and `anthropic-version: 2023-06-01`. The stream requests text using `stream: true`; text deltas update the overlay as they arrive. SSE errors and a connection without `message_stop` fail explicitly instead of accepting a partial answer. [Messages API](https://platform.claude.com/docs/en/api/messages/create), [streaming protocol](https://platform.claude.com/docs/en/build-with-claude/streaming).
- Available model IDs are refreshed from `GET /v1/models`, following `has_more` and `last_id`. A user can also enter an exact model ID. [Models API](https://platform.claude.com/docs/en/api/models/list).
- The initial editable model ID is `claude-sonnet-4-6`, confirmed in the official [Sonnet4.6 documentation](https://platform.claude.com/docs/en/models/sonnet-4-6/overview). Available account models should be refreshed after entering the key.

The provider unit tests cover fragmented UTF-8/SSE, stream completion and errors, cancellation before transport, model pagination, fixed-host authentication, and safe HTTP errors. They do not constitute a live Anthropic or microphone/Whisper acceptance test.
