# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

## 0.11.0 - 2026-12-11

### Breaking changes

- `LlmCall.Client.signer` is now `nil | LlmCall.Auth.Signer.Declaration.t()` instead of
  `nil | %{service: String.t(), region: String.t()}`. A caller that reads `client.signer`
  or hand-builds the struct has to change with it; `{:sigv4, opts}` declarations do not.
  The declaration is a struct rather than a map because its two fields have different
  exposure: `opts` — the obvious place for a signing key — stays out of `Inspect`, while
  `module` is printed, so a log line still says which signer ran.
- `LlmCall.Dialect.OpenAI.Responses.Connection` refuses a signed client with
  `{:error, :signed_websocket_unsupported}`; the atom was `:sigv4_websocket_unsupported`,
  which named one signer for what is now any of them.
- `api_key:` is refused for `{:sigv4, opts}` and `{:signer, module, opts}` auth. Neither
  shape reads it, so the key was dropped without a word and the request went out with only
  the signer's credential — or with none at all, when the signer reads none. `credentials:`
  is where a signer looks, and a client that passed both now fails at `client/1` instead
  of silently discarding one.
- An error body that decodes to anything but an object — an array, a string, a number,
  `false` — now reaches `decode_error/2` on both the streaming and the non-streaming
  path, where it used to be reported as `kind: :transport` with *"body is not a JSON
  object"*. A JSON `null` still carries nothing to classify and stays a `:transport`
  error. Every reference codec answers an unrecognized payload with
  `kind: :invalid_response`, so a caller that branches on `kind` for a malformed body
  reads a different value. The widening is what lets
  `LlmCall.Dialect.Gemini.Interactions` read Google's array-shaped `401` and `403`.

### Added

- `LlmCall.Dialect.Gemini.Interactions` — the protocol Google's plan models answer on
  (`POST /v1beta/interactions:createPerUserQuota`), which serves `gemini-4-hydrogen` and
  siblings that `generateContent` does not. It encodes the endpoint's flat step list
  (`user_input`, `thought`, `model_output`, `function_call`, `function_result`) and
  decodes its step-based stream onto the canonical event union. A `function_call` needs
  the `thought` signature that precedes it, so a hand-built turn is refused unless the
  caller asks for the endpoint's sentinel with `provider_options: %{thought_signature:
  :skip}`; a decoded turn replays without help because the decoder fills the signature.
  A `tool_call` module is projected into Gemini's schema dialect, the same one
  `generateContent` gets, and its `parameters` are validated against the subset both
  codecs share — a construct Gemini cannot express is a local `:validation` error.
- The four ways a plan call fails are distinguishable through `LlmCall.Error.reason`:
  `{:quota_exhausted, period}`, `:model_not_on_plan`, `:reauthentication_required` and
  `:plan_unavailable`. An ordinary per-minute `429` keeps `reason: nil` and stays
  retryable, and the allowance's reset time stays where the client already puts it, in
  `retry_after_ms`.
- `auth: {:signer, module, opts}` declares any module whose `sign/2` returns the request
  to send, so auth that depends on the encoded request — a DPoP proof, an AWS signature —
  has a seam instead of a hard-coded special case. The signer sees
  `LlmCall.HTTP.Request` after the body is serialized, which is the only point a body
  hash can be correct, and receives the declaration's options merged under the transport's
  `query:` and the client's `credentials:`. `{:sigv4, opts}` keeps working and is now this
  seam's first instance.
- `LlmCall.Auth.Signer` is the behaviour behind that shape. `LlmCall.Auth.SigV4`
  declares it and changes nothing else.
- `LlmCall.Dialect.Gemini.Schema` holds the OpenAPI subset Gemini accepts as a
  function's `parameters`. Both Gemini codecs validate through it, so the same schema is
  refused by either one, and the error names the codec that asked.

### Changed

- `LlmCall.Error.reason` is no longer transport-only. A codec may set it for a
  `:provider` verdict its wire carries that `code` cannot name; every other kind still
  leaves it `nil`, and `status` stays client-only. `LlmCall.Conformance.assert_error/2`
  now allows that shape, so an out-of-tree adapter that sets a reason for any other kind
  is still rejected. No codec that shipped before this release sets one, so no existing
  caller sees a different value.
- A signer that raises, throws or exits, or returns something other than
  `{:ok, %LlmCall.HTTP.Request{}}` or `{:error, %LlmCall.Error{}}`, fails the call with a
  `:validation` error naming the module, instead of letting the failure escape. A
  `credentials:` function that fails any of those three ways is reported separately,
  under its own name.

### Fixed

- `LlmCall.Dialect.Gemini.Interactions` no longer raises while decoding a malformed error
  body. A `details[].violations[]` element that is not an object, or a `quota` field that
  is not one, made `get_in/2` raise out of `LlmCall.complete/3`; both now read through
  `LlmCall.Dialect.Helpers.nested/2`, which the rest of the library already uses for the
  same reason. The plan verdict is also read only for a `:provider` failure, so a payload
  the codec already rejected is not classified a second time.
- The same codec no longer raises when `incomplete_details` is not an object; it reports
  `:unknown` rather than a token verdict.
- A step frame with no usable `index` keeps its payload as a raw event instead of opening
  a content block. `nil` is a legal map key, so two index-less starts overwrote each other
  and a later stop could close the wrong block.
- An image in an assistant turn reports that images belong to a user turn, instead of
  saying it must be inline base64 when it already is.
- `LlmCall.Dialect.Gemini.Interactions` now reads the endpoint's real error bodies.
  Google's zero-quota signal is `quotaValue` — an int64 JSON carries as a string — not
  the `quota.limit` this codec assumed, so a model outside the plan was classified as a
  spent allowance and told to wait for a reset instead of to switch models.
  `ErrorInfo.reason` is read for `ACCESS_TOKEN_SCOPE_INSUFFICIENT` and
  `SERVICE_DISABLED`, a `400` that says the request is not supported joins the
  per-user-quota one, a zero limit named in the message counts, and a body that arrives
  as a JSON array — each element wrapping a `google.rpc.Status` in an `error` key — is
  read from its first element. A `402`,
  a `403` with no more specific signal, and a disabled project are the new
  `:plan_unavailable` verdict — distinct from `:model_not_on_plan`, because the account
  has no eligible plan and switching models does not help.
- The same codec's request body omits what the endpoint does not need: a tool's
  `description` when it is `nil`, `is_error` on a `function_result` that did not fail, an
  empty `summary` on a `thought`, and `generation_config` when there is nothing to
  configure — including `tool_choice` when there are no tools. An `arguments_delta` reads
  `arguments` rather than preferring `text`.
- `LlmCall` and `LlmCall.Stream` hand a decoded error body to `decode_error/2` whatever
  its shape, except a JSON `null`, which carries nothing to classify and is reported as
  a `:transport` error keeping the status on both paths. `LlmCall.wire_value()` already
  admits a list, and Google's 401 and gateway 403 arrive as one, so the map-only match
  was refusing bodies the codec contract covers.
- A request whose `params` or `provider_options` is not a map, or whose `tools` holds
  something that is not a `LlmCall.ToolSpec`, is now refused with a `:validation` error
  instead of raising `BadMapError` or `FunctionClauseError` out of
  `LlmCall.Dialect.Gemini.Interactions`. The first two read through the guard every
  other codec uses, and `provider_options` is shape-checked before the signature rule
  reads it; the third gained the catch-all `LlmCall.Dialect.Helpers.validate_tool_spec/3`
  already has.
- A signer's `throw` or `exit` no longer escapes the call. `rescue` catches neither, and
  the seam's promise is that caller-supplied code fails one call rather than the process.
- `LlmCall.Dialect.Gemini.Interactions` keeps a thought signature that arrives on
  `step.start`. `content_start` carries no delta, so the signature now rides a
  `thinking_delta` whose `text` is `""`; dropping it left a streamed thought that
  `validate_request/2` then refused to replay, while the non-streaming decoder read the
  same field.
- The same codec needs `interaction.completed` to finish a stream. `[DONE]` alone used to
  end it as a finished turn carrying no usage, no stop reason and no id; it is now an
  `:invalid_response` error, which is what a missing terminator already was for every
  other reference codec. A block whose `step.stop` never arrived is closed before
  `interaction.completed` emits its terminal events.
- The same codec reads an interaction status it does not name as `stop_reason: :error`
  rather than `:unknown`, so a failed interaction is not reported as a finished turn. A
  status that is absent still reads as `:unknown`.
- The same codec no longer folds a typed delta into a block that does not own it: a delta
  whose index has no open block, or whose type is not that block's, stays a raw event.
- `LlmCall.Stream` reports a JSON `null` error body as a `:transport` error keeping the
  status, which is what `LlmCall.complete/3` already did. It used to hand `nil` to
  `decode_error/2`, so the same response read as `:invalid_response` on one path and
  `:transport` on the other.
- `LlmCall.Dialect.Gemini.Interactions` no longer swallows why an interaction was
  incomplete. Only a `incomplete_details.reason` naming a token or length limit produced
  a verdict, so a content-policy stop read as `:unknown` off the stream path and as `nil`
  — a value outside the canonical union — on it, while `generateContent` reports the same
  family as `:content_filter` and a failed generation as `:error`. Both paths now agree,
  and an incomplete interaction with no cause at all reads as `:unknown` rather than
  `nil`.
- The same codec keeps the arguments of a call delivered whole on `step.stop`. The
  non-streaming decoder reads that field as the object it is, while the streaming one
  read it as text and dropped an object, so the call finalised as a success carrying
  `arguments: %{}` and no error. An object on the stop is now encoded for the assembler
  to parse back, which is what an `arguments_delta` fragment already was.
- The same codec no longer drops a frame it does not model. An `event_type` outside the
  ones it names reached the caller as silence, unlike an index-less step, an unowned
  delta or an unmodelled step type, all of which already arrive as a
  `LlmCall.StreamDelta.Raw{}`. A map frame now arrives that way too.
- `LlmCall.Conformance.assert_error/2` refuses a `:provider` verdict that reuses a
  transport reason. `Error.reason` has two producers sharing one namespace, and the rule
  that an adapter must not reuse the transport's vocabulary is stated in `LlmCall.Error`,
  in `LlmCall.Conformance` and in `docs/design.md` — but only the type was checked, so
  `%LlmCall.Error{kind: :provider, reason: :econnrefused}` passed. It is refused against
  the vocabulary `LlmCall.Error` already carries, and an out-of-tree adapter that reuses
  one now fails conformance.
- `LlmCall.Auth.Signer` no longer says the query travels separately from `url`. The
  request a signer is handed already carries the query in its URL, encoded for the wire;
  `:query` is the map to canonicalise from, because the two encodings differ and SigV4's
  canonical form sorts after encoding and writes a space as `%20` where the URL has `+`.
  A signer that read the documented contract and appended `:query` to `request.url` would
  have signed a URL carrying the query twice.

## 0.10.0 - 2026-12-09

### Added

- A streamed Responses reasoning item is now replayable: every thinking delta carries
  the item's id, and `response.output_item.done` emits one terminal delta carrying the id
  and `encrypted_content`, so a block folded from a stream goes back the way a decoded one
  does. An item the IR cannot model — one whose summary text is empty — arrives verbatim
  as a `%LlmCall.StreamDelta.Raw{}` on `:message_delta` when the stream sent no text for
  it, so the text a caller already folded stands.
- A `%LlmCall.Content.Raw{}` in a Responses request is now encoded verbatim as an `input`
  element, in the order the part appears — the escape hatch for input items the IR does not
  model, such as `additional_tools`. An item needs a binary `"type"` inside `data` and must
  be JSON-encodable; the Chat wire still refuses raw content. A message content part is not
  an input item, so an annotation, a refusal or any other content part the decoder does not
  model is refused on the way back rather than sent as an element the API rejects.

### Changed

- A streamed Responses reasoning item whose part index goes backwards for one kind of
  reasoning text is now a named `:invalid_response` instead of text folded out of the
  order the provider sent; an empty delta at such an index stays a no-op. Parts are
  append-only on the wire, which is what the official SDKs assume.
- A streamed reasoning item whose text arrives only as `response.reasoning_text.delta`
  folds into `%LlmCall.Content.Thinking{}` and goes back as one `summary` entry, while
  decoding the same item without streaming yields `%Content.Raw{}` with its `content`
  intact. Reconciling the two would mean buffering the turn. An item whose summary text
  is empty and that streamed no text still goes back verbatim.
- A streamed multi-part reasoning summary now folds newline-joined, the way the decoder
  joins the parts — including a summary that starts partway in, whose skipped parts count
  — and `response.reasoning_summary_text.done` / `response.reasoning_text.done` no longer
  emit a raw `:message_delta`.
- A Responses reasoning item whose summary text is empty is now replayable: it decodes
  as `%Content.Raw{type: "reasoning"}`, which the request side accepts and sends back
  verbatim, so `reasoning: %LlmCall.Reasoning{summary: :auto}` is no longer what makes a
  reasoning part replayable.
- An unmodelled Responses message content part now decodes as
  `%Content.Raw{type: "content_part", data: part}`, with the part's own type inside `data`;
  it used to carry that type as the label.
- In a Responses user turn the tool results are still emitted before the turn's message
  item, whatever the order of the parts; a raw item keeps its position among the message
  runs around it.

## 0.9.0 - 2026-12-08

### Added

- `%LlmCall.Content.Thinking{}` gains `id`, the provider's identifier for the block —
  set by the Responses wire (`rs_…`) and `nil` on the Chat, Anthropic and Gemini wires.
- An assistant thinking part now encodes on the OpenAI Chat wire as `reasoning_content`
  (the message's thinking texts joined with a newline) and on the Responses wire as the
  typed `reasoning` item, in the order the parts were decoded. The item needs its `id`
  and something after it: a turn that would end with a reasoning item is refused, because
  the wire rejects a reasoning item with no message or function call after it. A Chat
  message whose only part is a thinking block keeps `content: nil`.
- A Responses reasoning item whose summary text is empty still decodes as
  `%Content.Raw{type: "reasoning"}`, which cannot be replayed; ask for a summary with
  `reasoning: %LlmCall.Reasoning{summary: :auto}` to get a replayable part. The refusal
  now says so instead of reporting raw content.

### Changed

- The Chat wire no longer rejects `%Content.Thinking{}` in an assistant message. A caller
  that relied on that `:validation` error to detect a stray thinking part now gets a body
  instead.

## 0.8.0 - 2026-12-04

### Added

- `paths:` also takes a 1-arity function, on `client/1`: it receives the path the codec
  encoded and returns the one to send. A map cannot name a path that carries a
  per-request value, and a function is not a literal, so it replaces a declared map
  outright and runs for every request the client makes.
- `LlmCall.Endpoint.Vertex` points the Gemini codecs at Vertex: `base_url/1` for the
  per-location host (including `global`, which has no `-` prefix, and the `us`/`eu`
  multi-region hosts), `path/1` for the
  `/v1/projects/{project}/locations/{location}/publishers/google/models/` rewrite, and
  `client_options/1` for both at once. One rule covers all three Gemini codecs, and no
  codec changed.

### Fixed

- `client/1` names a client option given twice instead of reporting it as unknown: a
  keyword list built by `++` and then overridden kept both, and `Keyword.keys/1 --`
  removes one occurrence, so the second read as an unknown key.

## 0.7.0 - 2026-12-04

### Added

- A provider declaration and `client/1` accept `paths:`, a map from a codec's path to
  the path that is sent instead, so a vendor whose endpoint is not
  `<base_url>/<codec path>` — GitHub Copilot's `/chat/completions`, z.ai GLM's
  `/v4/chat/completions` — is declarable without a codec that shadows the dialect's
  body. The key is the path the codec would have sent, so a path the map does not name,
  and a request shape the map does not name (Gemini's streaming path), go out unchanged;
  the base URL's own prefix still comes first, and the Responses WebSocket handshake is
  not affected.

## 0.6.0 - 2026-12-03

### Added

- `LlmCall.stream/3` takes `transport:`: `:sse` (the default, unchanged) or
  `{:websocket, connection}`, which runs the call over a
  `LlmCall.Dialect.OpenAI.Responses.Connection` and returns that lane's stream. The events
  are the same `%StreamEvent{}` sequence and a failure carries the same `%LlmCall.Error{}`,
  so a host that branches on a transport setting reduces one shape instead of two. `codec:`,
  `on_event:` and `headers:` are `:validation` errors for the WebSocket transport — the
  connection names its codec, delivers events itself and owns the handshake — and the
  `client` given to `stream/3` must be the connection's, because the connection supplies
  the credential and the codec.
- The embedding family — the third operation family, and the second written as a
  separate IR rather than a field on `Request`: `LlmCall.Embedding.Request` (`model`,
  `input`, `purpose`, `dimensions`, `provider_options`, `params`),
  `LlmCall.Embedding.Vector` (`values`, `index`), `LlmCall.Embedding.Response`
  (`embeddings`, `model`, `usage`, `raw`), `LlmCall.Embedding.Capabilities`
  (`purpose`, `dimensions`, `batch`, `max_batch`) and the `LlmCall.Embedding.Codec`
  behaviour, whose `encode_embedding/2` and `decode_embedding/2` are family-unique so
  a chat codec cannot pass the embedding guard. `input` is one non-empty string or a
  batch of them; the shared adapter pipeline refuses `input: []`, `input: ""`, a list
  holding `""`, a batch the codec cannot carry (Bedrock's `InvokeModel` takes `["one"]`
  and refuses two or more), a list over the codec's `max_batch`, a `purpose:` the wire
  has no field for, and a `dimensions:` that is not a positive integer or that the
  codec cannot express.
- `LlmCall.embed/3`, which requires `codec:` the way `generate/3` does — an embedding
  call with none reports `an embedding call requires codec: (for example codec:
  :embeddings)` — and the transport-free tier alongside it: `encode_embedding/3`,
  `decode_embedding/3`, `validate_embedding/3` and `embedding_capabilities/3`, each
  gated on its own argument shape, so a value from another family is a `:validation`
  error rather than a crash. `Response.embeddings` is ordered by `Vector.index`, so it
  lines up with the request's `input`.
- Three vendored embedding codecs, held to `LlmCall.Embedding.Conformance` in this
  repository's suite: `LlmCall.Embedding.Dialect.OpenAI.Embeddings`
  (`:openai_embeddings`, `POST /v1/embeddings`),
  `LlmCall.Embedding.Dialect.Gemini.BatchEmbedContents` (`:gemini_embeddings`,
  `POST /v1beta/models/{model}:batchEmbedContents`, the only one that maps `purpose:`
  to a task type) and `LlmCall.Embedding.Dialect.Bedrock.InvokeModel`
  (`:bedrock_embeddings`, Titan's `InvokeModel`, one input per call). They are
  vendored like the media adapters: the IR is stable, the adapters track the provider.
- `[:llm_call, :request, ...]` events report `operation: :embed`, with `input_tokens`
  and `total_tokens` as measurements and `outcome` at `:stop`. A codec whose provider
  reports no usage emits `:stop` with `:ok` and no token measurements, so a sum over
  `input_tokens` counts only the calls that reported it.
- `LlmCall.Dialect.Helpers.decode_bedrock_error/3` and
  `LlmCall.Dialect.Helpers.encode_model/1` are public adapter-authoring surface.
  Bedrock answers `{"message": …}` and names the error class in a response header a
  codec never sees; a Bedrock model id is one percent-encoded path segment, because
  IDs carry `:` and an inference-profile ARN carries `/` as well. Both facts were
  private to the Bedrock codecs, and a second Bedrock codec needs them.

### Changed

- `complete/3`, `generate/3` and `embed/3` dispatch through one pipeline in
  `LlmCall`; behaviour, adapter macro and conformance module stay per-family. No
  public API change.

### Fixed

- `LlmCall.StreamAssembler` applies `max_argument_bytes` to arguments carried by a
  `:tool_call_stop` event. The bound covered fragments accumulated across events, but a
  provider that put the whole argument string on the stop event bypassed it, so the call
  kept a string of any size and reported no `{:too_large, bytes}`.
- `LlmCall.Dialect.OpenAI.Responses.Connection.start_link/1` refuses a client whose
  declaration has no Responses codec, with `{:error, :responses_codec_required}` and before
  the handshake. `create_lane/4` encodes with `Responses` regardless, so such a client used
  to be sent as a wire its provider never offered.

## 0.5.0 - 2026-11-30

### Breaking changes

- `:message_start` carries a `%LlmCall.StreamDelta.MessageStart{id, model}` where it used to
  carry a `nil` delta. The event is emitted by Anthropic and OpenAI Responses, which fill both
  fields from what the provider announced; Bedrock Converse emits it with both `nil`, because
  its request id travels in an HTTP header. OpenAI Chat and Gemini emit no `:message_start` at
  all, so they are unaffected. A consumer that matched `nil` on this delta has to match the
  struct; one that ignored the delta needs no change.
- An out-of-tree codec that still emits `:message_start` with a `nil` delta now fails
  `LlmCall.Codec.Conformance` — the delta-carrying category is what enforces the shape. Emit
  `%LlmCall.StreamDelta.MessageStart{}` instead, with `nil` fields for identity the protocol
  cannot know; conformance also checks that `id` and `model` are strings or `nil`, as `@type`
  says.

### Added

- `%LlmCall.Content.Raw{}` is accepted in `system:` on the codecs whose protocol has a block
  shape for it — Anthropic and Gemini — which is what makes a prompt-cache breakpoint
  reachable on the stable prefix. Anthropic's cache is opt-in: `cache_control` has to sit on
  a block, and the system prompt is where the prefix ends. OpenAI Chat, OpenAI Responses and
  Bedrock Converse refuse the raw part in this field the same way they already refuse it in a
  message, and the error names the field instead of the encoder crashing.

### Fixed

- The README's `config :llm_call, :pools` examples used keys the code rejects: a `:default`
  entry, and origin strings such as `"https://api.deepseek.com"`. Only `LlmCall.Finch.HTTP1`
  and `LlmCall.Finch.HTTP2` are accepted, so following those three examples failed at boot.
  They now show a shape that starts, and per-origin tuning is attributed to a provider's
  `pool:`, which is the mechanism that actually does it.

## 0.4.0 - 2026-11-29

### Breaking changes

- **Two pools, chosen by scheme.** `LlmCall.Finch.HTTP2` (`count: 1`, keep-alive PING)
  serves `https://`; `LlmCall.Finch.HTTP1` (`size: 50`) serves `http://`. That is what
  curl does, and it makes `http://localhost:11434` work with no configuration while
  `https://api.openai.com` gets a multiplexing connection. `LlmCall.Finch` — one
  HTTP/1 pool — is gone.
- A provider may choose with `pool: :http1 | :http2 | <Finch pool options>`. The
  declared options are the base and any Finch key overrides it. `http_opts:
  [name: MyPool]` still wins, so a host that supervises its own pool keeps it.
- `config :llm_call, :pools` now keys on the pool name — `LlmCall.Finch.HTTP1` or
  `LlmCall.Finch.HTTP2` — and merges onto the library's shape instead of replacing it.
  A key that names neither is an error, because it would start a pool nobody calls.

### Added

- `config :llm_call, :pools` sizes the default Finch pool. The map is handed to
  `Finch.start_link/1` unchanged, so `:size`, `:count`, `:protocols`, `:conn_opts`
  and per-origin keys all work, and it is read at boot so `config/runtime.exs` can
  set it. Unset, the pool is HTTP/2 as described under breaking changes; how much
  capacity a deployment needs is still not something this library guesses.
- `LlmCall.Application.h2_pool_opts/0`, `h1_pool_opts/0`, `pool_opts_for/1`,
  `pool_name_for/1` and `resolved_pool_opts/1` expose the two shapes this library
  considers right for its traffic and how a configuration resolves, so a host can
  inspect them instead of copying numbers.
- `LlmCall.Protocol.downgrade/2` registers an HTTP/1 pool for one origin at runtime.
  A TLS host that turns out to speak HTTP/1 only cannot be detected without a failed
  request — Finch reports `:pool_not_available` after `:pool_timeout` — so the
  correction is explicit, once per origin, and not a library-side retry.

### Changed

- Two providers whose `pool:` declarations disagree on one origin are now reported reliably.
  The record of what configured an origin is kept in `LlmCall.PoolRegistry`, which decides
  from the pool that is actually running rather than from what was asked for; the same
  module is what `LlmCall.Protocol.downgrade/2` updates after it replaces a pool.

### Fixed

- `LlmCall.Protocol.downgrade/2` now actually changes an origin's protocol. It called
  `Finch.start_pool/3`, which returns `:ok` without touching an origin that already has a
  pool — so on the one case it exists for, a `https://` host that turned out to speak only
  HTTP/1.1, it did nothing. It now stops the existing pool and waits for the removal before
  registering the HTTP/1 one.
- `LlmCall.Protocol.downgrade/2` leaves an origin that is already on HTTP/1 running instead
  of stopping and restarting it. It used to interrupt every request in flight on that origin
  on every call, so a caller correcting on each failed request kept killing a healthy pool.
  Passing options always replaces the pool, since a pool's configuration cannot be read back
  from Finch to compare.
- `LlmCall.Protocol.downgrade/2` documents that it interrupts requests in flight, which it
  always did: stopping a pool terminates its connections, and an open request fails with
  `:connection_process_went_down`.
- `LlmCall.Protocol.downgrade/2` returns `{:error, {:unknown_origin, origin}}` for an origin
  that is not an http(s) URL, instead of raising `ArgumentError` out of a function the
  `@spec` says returns a value.
- `LlmCall.Provider` reports a `pool:` disagreement between two providers on one origin even
  when both build a client at the same time. The snapshot was read and then written, so both
  saw the origin as unregistered and neither logged the warning that says one provider's
  options are not in effect; the claim is now a single `:ets.insert_new/2`.
- A provider's `pool:` options are registered again when the origin's pool is gone. The
  snapshot table records what was asked for and it outlives the pool, so after a supervisor
  restart, a crash of the origin's pool, or a `LlmCall.Protocol.downgrade/2`, building a new
  client found a snapshot for a pool that no longer existed, skipped
  `Finch.start_pool/3`, and left the origin with no pool at all — the opposite of what the
  documentation said rebuilding a client would do. The snapshot is now checked against the
  instance and replaced when stale. Clearing it is conditional on the value still being the
  one this process read, so a concurrent rebuild's fresh record is not erased.
- `LlmCall.Protocol.downgrade/2` drops the declaration recorded for the origin it corrects.
  The record describes what a provider asked Finch for, and the correction replaces the pool
  on purpose, so leaving it made the table describe options that were not in force.
- The conflict warning says the declaration "did not configure" the pool instead of naming
  the first declaration as the cause. It was wrong after a `downgrade/2`, which is the pool's
  last writer, and the message cannot know which case it is in.
- A provider's `pool:` is reported when the origin already has a pool this library did not
  record — a host supervising its own, or one `LlmCall.Protocol.downgrade/2` corrected. It
  used to be dropped in silence, so the declaration simply did not happen and nothing said so.
  That path is reached on every `client/1` call, so it is reported once per origin rather than
  once per request; a recorded disagreement still warns every time, because it is a
  declaration mistake rather than a runtime condition.
- A declaration is checked against the origin before its options are claimed. Without that,
  `LlmCall.Protocol.downgrade/2` forgetting the record (above) reopened the window it was meant to
  close: the next client build claimed the absent record, `Finch.start_pool/3` was a no-op
  because the pool was already there, and the table recorded options that never applied.
- Two docs said the second provider on an origin replaces the first. `Finch.start_pool/3`
  leaves an existing entry alone, so the first declaration is the one in force — which is what
  the warning says, and what a measured pool showed.
- `LlmCall.Protocol.origin_of/1` raises `ArgumentError` for a `base_url` that has no scheme
  or host, instead of returning an empty string its `@spec` does not allow.
- An exhausted HTTP/1 connection pool is `reason: :pool_timeout` and
  `retryable?: true`, not `:exception` and not retryable. Finch reraise/2s its
  checkout timeout, so the request never reached the provider and a new attempt —
  or a larger pool — fixes it; reporting it as an opaque exception told callers the
  opposite. The message now says the pool is saturated and names the knobs. A test
  drives a real checkout timeout, so an upstream rewording fails instead of
  silently reclassifying overload.
- Finch's HTTP/2 connection reasons (`:disconnected`, `:connection_closed`,
  `:pool_not_available`, `:connection_process_went_down`, `:could_not_connect`,
  `:connection_dead`, `:connection_not_ready`) are `retryable?: true`. They were
  classified permanent, so a dropped or not-yet-established HTTP/2 connection read
  as a failure a new attempt could not fix — the opposite of what Finch documents.
- `%LlmCall.Error{}.reason` is `atom() | tuple() | nil` as documented. A string or
  struct reason had started passing through unchanged, which a caller matching on
  the documented reasons would silently miss.

## 0.3.0 - 2026-11-27

### Breaking changes

- `Capabilities.image_input` and `file_input` are `%LlmCall.Capabilities.Input{}`
  records instead of booleans, one flag per source kind (`inline`, `url`, `uri`,
  `file`). A boolean could not say "bytes yes, URL no", which is what Anthropic and
  Gemini accept for some parts. `%Input{}` accepts nothing, which is what `false`
  meant, and `Input.accepts?/2` answers the question for a concrete part.
- Gemini no longer accepts a URL or a bare-string media source. `fileData.fileUri`
  takes a `gs://` object or a Files API URI, so an `https://` URL was a request the
  service answers with a 400. Use `{:uri, "gs://…"}`, or `{:base64, data}` to send the
  bytes.

### Added

- `auth: {:sigv4, service: ..., region: ...}` signs every request with AWS Signature
  Version 4. `credentials:` takes a map or a 0-arity function — read once per request,
  nothing cached — and `region:` overrides the declared region per client. The
  canonical request follows what an AWS SDK produces for the path, the query and the
  header set, and no runtime dependency is added.
- `LlmCall.Dialect.Bedrock.Converse` encodes and decodes Bedrock's `Converse` API:
  text, tool use, images and documents inline or from S3, on `/converse` and on
  `/converse-stream` alike. A streamed call maps `contentBlock*` and `messageStop` onto
  the IR stream events; because Bedrock sends usage *after* `messageStop`, the
  `:message_stop` terminator is flushed when the body ends, and a stream that never
  reaches `messageStop` is an `:invalid_response` rather than a quietly truncated one.
  A frame that reports a stream failure is a provider error, not an event.
- `provider_options.bedrock` is merged into the top level of the Converse request, the
  rule the other codecs follow, so `guardrailConfig` and Bedrock's other top-level
  fields are reachable. The canonical envelope keys are reserved and a collision is a
  `:validation` error. `additionalModelRequestFields` is written nested, as it appears
  on the wire.
- `LlmCall.EventStream` decodes `application/vnd.amazon.eventstream`: length-prefixed
  frames, typed headers, CRC-32 over both the prelude and the message, and a truncation
  check at end of body.
- Framing is a codec decision: the optional `stream_framing/0` callback on
  `LlmCall.Codec` (`LlmCall.SSE` by default) and the `LlmCall.Framing` behaviour drive
  `LlmCall.Stream`, which no longer knows what a body chunk is. The four SSE codecs are
  untouched; a protocol framed as event stream declares `LlmCall.EventStream`.
- `{:uri, uri}` is a canonical content source for a location only the provider can
  resolve (`s3://` for Converse), as distinct from `{:url, _}`, which the provider
  fetches over HTTP. `LlmCall.Capabilities.Input` has the matching `uri` kind.
- `LlmCall.Codec.Conformance` derives its sample part from the declared sources instead
  of always sending a URL image, so an adapter that declares a kind it rejects now
  fails the suite.
- Telemetry: `[:llm_call, :request, ...]` and `[:llm_call, :stream, ...]` events carry
  the operation, provider, codec and model; `:stop` adds the outcome, the status, and
  the token counts as measurements, and a stream reports `:first_event` (first event)
  and `:first_text` (first visible token) separately. No handler is attached, so the
  cost is zero until a host subscribes. See `LlmCall.Telemetry`.

### Fixed

- Anthropic's document validation accepts exactly the sources it can encode. It used to
  accept any source and then raise on the way out for one it had no encoder for.

## 0.2.0 - 2026-11-24

### Breaking changes

- A stream that ends without its protocol terminator is now an error. OpenAI Chat
  and OpenAI Responses used to synthesize a `:message_stop`, and Anthropic ended
  silently, so a body cut short by a proxy limit or a provider bug looked like a
  completed stream. `finish_stream/2` on those three codecs returns
  `{:error, %LlmCall.Error{kind: :invalid_response}}`, which `LlmCall.Stream`
  raises as `LlmCall.HTTP.Error`. Gemini keeps flushing, because its protocol has
  no terminator.
- Header values must be printable ASCII with no leading or trailing whitespace.
  Values outside that used to reach Mint, which rejects them with a message that
  embedded the value — including an `api_key`.
- `:pool_strategy` validates against Finch's own contract: `nil`, a module
  exporting `select/2`, `{module, state}`, a 1-arity function, or
  `{2-arity function, state}`. It previously accepted `:random`, `:ordered` and
  integers, none of which Finch dispatches on, so every accepted value raised
  inside Finch.

### Added

- `Request.tools` accepts a [`tool_call`](https://hex.pm/packages/tool_call)
  module, or `{module, opts}` with `strict: boolean()`. A module contributes one
  `%LlmCall.ToolSpec{}` per declared tool, in declaration order; a
  `%LlmCall.ToolSpec{}` entry still passes through unchanged, and the three forms
  mix freely in one list. `strict: true` asks for OpenAI's strict schema, while
  `strict: false` is treated as absent rather than sent as a flag; a codec with
  no per-tool flag rejects `true`.
- `LlmCall.Tools.expand/2` turns tool entries into specs for a codec, and
  `LlmCall.Tools.normalize_request/2` applies it to a whole request. Every entry
  point that forwards a request to a codec normalizes first: `complete/3`,
  `stream/3`, `encode/3`, `validate_request/3`, `init_stream/3`, and
  `Responses.Connection.create/3`. `capabilities/3` reads no tools.
  `LlmCall.Codec.Conformance` calls the codec callbacks directly, so a request
  handed to one of its assertions must already carry `%LlmCall.ToolSpec{}`
  entries.
- `LlmCall.StreamAssembler.new/1` takes `max_argument_bytes`, 8 MiB by default.
  Fragments accumulate across events, which the SSE frame cap cannot bound; past
  the cap a call finalises with `{:too_large, bytes}`, a new variant of
  `LlmCall.ToolCall.arguments_error`, and `raw_arguments` keeps the prefix that
  fit.
- New dependency `tool_call ~> 0.4`, which has no runtime dependencies of its own.

### Changed

- The tool schema projection is chosen from `codec.info().protocol`:
  `:openai_chat` and `:openai_responses` take the schema `ToolCall.emit/3`
  renders for OpenAI, `:gemini_generate_content` the one it renders for Gemini,
  and any other protocol the neutral schema `ToolCall.describe/2` returns. Gemini
  therefore no longer needs a manual `to_gemini/2` step.
- `LlmCall.HTTP.request/2` and `stream/4` no longer let a transport failure escape.
  A Finch exception or exit is reported as `reason: :exception`, and a failure that
  never produced a response is classified by its reason: the connection-level
  causes a new attempt can fix are `retryable?: true`, where every one of them used
  to be `false`.
- Tool-argument fragments are kept as iodata and joined once instead of appended
  per fragment, which was quadratic for large arguments.
- `ToolResult.is_error` is dropped on OpenAI Chat and Responses, and a tool call
  whose arguments did not decode is sent as `%{}` on Anthropic and Gemini. Those
  protocols have no field for either, so put the failure in the content text and
  expect to repair a bad arguments fragment without the model seeing it.

### Fixed

- A malformed tool entry, a module that does not `use ToolCall`, and a schema the
  selected protocol cannot render are `:validation` errors from
  `Tools.expand/2`, naming the codec that refused, rather than raises.
- `poll/3` returns a typed validation error when an operation's `next` is neither
  `nil` nor an `%EncodedRequest{}`, instead of raising `CaseClauseError`.
- Gemini streaming no longer reports `stop_reason: :tool_calls` when no call was
  emitted, an unmappable part arrives as `StreamDelta.Raw` instead of nothing, and
  a thought part carrying only a signature arrives as `StreamDelta.Thinking`.
- The OpenAI Responses codec rejects a text, reasoning or tool-argument delta whose
  payload is not a string, rather than emitting a delta that breaks the documented
  fold.
- The Anthropic codec refuses image and document blocks in an assistant turn, and
  applies the non-empty text rule to text blocks nested in a `tool_result`.
- A non-2xx response body is capped at 64 KiB, and the error says the body was
  truncated rather than reporting invalid JSON. A status and `Retry-After` captured
  before the body failed are kept instead of being discarded with the accumulator.
- An error message copied from a provider is required to be a string, so a gateway
  that answers `{"error": {"message": {…}}}` cannot break `%LlmCall.Error{}`.
- Gemini's Imagen codec reports an empty `predictions` array as a `:provider` error
  — everything was filtered — instead of `:invalid_response`.
- A failed MiniMax or Seedance job keeps the codec's own `retryable?` verdict, and
  Seedance normalizes a numeric submit id instead of refusing it.

### Security

- `inspect` on `%LlmCall.Client{}`, `%LlmCall.HTTP.Request{}` and `%LlmCall.Stream{}`
  leaves out the parts that carry the resolved credential, so logging one no longer
  prints the key.

### Compatibility

- The supported floor moves from OTP 27 to 27.1, which `tool_call` requires for
  `json:format/1`.

## 0.1.1 - 2026-11-23

### Breaking changes

- `Helpers.validate_params/3` is removed. It validated the key names of `params`
  but not their values, so `temperature: "hot"` and `max_tokens: -5` passed, and
  its shorter name made it the obvious choice over the spec-driven validator for
  an out-of-tree adapter. Use `Helpers.validate_params_with_spec/4` with a
  `@param_spec`; `Helpers.validate_param_keys/3` and
  `Helpers.validate_param_values/4` remain as the two halves it composes.

### Added

- `LlmCall.SSE` keeps the server's `retry:` hint on the state as `retry_ms`
  instead of dropping it, so a caller that owns reconnection policy can read it.
  The library still never reconnects a stream on its own.

### Changed

- Gemini tool `parameters` and `responseSchema` now reject schemas its OpenAPI
  subset cannot express: a lowercase `type`, `additionalProperties`,
  `$ref`/`$defs`, `prefixItems`, `oneOf` or `const` is a `:validation` error
  instead of a provider request. `ToolSpec.parameters` is documented as
  already-projected wire data.

- `Error.retryable?` is now the union of the codec's verdict and the HTTP status
  (`LlmCall.Error.retryable_status?/1`: `408`, `425`, `429`, `500`, `502`, `503`,
  `504`). Before, a `429` whose body named a code the codec did not list reported
  `retryable?: false`, while the same `429` with an unparseable body reported
  `true` — better evidence gave the worse answer, and a provider that introduced a
  new rate-limit code silently stopped retries.
- `LlmCall.Codec.Conformance.assert_capability_consistency/3` no longer reports a
  reasoning budget as rejected by a codec that correctly requires it to be below
  `params.max_tokens`. The sample now tracks the request, so the suite can be run
  against Anthropic, which it previously could not.
- A `params` value is now validated against the protocol, not only its key: a
  `temperature` outside the documented range, a non-numeric `top_p`, a
  `max_tokens` below 1, a `seed` that is not an integer, or a `stop` that is
  empty, over the limit, or not a string, is a `:validation` error instead of a
  value sent to the provider. The bounds differ per protocol (`temperature` is
  `0..2` on OpenAI and Gemini, `0..1` on Anthropic) and are recorded in
  `docs/design.md` §8.11.
- A content part now validates its payload. A `{:base64, data}` source must be
  base64, padding optional; a `media_type` must be a `type/subtype` such as
  `image/png` rather than free text. Both were previously sent verbatim.

### Fixed

- A tool call the decoder could not parse could not be replayed. The decoder keeps
  the malformed `raw_arguments` and sets `arguments_error`, but every codec's
  validator demanded a decodable object, so an assistant turn carrying that call
  was rejected. A model does not always generate valid JSON, and the repair is to
  send that turn back with a tool result saying so — the round trip is now open,
  while a hand-written fragment with no `arguments_error` is still rejected.
- The Anthropic codec accepted an empty or whitespace-only text block, and a
  whitespace-only `system` prompt, all of which the Messages API rejects
  (`messages: text content blocks must be non-empty`, `... must contain
  non-whitespace text`). A response can carry an empty text block, so replaying
  that history produced a request the provider refuses; it is now a `:validation`
  error. OpenAI and Gemini accept the same shape, so the rule stays in this codec.
- `tool_choice` was not cross-referenced against `tools`, so `{:tool, "typo"}`
  produced a request naming a tool the request never declares. OpenAI and
  Anthropic reject that with a 400 (Anthropic: "tool_choice not in tools"), and
  Gemini requires `allowedFunctionNames` to match a `FunctionDeclaration.name`.
  It is now a `:validation` error naming the undeclared tool; a builtin tool's
  `name` counts as declared. Gemini's `{:allowed, []}` is rejected as well, since
  `mode: ANY` derived from it would require a call while allowing none.
- The default WebSocket transport raised `FunctionClauseError` for a URL that is
  not a string, because `URI.parse/1` only accepts a binary. The `LlmCall.WS`
  behaviour promises `{:ok, conn()} | {:error, error()}`, so a non-string URL is
  now `{:error, {:invalid_url, url}}` like any other unusable URL.
- The Gemini codec accepted `allOf` and `not` in tool `parameters` and in
  `responseSchema`, though its OpenAPI subset cannot express either; both are now
  `:validation` errors like `oneOf` and `const`.
- Two tool specs sharing a `name` are now a `:validation` error. The second entry
  was unreachable, and a provider either rejects the request or picks one.
- A provider error whose body is not JSON (a gateway's HTML or plain text) now
  keeps an excerpt in `Error.message` instead of reporting only
  "unrecognized error payload". `Error.raw` still carries maps only, so a
  non-map body is visible in the message rather than in `raw`.
- A function tool name is now checked against the target protocol's published
  class: 64 characters of `[a-zA-Z0-9_-]` on OpenAI Chat, 128 on Anthropic, and
  `[a-zA-Z_][a-zA-Z0-9_.:-]*` up to 128 on Gemini. OpenAI Responses publishes no
  constraint and is left unchecked. A name outside the class was previously sent
  and rejected by the provider.
- `LlmCall.Application.default_children/1` raised an opaque `ArgumentError` for a
  pool name that is not an atom; it now says the name must be an atom.
- `LlmCall.HTTP.build_url/3` no longer renders a trailing `?` when the query is an
  empty string.
- An SSE stream whose pending event grew without bound now raises
  `LlmCall.SSE.Error` at 1 MiB instead of consuming memory until the process dies.
  `LlmCall.Stream` reports it as an `:invalid_response` `LlmCall.HTTP.Error`.
- A non-`2xx` whose body is not the provider's error envelope (a gateway's HTML,
  an empty body) reported `retryable?: false` whatever the status was, so a real
  `429` or `503` answered by a CDN told the caller not to retry. The hint is now
  derived from the status in that case — `408`, `425`, `429`, `500`, `502`, `503`
  and `504` are retryable. When the body does decode, the codec's own verdict
  still stands.
- Every dispatch and top-level call raised `FunctionClauseError` for an argument
  that was not the expected struct, though each `@spec` promises
  `{:ok, _} | {:error, %LlmCall.Error{}}`. `encode/3`, `validate_request/3`,
  `capabilities/3`, `init_stream/3`, `decode_stream_event/4`, `finish_stream/3`,
  `encode_media/3`, `validate_media/3`, `media_capabilities/3`, `complete/3`,
  `stream/3`, `generate/3`, `poll/3`, `execute/2` and `fetch/2` now return a
  `:validation` error naming the expected type. A top-level call names whichever
  of its two struct arguments did not match.
- A stream whose payload is not JSON dropped both the payload and the decoder's
  reason, leaving only "stream payload is not JSON". A truncated frame, a gateway's
  plain-text body and a malformed chunk all read the same, and the stream could not
  be diagnosed from the error. The message now quotes the payload and carries the
  decoder's reason. The same applies to a request or response body that fails to
  encode or decode on the non-streaming path.
- The Anthropic codec put a `tool_result` block wherever the caller placed it,
  including after text, which the Messages API rejects: results must come first in
  the message that answers a call. That ordering is now a `:validation` error.
- A `%LlmCall.ToolResult{}` that answers no tool call in the immediately preceding
  message is now a `:validation` error naming the id and index, instead of a
  request both OpenAI and Anthropic reject with a 400. A history with an
  unanswered tool call is still accepted, because a truncated turn is the
  caller's decision.
- `Capabilities.prompt_cache` and `Capabilities.stateful` claimed a request
  capability they never had: the canonical IR has no field to place a cache
  breakpoint or continue a response. They are now documented as reporting
  capabilities — cache accounting in `Usage`, server-side continuation through
  `provider_options` — which is what `true` always meant.

## 0.1.0 - 2026-11-20

### Added

- One-call client: `LlmCall.complete/3`, `stream/3`, `generate/3`, `poll/3`,
  `execute/2`, `fetch/2`, with `LlmCall.Provider` (`use LlmCall.Provider`) and
  `%LlmCall.Client{}`. HTTP is Finch; JSON is the `LlmCall.JSON` facade over
  Elixir's built-in `JSON`, selected at compile time with `json_library:`;
  Torque, Jason and Poison work directly. Calls accept `headers:` merged after the client
  headers and before the codec's protocol headers.
- A provider-level `query:` (or a `query:` client option) adds URL parameters to
  every request, for vendors that key on one — MiniMax's `GroupId`, Azure
  OpenAI's `api-version`. A codec's own parameter wins on the same key, and the
  Responses WebSocket handshake inherits the same parameters.
- `LlmCall.Error.retry_after_ms` carries the parsed `Retry-After` hint; retry
  policy stays outside the core. `LlmCall.Error.reason` carries the structured
  transport reason (`:econnrefused`, `:timeout`, `:unknown_pool`, ...), so callers
  match on it instead of parsing the message.
- `LlmCall.HTTP.build_url/3` joins a base URL, a request path and an encoded query
  on the `URI` struct, keeping the base path. The client and the Responses
  WebSocket handshake both use it, so a caller that owns a transport joins its
  URLs the way the library does.
- `LlmCall.Codec.Conformance.assert_replays/3` pins which decoded content parts a
  codec accepts back in an assistant message, the contract an agent loop depends
  on; `docs/design.md` §8.3 carries the replay table.
- `config :llm_call, capture_raw: ...` sets the compile-time capture default,
  symmetric with `json_library:`; `LlmCall.Config.new(capture_raw: ...)` still
  overrides it per client.
- Codecs validate the types of known native `provider_options` keys
  (`access_programs`, `logprobs`, `metadata`, `safetySettings`, ...); unknown
  native keys still pass through.
- WebSocket transport: the `LlmCall.WS` behaviour and `LlmCall.WS.Mint`, with
  the upgrade, text/binary frames, ping handling and peer close. Mint's HTTP
  proxy options are forwarded (`ws://` forward proxy, `wss://` CONNECT).
- Responses WebSocket connection: one socket multiplexed by `stream_id`,
  `Connection.response_id/2` for `previous_response_id`,
  `response.create`/`response.steer`/`response.cancel`, per-lane event decoding,
  and reconnect before the 60-minute limit. Reconnect failures keep the connection
  process alive with exponential backoff; while disconnected, creates return a
  `:transport` error. In-flight responses are reported as interrupted, not
  silently resumed. No realtime audio session.
- Streaming in the library: `LlmCall.SSE` framing, `LlmCall.Stream` as a lazy
  `Enumerable`, `stream/3`'s `on_event:` observer, and `LlmCall.HTTP.Error` for
  mid-stream failures.
- Provider-hosted tools: `ToolSpec{kind: :builtin}` forwarded verbatim and
  `Capabilities.builtin_tools`.
- Canonical wire IR: `Request`, `Message`, `Content`, `ToolSpec`, `ToolCall`,
  `ToolResult`, `Reasoning`, `Response`, `Usage`, `Error`, `Capabilities`,
  `Config`, `EncodedRequest`.
- `LlmCall.Codec` behaviour and the public dispatch API, with typed errors for
  every unsupported field.
- Reference adapters: OpenAI Chat Completions, OpenAI Responses, Anthropic
  Messages, Gemini GenerateContent.
- Adapter authoring macros: `LlmCall.Dialect.Adapter` injects the behaviour,
  aliases, and `encode_request/2`; `LlmCall.Media.Dialect.Adapter` additionally
  injects the shared media validation pipeline. Shared rules live in
  `LlmCall.Dialect.Helpers`.
- `provider_options` is validated, not just merged: a codec reserves the wire
  keys it derives from canonical fields, rejects a namespace it does not read,
  and refuses a `Config` default that would override an explicit request.
- Streaming primitives (`StreamEvent`, `StreamDelta`, `StreamState`) and the pure
  `StreamAssembler`.
- Media IR: `LlmCall.Media.{Request,Response,Capabilities,Codec}`,
  `LlmCall.Operation`, and the `encode_media/3` … `decode_operation/3` API for
  synchronous and long-running generation.
- Vendored media adapters: OpenAI Images, Gemini Imagen `predict`, Seedance
  (BytePlus ModelArk), MiniMax Hailuo.
- Conformance suites published from `lib/`: `LlmCall.Codec.Conformance` and
  `LlmCall.Media.Conformance`, covering response/error decoding, stream order,
  the streaming signal on an encoded request, tool-call assembly, `capture_raw`,
  and capability↔validation consistency.
- Documentation: `docs/design.md` (canonical spec) and `CONTRIBUTING.md` (adapter
  bar).

### Fixed

- `http_opts: [receive_timeout: ...]` was validated and then dropped: the client
  always forwards the request's own timeout. It is now an `ArgumentError` that
  points at `timeout:`, and any key the client would drop is rejected the same
  way.
- A CRLF split across two body chunks ended an SSE event early, which broke the
  documented newline join for multi-line `data:` fields.
- `ToolCall.arguments_error` carried the raw arguments in one path and a decoder
  message in another. `raw_arguments` is now the only place the payload lives:
  `{:invalid_json, reason}` always carries a message, and a missing decoder is
  `:no_json_decoder`.
- `response.steer` and `response.cancel` carried `stream_id`, which the provider
  does not route them by: a steer carries `previous_response_id` and a cancel
  carries `response_id`. Steering a lane that has not received `response.created`
  is a `:validation` error instead of an untenanted event.
- A Responses connection whose server does not echo `stream_id` (the endpoint does
  for named lanes) no longer accepts a second concurrent lane once an event has
  proven the echo is missing, because that lane's events could not be routed and
  the connection would drop every in-flight response with an opaque
  `unroutable_event`. Back-to-back creates before the first event stay allowed.
- `LlmCall.Config` merged provider-option namespaces one level deep, so a nested
  `default_provider_options` key was dropped as soon as the request set a sibling
  key inside the same object — for six of the eight codecs; Gemini already
  deep-merged. The merge is now recursive for every codec.
- `Error.raw` carried the provider error envelope whatever `capture_raw` said,
  while `Response.raw`, `StreamEvent.raw` and `Operation.raw` honoured it. It now
  follows the same policy, so `:none` keeps no provider payload at all. The
  conformance suites check it for completion and media codecs.
- `LlmCall.Media.Dialect.Gemini.Predict` accepted a non-string
  `params.negative_prompt` and put it on the wire; it is now a `:validation`
  error like its sibling knobs.
- A query string in `base_url` (`https://…/openai?api-version=1`) was glued in
  front of the codec path over HTTP, producing `/openai?api-version=1/v1/…` on the
  wire; the WebSocket handshake already merged it. It is now folded into the
  client's `query` at build time, with an explicit `query:` winning.
- The Anthropic codec emitted server tools as `{"type": …}` alone, but the API
  requires the callable `name` as well (`web_search` next to
  `web_search_20250305`). It is now derived from the type's date suffix and can be
  overridden through `provider_options.anthropic`.
- The Anthropic codec accepted `thinking.budget_tokens` from 1 upward; the API
  requires at least 1024 and less than `max_tokens`, so both bounds are validation
  errors now.
- `Usage.total_tokens` for Anthropic counted only `input_tokens + output_tokens`,
  while the API defines `input_tokens` as the tokens *after* the last cache
  breakpoint: cache creation and cache reads were missing from the total.
- The Anthropic `anthropic-version` header was pinned to `2023-06-01`; it now sends
  the version the provider's own SDK sends, `2026-10-21`. A codec header wins over a
  client header, so the pin was not overridable.
- The OpenAI Chat and Responses codecs rejected `reasoning effort: :xhigh` and
  `:max`, which `ReasoningEffort` accepts, and their `Usage.cache_write_tokens` was
  always `nil` although both usage breakdowns report it
  (`prompt_tokens_details.cache_write_tokens`, `input_tokens_details.cache_write_tokens`).
- The OpenAI Responses codec replayed an assistant turn with `output_text` content
  parts, which are not valid in an input content list: the documented `input` shape
  allows `input_text`, `input_image`, and `input_file`, and an assistant turn is
  either an easy-input message with those parts or the original output item with its
  id. It now emits `input_text`.
- The Gemini codec mapped most `finishReason` values to `:unknown`. The documented
  set now maps as it reads: `CONTINUATION` (a resumable token-limit stop) to
  `:max_tokens`, the content-policy family (safety, recitation, language, blocklist,
  prohibited content, SPII, the image variants, escalation) to `:content_filter`, and
  the failed-generation reasons (`MALFORMED_FUNCTION_CALL`, `UNEXPECTED_TOOL_CALL`,
  `TOO_MANY_TOOL_CALLS`, `MISSING_THOUGHT_SIGNATURE`, `MALFORMED_RESPONSE`,
  `NO_IMAGE`, `IMAGE_OTHER`, `PUP_LIMITED_DISABLED`) to `:error`.
- The OpenAI Images codec sent `response_format: "b64_json"` to `dall-e-*` models.
  That parameter is legacy for the retired DALL·E models and is unsupported by the
  GPT image models, which always return base64; it is now only sent when a caller
  sets it through `provider_options.openai`.
- The Seedance video codec dropped the task's token usage; a finished task reports
  `completion_tokens` and `total_tokens`, which now land on
  `LlmCall.Media.Response.usage`.
