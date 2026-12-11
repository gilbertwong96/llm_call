# Roadmap

Where the wire layer stands, what it deliberately leaves out, and the order in which
further operation families would arrive. `docs/design.md` is the canonical spec; this
page is the plan, and it changes more often.

## 1. Delivered in 0.1

The implementation order the release followed, kept because it shows how the layers
depend on each other:

1. Canonical structs and types, including reasoning.
2. Codec behaviour, encoded request, error, capabilities.
3. OpenAI Chat codec with request/response/stream fixtures.
4. Anthropic Messages codec.
5. Gemini GenerateContent codec.
6. Generic OpenAI-compatible configuration.
7. `LlmCall.HTTP` on Finch and the default pool.
8. `LlmCall.JSON` as a behaviour, threaded through the codecs and resolved (with
   `http_opts`, `timeout`) from call option, provider, application environment and
   default. There is no configurable HTTP behaviour.
9. `LlmCall.Client`, `LlmCall.Provider`, and `complete/3`, `execute/2`, `fetch/2`.
10. `LlmCall.SSE`, `LlmCall.Stream` and `stream/3`.
11. The media IR (design §23): `Content.Video`, `Request.modalities`,
    `Capabilities.modalities`, `LlmCall.Media.Request`, `LlmCall.Media.Response`,
    `LlmCall.Operation`, `LlmCall.Media.Capabilities`, the `LlmCall.Media.Codec`
    behaviour, and the public media API.
12. `generate/3` and `poll/3` for the media IR.
13. The conformance suites published from `lib/`, the ban on `@moduledoc false`, and
    the adapter-authoring contract.
14. Provider-hosted tools: the builtin envelope, the `builtin_tools` capability, and
    the codec branches.
15. The media adapters under `LlmCall.Media.Dialect.*`: OpenAI Images, Gemini Imagen
    `predict`, Seedance, MiniMax Hailuo.
16. The OpenAI Responses codec (`POST /v1/responses`) on the HTTP/SSE transport.
17. The `LlmCall.WS` behaviour and `LlmCall.WS.Mint`, and the test servers that
    exercise them.

## 2. Delivered in 0.2

0.2 turned the streaming and validation edges into contract:

- A stream that ends without its protocol terminator is an error, not a synthesized
  stop.
- Header values must be printable ASCII with no leading or trailing whitespace, and
  an offending `api_key` never reaches the error message.
- `:pool_strategy` validates against Finch's own contract instead of accepting
  values Finch does not dispatch on.
- `Request.tools` accepts a `tool_call` module, and `LlmCall.StreamAssembler` bounds
  streamed tool-call arguments with `max_argument_bytes`.

## 3. Delivered in 0.3

Three kinds of change, none of them a new operation family: an authentication family
(a provider can sign what it sends), a fifth reference adapter together with the
binary framing it streams in, and observability for every call.

- `auth: {:sigv4, service: ..., region: ...}` with `credentials:` (a map or a 0-arity
  function) and `region:` client options. The signer runs in the transport, after the
  body is serialized, because the signature covers the bytes that go on the wire. It
  reproduces AWS's published `ListUsers` vector and replays eight request shapes
  signed by botocore — the canonicalisation the published vector cannot reach — and
  adds no runtime dependency.
- `LlmCall.Dialect.Bedrock.Converse`, the fifth reference adapter: text, tool use and
  tool results, with consecutive tool results merged into one user turn because
  Bedrock requires alternating roles.
- The capability boundary is explicit, and now per source: `image_input` and
  `file_input` are `LlmCall.Capabilities.Input` records naming the kinds a codec
  accepts (`inline`, `url`, `uri`, `file`), so a codec that takes bytes but not a URL
  can say so. Conformance derives its sample part from the declaration instead of a
  hard-coded URL image, which is what makes the declaration checkable.
- `{:uri, uri}` is a canonical source for a location only the provider can resolve,
  distinct from a URL the provider fetches. It is what makes Converse's `s3Location`
  reachable.
- Converse carries images and documents inline (`source.bytes`) and from S3
  (`s3Location`), with the media type mapped to Converse's `format` enum and a
  document's `filename` sent as `name`. An `https://` source is refused locally,
  because the service would answer `400`.
- Gemini's media source follows the same rule: `{:uri, _}` reaches `fileData.fileUri`
  for a `gs://` object or a Files API URI, and a URL or bare string is refused. Its
  `fileUri` was never a fetchable URL, so the old acceptance only moved the failure
  to the provider.
- A `{:sigv4, _}` client is refused by the WebSocket connection instead of
  handshaking unsigned.
- `Usage` carries Bedrock's prompt-cache token counters.
- `provider_options.bedrock` lands at the top level of the Converse request instead
  of inside `additionalModelRequestFields`, and the canonical envelope keys are
  reserved. That is what makes `guardrailConfig`, `performanceConfig`,
  `requestMetadata` and `promptVariables` reachable;
  `additionalModelRequestFields` is written nested, as it appears on the wire.
- `LlmCall.EventStream` decodes `application/vnd.amazon.eventstream`, the framing
  `ConverseStream` answers with: length prefixes, typed headers, CRC-32 over both the
  prelude and the message, and a truncation check at end of body. The test frames are
  generated by `@smithy/eventstream-codec` rather than by hand, so the decoder is
  checked against an implementation it shares no code with.
- `ConverseStream`: the same codec serves `/converse` and `/converse-stream`, maps
  `messageStart`, `contentBlock*`, `messageStop` and `metadata` onto the IR stream
  events, and reports an `exception` frame as a provider error. Usage arrives after
  `messageStop`, so the terminator is flushed at end of body and a stream that never
  reaches `messageStop` is an `:invalid_response`.

Not in it, and deliberately: signed WebSocket or bidirectional streaming, credential
resolution (still a non-goal, design §4), and internationalised hosts (refused with a
punycode hint).

## 4. Delivered in 0.4

The HTTP layer stopped treating every endpoint the same. Three changes, one of them
breaking:

- Two pools chosen by scheme, which is curl's rule: `LlmCall.Finch.HTTP2` for `https://`
  (`count: 1`, a 30 s keep-alive PING, one connection multiplexing) and
  `LlmCall.Finch.HTTP1` for `http://` (`size: 50`). The single HTTP/1 pool named
  `LlmCall.Finch` is gone. The split exists because HTTP/2 over plaintext is h2c prior
  knowledge — `PRI * HTTP/2.0` to Ollama gets nothing — so one rule cannot serve both.
- A provider may override with `pool: :http1 | :http2 | <Finch options>`, and
  `http_opts: [name: MyPool]` still wins. The declaration is a per-origin entry on the
  instance the scheme already chose, so two providers on one origin share a pool and the
  first declaration is the one in force.
- `config :llm_call, :pools` keys on the pool name and merges onto the library's shape
  rather than being handed to `Finch.start_link/1` as-is. A key naming neither pool is
  rejected at boot, because Finch would accept it and start a pool no request reaches.

Measured, not assumed: eight concurrent calls against a host that answers h2 took
1040–1081 ms over HTTP/1 (serialised) and 142–160 ms over one HTTP/2 connection. Those
are wall times for unauthenticated requests, so they measure the transport, not the
provider.

Two pieces came with it, both for the case the scheme rule gets wrong:

- `LlmCall.Protocol.downgrade/2` corrects one origin whose ALPN offers only `http/1.1`.
  Finch fixes a pool's module when it starts, so there is no per-connection negotiation
  and such a host fails every request after waiting out `:pool_timeout`. The correction
  is explicit and per-origin; it stops that origin's pool, so it interrupts what is in
  flight, and an origin already on HTTP/1 is left running so a caller correcting on every
  failure converges instead of killing a healthy pool.
- `LlmCall.PoolRegistry` holds the rule those two depend on: a record exists only if this
  library configured the pool that is running. `decide/2` is a pure function over the two
  things that can be known — is there a pool, and what was recorded — because keeping that
  rule in three private functions across two modules is what let two of them interact
  badly (design §27.7).

Errors changed in the same release: an exhausted HTTP/1 pool is `reason: :pool_timeout`
with `retryable?: true` rather than an opaque `:exception`, and Finch's HTTP/2 connection
reasons (`:disconnected`, `:connection_closed`, `:pool_not_available`, …) are retryable,
against a previous classification that told callers a new attempt could not help.

Not in it, and deliberately: per-origin entries in `config :llm_call, :pools` (that
config names a pool, not an origin; tuning one endpoint is a provider's `pool:`), and a
protocol-preference setting. The scheme is the rule, and `pool:` is the override.

## 5. Delivered in 0.5

Two additions and one break:

- `%LlmCall.Content.Raw{}` is accepted in `system:` on the codecs whose protocol has a
  block shape for one — Anthropic and Gemini — which is what makes an Anthropic
  prompt-cache breakpoint reachable on the stable prefix. That cache is opt-in, so without
  a breakpoint its counters read zero. OpenAI Chat, OpenAI Responses and Bedrock Converse
  refuse the raw part in that field the same way they already refused it in a message, and
  the error names the field instead of the encoder crashing.
- `:message_start` carries `%LlmCall.StreamDelta.MessageStart{id, model}`, the response
  identity the provider announced before its first delta. This is the break: the delta was
  `nil`, so a consumer matching that has to match the struct. Bedrock emits it with both
  fields `nil` — its request id travels in an HTTP header, not the stream — and `nil` means
  "the provider did not announce it here", not "the codec forgot".
- `LlmCall.Conformance` enforces the delta's module *and* that `id` and `model` are strings
  or `nil`. The struct alone was not the contract, and an out-of-tree codec that still
  emits `nil` now fails the suite.

Not in it, and deliberately: OpenAI Chat and Gemini still surface no identity on the
stream. Both repeat it on every chunk — `id`/`model`, `modelVersion`/`responseId` — and
mapping it would mean starting to emit `:message_start` on two protocols that never did,
which is a new event rather than a new field on an existing one. Reading `Response.id`
from a buffered call is how to get it there today.

## 6. Delivered in 0.6

The transport became a choice a call can name, without the library taking the socket.

- `LlmCall.stream/3` takes `transport:`: `:sse`, the default, which opens nothing until the
  stream is reduced, or `{:websocket, connection}`, which delegates to
  `LlmCall.Dialect.OpenAI.Responses.Connection.create/3` and returns that lane's
  `%Connection.Stream{}`. A host with a per-run transport setting reduces one event shape
  instead of holding two APIs, which is the migration the seam was missing for.
- What the WebSocket transport cannot honour is refused rather than dropped: `codec:`,
  `on_event:` and `headers:` are `:validation` errors, and `nil` or `[]` — how a caller
  spells "none", and what the SSE path accepts — do not trip them. The `client` passed to
  `stream/3` must be the connection's, since the connection supplies the credential and the
  codec; `Connection.client/1` answers it.
- `Connection.start_link/1` refuses a client whose declaration has no Responses codec before
  the handshake. `create_lane/4` encodes with `Responses` whatever the declaration says, so
  such a client used to be sent as a wire its provider never offered.
- Every reference to a connection resolves to a tagged error: an invalid shape is
  `:validation`, and a reference the runtime cannot reach — dead process, unregistered name,
  a `:via` module that is not loaded — is `:transport`. Previously the first raised
  `FunctionClauseError` and the last raised `UndefinedFunctionError` out of `stream/3`.

Not in it, and deliberately: process ownership. The host supervises one connection per
client, keys its own reuse, and owns `:websocket_cached`. A facade that owns the lifetime
was weighed and deferred: it moves process ownership into the library, which design §25.2
assigns to the caller, and it would have to answer the keying question this option leaves
open. The other asymmetry left standing is observability: a lane emits no
`[:llm_call, :stream, ...]` while `%LlmCall.Stream{}` emits five, which is documented but
not yet closed.

The embedding family is the rest of the release: the first operation family added since
0.1, built as the row in §12.3 describes — a small IR (`LlmCall.Embedding.Request`,
`.Vector`, `.Response`, `.Capabilities`) with both client tiers (`embed/3` and the
transport-free encode/decode functions) and three adapters: OpenAI `POST /v1/embeddings`,
Gemini `batchEmbedContents`, and Bedrock's `InvokeModel`, which reuses the signer the 0.3
auth family built.

## 7. Delivered in 0.7

One gap in provider configuration, closed without touching a codec.

- A provider declaration and `client/1` accept `paths:`, a map from the path a codec
  would have sent to the path that is sent. GitHub Copilot's
  `POST https://api.githubcopilot.com/chat/completions` and z.ai's
  `POST https://api.z.ai/api/paas/v4/chat/completions` are declarable, where before the
  only way out was a codec that shadowed the dialect and reimplemented its private body.
- The key names what is replaced, so the override cannot reach another family on the
  same client, and a path the map does not name goes out unchanged — Gemini's
  per-request `:streamGenerateContent` among them. Resolution sits in one place,
  `url/3`, where `base_url`'s own prefix is already joined in front, so a versioned base
  composes with a replacement that starts at `/chat`.

Not in it, and deliberately: naming a path a codec builds per request (an async media
poll appends its job id), and the Responses WebSocket handshake, which builds its own
URL. A key that matches nothing is a no-op rather than an error, because a codec's path
only exists after `encode_request/2`.

## 8. Delivered in 0.8

The Gemini codecs reach Vertex, and a path that carries a per-request value became
expressible without a codec option.

- `paths:` takes a 1-arity function on `client/1`, receiving the path the codec encoded.
  The map shipped in 0.7.0 could only name a fixed path; Vertex's carries the project and
  the location, so there was no key to write. A function is not a literal, so it replaces
  a declared map outright, and it runs for every request the client makes.
- `LlmCall.Endpoint.Vertex` is the preset: `base_url/1` for the per-location host —
  `global` has no `-` prefix, and `us`/`eu` answer on `.rep.googleapis.com` — `path/1` for
  the `/v1/projects/{p}/locations/{l}/publishers/google/models/` rewrite, and
  `client_options/1` for both. One prefix covers chat, Imagen's `:predict` and
  `:batchEmbedContents`, so no codec changed and the conformance assertions still hold.

Not in it, and deliberately: a `vertex:` option on the codec. A codec receives
`%LlmCall.Config{}`, which carries no per-client codec parameter, so the option would have
opened a public config surface with one consumer and taught three codecs the same
deployment. The gap it leaves is Vertex's tuned-model endpoint
(`projects/{p}/locations/{l}/endpoints/{id}`), which `path/1` can gain when someone asks.

## 9. Delivered in 0.9

An OpenAI-wire transcript can carry the reasoning it was decoded from, which is what a
resumed session has to send to continue the turn it came from.

- `%LlmCall.Content.Thinking{}` gains `id`, the provider's identifier for the block. The
  Responses wire refuses a reasoning item that comes back without one, and `signature`
  was already holding `encrypted_content`; Anthropic and Gemini issue no id, so it is
  `nil` there and nothing about their replay changes.
- Chat writes an assistant message's thinking texts into one `reasoning_content` string,
  the field its decoder already read, joining several blocks with a newline. A message
  whose only part is thinking keeps `content: nil`.
- Responses rebuilds the typed `reasoning` item from `id`, the part's text and
  `encrypted_content`, in the order the parts were decoded, so a turn that reasoned
  before each tool call goes back the way it arrived. One shape it refuses rather than
  forwards: a turn that would end with a reasoning item. An item whose summary text is
  empty decodes as `%Content.Raw{}` and is replayable from 0.10 (§10).

## 10. Delivered in 0.10

Streaming is in it too. Every thinking delta carries the item's id, and
`response.output_item.done` — the authority for the item — emits one terminal delta with
the id and `encrypted_content`, and with the item's text when the stream sent none. An
item whose summary text is empty goes back verbatim as a `%StreamDelta.Raw{}` when the
stream sent no text for it, so a block folded from a stream encodes back the way the
same turn decodes without streaming. A multi-part summary folds newline-joined, as the
decoder joins it; a provider that sends the parts of one kind out of order is refused by
name rather than folded out of order, which is the rule the official SDKs assume.

Not in it: an item whose only text arrives as raw reasoning text
(`response.reasoning_text.delta`, empty summary). Decoded without streaming it stays
`%Content.Raw{}` with its `content` intact; folded from a stream it becomes
`%Content.Thinking{}` and goes back as one `summary` entry, because reconciling them
would mean buffering the turn. Nor is a turn that streams both summary text and raw
reasoning text for one item: the decoder prefers the summary there, and the stream folds
both as text.

## 11. Delivered in 0.11

A second Google protocol. The plan models — `gemini-4-hydrogen`, `gemini-4-neon`,
`gemini-4-carbon`, `gemini-3.5-flash-lite` — are not served by `generateContent`; they
answer on `POST /v1beta/interactions:createPerUserQuota`, which takes one flat list of
conversation *steps* rather than role-tagged messages, and streams steps rather than
candidates. `LlmCall.Dialect.Gemini.Interactions` encodes and decodes that shape, and
runs the same codec conformance suite as the four protocols beside it that have chunk
fixtures — Bedrock Converse keeps its own frame-level suite.

Two things only this protocol needs. A `function_call` must follow a `thought` carrying
the model's signature, so the codec refuses a hand-built call with no signed thought
unless the caller asks for the endpoint's `skip_thought_signature_validator` sentinel
with `provider_options: %{thought_signature: :skip}` — the decoder fills the signature,
so a replayed turn needs nothing. And a plan call fails in four ways: two share `429`
and the provider string `RESOURCE_EXHAUSTED`, so `LlmCall.Error.reason` gained a
codec-produced verdict — `{:quota_exhausted, period}`, `:model_not_on_plan`,
`:reauthentication_required` and `:plan_unavailable` — while an ordinary per-minute
`429` keeps `reason: nil` and `retryable?: true`.

The allowance's reset time is not a codec verdict: `Retry-After` never reaches
`decode_error/2`, and the client already parses it into `retry_after_ms`.

Not in it: DPoP itself — the token is the caller's and a proof is a module they write —
but the seam it needed landed here. `auth: {:signer, module, opts}` hands the outbound
request, after the body is serialized, to any module exporting `sign/2`, and
`{:sigv4, opts}` became that seam's first instance. A DPoP proof is now a provider
declaration rather than a change to `Provider`/`HTTP`. Credential acquisition, refresh
and a retry after a `401` that carries a `DPoP-Nonce` stay the caller's, because the
library never retries.

### 11.1 Wire assumptions this release could not verify

Four things the code now relies on, none of which a reader of this repository can
check. Each was inferred from evidence in the tree rather than from the endpoint's own
documentation, and each is written down so a later caller who hits the endpoint for
real can correct it without re-deriving it.

- **The `interactions` endpoint accepts Gemini's OpenAPI subset.** The codec validates
  a function's `parameters` through `LlmCall.Dialect.Gemini.Schema`, the same subset
  `generateContent` enforces. The evidence is that both sit under one host and one
  `v1beta`, and that the README and `docs/design.md` already promised "a schema the
  protocol cannot express is a `:validation` error instead of a request the provider
  refuses". If the endpoint takes plain JSON Schema instead, both the projection
  `LlmCall.Tools` applies to a protocol and this validation are wrong for it.
- **`step.stop` may carry a call's whole `arguments`.** Both shapes are read — a JSON
  string and the object the non-streaming decoder returns — but the object shape is
  inferred from `decode_response/2`, not from a streamed frame that was seen.
- **A thought signature arrives whole, in one frame.** If the endpoint splits it, the
  fold documented on `LlmCall.StreamDelta.Thinking` keeps only the last part
  (`delta.signature || block.signature`). That fold is the caller's — the library emits
  the deltas and assembles tool calls only — so it is a convention to revise, not a
  function to fix.
- **The four plan model ids.** `gemini-4-hydrogen`, `gemini-4-neon`, `gemini-4-carbon`
  and `gemini-3.5-flash-lite` are named here. Only `gemini-4-hydrogen` is ever used as
  a model — the conformance fixture and the codec's tests send it; `gemini-4-neon`
  appears once, as text inside a `400` message the error decoder classifies; the other
  two appear in no code at all. None was checked against Google's catalogue.

## 12. Further operation families

0.1 ships two operation families — completion (`LlmCall.Codec`) and media generation
with its long-running operations (`LlmCall.Media.Codec`) — plus the Responses
WebSocket transport. Further families follow the same rule as design §25.3.1: **a new
operation is a new IR plus a codec behaviour**, and never a new field on `Request`.
Adding one is therefore additive and does not disturb the IR contract.

### 12.1 What a family costs

A codec is small; the fixed cost per family is what surrounds it, and it multiplies per
provider:

- the canonical request/response/capabilities structs;
- a codec behaviour, an adapter macro and a conformance suite;
- one adapter, fixture set and wire-fact verification per provider;
- client entry points, documentation and CHANGELOG surface.

The suite cost scales with the family's wire surface, not with its importance. An
embedding suite covers shapes, vector dimensions, usage and errors — no stream, no
operation state machine, no asset hop — so it is a fraction of the media suite. The
Bedrock codec is the recent data point: about 300 lines of codec, one fixture set and
one conformance line, against a signer that took as long as the codec itself — which
is why it is an auth family and not an operation family.

That cost model is the reason the order below exists: breadth is the wrong thing to buy
first. The library's claim is a verifiable wire contract, not "every model in every
modality"; a full-client library already occupies that ground.

### 12.2 Prerequisite: parameterise the family

Completion and media are currently two hand-written pipelines: two behaviours, two
adapter macros, two conformance skeletons, two client surfaces. Writing a third and
fourth family by hand multiplies that plumbing. Before family #3, one refactor turns
"a family" into a parameterised mechanism — codec behaviour, adapter macro, conformance
skeleton, client entry points — with media as its first instance. That is a
reorganisation, not a feature, and it belongs in a 0.x minor. That refactor has
since landed, narrower than this paragraph describes; §12.3 records what actually
shipped.

### 12.3 Order and verdict

| Operation | Canonical shape | New family | Demand | Plan |
| --- | --- | --- | --- | --- |
| Embeddings | `{model, input, dimensions?}` → vectors + usage | yes, small | highest: a conversation library is almost always paired with a vector store | delivered in 0.6; rerank did not ship with it |
| Rerank | `{model, query, documents, top_n?}` → ordered scores | shares the vector family | medium, narrow vendor set | next minor |
| Speech | text in, media bytes out | media-shaped | medium-low | after the family refactor (7.2) |
| Transcription | bytes in, text and segments out; needs the multipart boundary the transport deliberately does not own (design §23.7) | yes | medium | after the family refactor, once that boundary has a design |
| OCR | image or file in, text out | **no**: `Content.Image` and `Content.File` in a chat request already express it for every multimodal codec | low | documentation; a dedicated endpoint only on demand |
| Evaluation | "answer named questions about this text/JSON" | **no**: it is an upper-layer abstraction built on chat or structured output, not a provider endpoint | low | never in core |

Rerank is the first family the signing work pays for twice: Bedrock's rerank endpoint
takes the same `{:sigv4, ...}` declaration and the same client, so the family's cost
there is the codec alone. That is the concrete argument for the auth seam having been
the right one to build before a third operation family.

The order stands; the releases did not. 0.2 through 0.5 added no operation family: they
spent their budget making the existing layers' contracts true — stream termination and
validation (0.2), signing and a fifth adapter with its binary framing (0.3), the HTTP
transport's two-pool shape and the error vocabulary that makes its failures legible
(0.4), and a raw block in `system:`, which is how a cache breakpoint reaches the stable
prefix (0.5). The table above is therefore an order, not a schedule.

Embeddings, the first row, arrived in 0.6; §6 records what it contains. Rerank did not
arrive with it and remains the next family; why its Bedrock cost is the codec alone is
the paragraph above.

The §12.2 refactor landed before it, narrower than the paragraph describes:
`complete/3`, `generate/3` and `embed/3` share one dispatch in `LlmCall`, while the
family's behaviour, adapter macro and conformance module stay separate, because they
differ for a reason. Design §25.3.1 now carries the checklist that difference leaves
for family #4.

The third family also left one seam recorded rather than fixed. `LlmCall.Dialect.Helpers`
— the neutral `helpers` layer — now carries Bedrock vocabulary (`decode_bedrock_error/3`,
`encode_model/1`), because `.reach.exs` classifies `LlmCall.Dialect.Bedrock.*` as `chat`
and forbids `{:embedding, :chat}`. The embedding Bedrock codec correctly cannot depend on
the chat layer, but the workaround put one provider's vocabulary in the shared layer.
Family #4 should not inherit that silently: either the helpers stay provider-neutral, or
the dependency policy names the provider helpers a family may share.

### 12.4 Criteria for adding a family

A family enters the core only when all three hold:

1. its canonical shape is expressible without `provider_options`;
2. at least two providers need it — a single-vendor endpoint belongs in the
   application, not in a protocol library;
3. someone carries the per-provider adapter and verification cost, and the conformance
   suite for the family is written in the same change.
