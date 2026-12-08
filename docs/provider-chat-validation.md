# OpenAI and OpenRouter native providers

A dated record from 2026-10-21, not current rules; see AGENTS.md.

Implemented 2026-10-21 using official OpenAI documentation and OpenRouter's API reference. This is fixture validation only: no real API key was read and neither provider received a live completion request.

`LLMProvider` uses `.anthropic`, `.openAI` (`openai`), and `.openRouter` (`openrouter`). `ChatCompletionClient(provider:session:)` exposes `stream`, `run`, and `models` with the same callback shapes as `AnthropicClient`. AppModel owns selection, per-provider models, and Keychain entries.

- Requests use only `https://api.openai.com/v1` or `https://openrouter.ai/api/v1`, with Bearer authentication in a native header. Redirects are denied, including same-host redirects. Errors omit provider response bodies and keys. OpenAI requests set `store:false`.
- Chat requests use `max_completion_tokens:4096`. This counts visible output and reasoning; hitting the output limit is reported as incomplete instead of accepting a truncated answer. Manually supplied model IDs must support Chat Completions and the requested tools/images.
- The SSE reader handles comments, CRLF, fragmented UTF-8, and `[DONE]`. It requires both a terminal finish reason and `[DONE]`; a partial response, malformed tool call, server error, or incomplete generation fails. OpenRouter's repeated finish reason in its empty final usage frame is accepted.
- Anthropic-shaped input text and base64 images convert to Chat Completions content parts; tool schemas convert to function definitions. Complete assistant tool calls and tool responses replay to the next model round. OpenRouter reasoning text/summary fragments merge into compatible adjacent logical blocks, including late signatures; encrypted blocks remain separate and explicit empty arrays are retained. Reasoning stays outside displayed answer text. The provider SDK’s encrypted Gemini tool-round `stop` compatibility case is supported.
- Each run allows at most twelve model requests and twelve tool calls. Cancellation is checked before requests, after streamed callbacks, before and after tools, and before further rounds. Only the original enabled tool names execute; the application's dispatcher still owns approval. Bounds cover SSE frames, total round data, answer text, reasoning, tool arguments/results, model listings, images, and request bodies.

`swift test --filter ChatCompletionClientTests` passed **14 tests** on this Mac (final compile 2.43 s). Both provider fixtures verified fixed endpoint/auth headers, model IDs, schema/image conversion, two interleaved tool calls, MCP error cards, hidden signed reasoning replay, one-byte Unicode fragments, persistent HTTP completion at `[DONE]`, cancellation while waiting and around tools, model deduplication, HTTP-body redaction, redirect denial, and response bounds.

Primary references:

- [OpenAI Chat Completions create](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create)
- [OpenAI models list](https://developers.openai.com/api/reference/resources/models/methods/list)
- [OpenRouter Chat Completions create](https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion)
- [OpenRouter models list](https://openrouter.ai/docs/api/api-reference/models/list-all-models-and-their-properties)
- [OpenRouter streaming](https://openrouter.ai/docs/api_reference/streaming)
- [OpenRouter reasoning details and replay](https://openrouter.ai/docs/guides/best-practices/reasoning-tokens)

An independent review identified fragmented reasoning replay before final validation. A deterministic regression failed first, then passed after reassembly matched the [official OpenRouter provider implementation](https://github.com/OpenRouterTeam/ai-sdk-provider/blob/main/src/chat/index.ts). The [upstream issue and fix](https://github.com/OpenRouterTeam/ai-sdk-provider/issues/519) document the resulting second-turn API rejection.
