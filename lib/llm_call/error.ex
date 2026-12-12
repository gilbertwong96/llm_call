defmodule LlmCall.Error do
  @moduledoc """
  A codec error.

  `retryable?` is a hint, not a retry policy. It comes from two signals: the
  codec's verdict on the provider's own code or status field, and the HTTP status
  (`retryable_status?/1`). A failure that never produced a response has no codec
  verdict and no status, so it is classified by its `reason` instead: the
  connection-level failures a new attempt can fix (`:timeout`, `:closed`,
  `:econnrefused`, `:econnreset`, `:etimedout`, `:epipe`, `:ehostunreach`,
  `:enetunreach`, `:nxdomain`, a `{:tls_alert, _}`, a re-established WebSocket
  lane, `:pool_timeout`, and Finch's HTTP/2 connection reasons listed under
  `reason`) are retryable; everything else is not. The client takes the union, because a provider that
  introduces a new code — or a proxy that answers with its own body — must not
  turn a `429` into "do not retry". `kind` says where the error came from. A codec
  produces `:validation`, `:invalid_response` or `:provider`, and the client
  produces the same kinds for its own failures — an unencodable body or an
  undeclared codec name is `:validation`, a `2xx` body that is not JSON is
  `:invalid_response`. `:transport` is a failure below the protocol: no response at
  all, a response that never completed, or a non-`2xx` status. `execute/2`,
  `fetch/2` and a non-`2xx` stream therefore report `:transport` for a response the
  provider *did* send, so `status` is set there and the codec still decoded the
  body when it could.

  `retry_after_ms` is the parsed `Retry-After` header, when the transport saw
  one; it is a hint, not a retry policy.

  ## `retryable?` on a stream

  The hint answers "can a new attempt fix the connection". For a stream it says
  nothing about what the caller has already consumed: reducing a stream again issues
  the request again and yields every event from the first one, so a retry after any
  event reached the caller duplicates output, and a `:message_stop` the caller already
  assembled cannot be un-assembled. A retry policy for a stream therefore has to be
  gated on "nothing was yielded yet", which only the caller knows. The library never
  retries, and `retryable?: true` is not permission to.

  `raw` is the provider payload the error was decoded from, and it follows
  `LlmCall.Config.capture_raw` like every other `raw`: it is `nil` unless the
  policy is `:response` or `:all`.

  `code` is the provider's machine-readable code as a string (OpenAI's `code`,
  Anthropic's error type, Google's status such as `"RESOURCE_EXHAUSTED"`,
  MiniMax's numeric code stringified). `status` is the HTTP status, and **only the
  client sets it**: a codec never sees the response status, so it always leaves
  it `nil`.

  `reason` is a structured verdict about why a request failed, and it has two
  producers. The client sets it for a transport failure — the structured counterpart
  of a `:transport` message. A codec sets it for a protocol-level verdict its own
  wire carries that the `code` string does not name, such as a plan failure. Match on
  it instead of the message, and on `kind` beside it: the two producers share one
  namespace, so a `reason` on its own does not say which set it came from. For a
  transport failure the library produces:

    * `{:unknown_pool, name}` — the configured Finch pool is not running;
    * `:disconnected`, `:connection_closed`, `:pool_not_available`,
      `:connection_process_went_down`, `:could_not_connect`, `:connection_dead`,
      `:connection_not_ready` — Finch's HTTP/2 vocabulary for a connection that is
      not usable right now. All are retryable;
    * `:pool_timeout` — an HTTP/1 pool was saturated: every connection was checked
      out for longer than the request's `:pool_timeout`, so the request was never
      sent. Raising the pool's `size`/`count`, or that timeout, is the fix. This is
      the only `:transport` reason that is entirely local to the caller, and it is
      HTTP/1 only — Finch's HTTP/2 pool never reads `:pool_timeout` and reports a
      saturated or unusable connection with its own reasons instead;
    * `:exception` — the HTTP transport raised (for a saturated HTTP/1 pool Finch
      raises instead of returning, but that case is reported as `:pool_timeout`);
    * `:disconnected` — the Responses WebSocket is not connected;
    * `{:interrupted, why}` — an in-flight WebSocket lane was dropped
      (`:reconnected`, `:max_age`, `{:unroutable_event, :stream_id_not_echoed}`,
      or the close reason);
    * `{:connection_exited, why}` — the WebSocket connection process ended;
    * the transport's own reason otherwise (`:econnrefused`, `:timeout`,
      `:closed`, `:nxdomain`, `{:tls_alert, ...}`).

  A codec sets it only for a verdict the canonical `code` cannot carry, and leaves
  it `nil` otherwise. `LlmCall.Dialect.Gemini.Interactions` is the reference for
  that: `{:quota_exhausted, :monthly | :per_30_days | :weekly | :daily}`,
  `:model_not_on_plan`, `:reauthentication_required` and `:plan_unavailable`. Those
  are four failures a caller has to tell apart. Two of them share `429` and the
  provider string `RESOURCE_EXHAUSTED`, so neither `status` nor `code` separates a
  spent monthly allowance from a per-minute limit; the others arrive under `400`,
  `401`, `402` and `403`, where the message alone distinguishes them. A codec still
  leaves `status` alone; the client sets that, and a failure that has a status but
  no codec verdict keeps `reason: nil`. A codec's verdict shares the namespace with
  the transport's, so an adapter must not reuse a transport reason: a caller matching
  `reason` without `kind` would read a provider failure as a connection one. A verdict
  also takes over `retryable?`: the client stops unioning the status in once `reason`
  is set, so a codec that classifies a failure a new attempt could fix has to say so
  in `retryable?` itself.
  """

  @typedoc """
  A structured verdict about the failure, or `nil` when it has none.

  An atom or a tuple, with two producers: the client for a transport reason, and a
  codec for a protocol-level verdict the `code` string cannot carry. The module
  documentation lists the values each produces. `status`, by contrast, is only ever
  set by the client.
  """
  @type reason :: atom() | tuple() | nil

  @type t :: %__MODULE__{
          kind: :validation | :invalid_response | :provider | :transport,
          message: String.t(),
          code: String.t() | nil,
          status: non_neg_integer() | nil,
          reason: reason(),
          retryable?: boolean(),
          retry_after_ms: non_neg_integer() | nil,
          raw: map() | nil
        }

  defstruct kind: nil,
            message: nil,
            code: nil,
            status: nil,
            reason: nil,
            retryable?: false,
            retry_after_ms: nil,
            raw: nil

  @retryable_statuses [408, 425, 429, 500, 502, 503, 504]

  @doc """
  Whether an HTTP status is worth retrying on its own.

  Used two ways: as the whole hint for a `:transport` error that carries no
  provider verdict, and as the second input when a decoded error's status is
  filled in. A provider adding a new rate-limit code must not make a `429` look
  permanent, and the reverse — retrying a `413` — stays out because it is not in
  the list.
  """
  @spec retryable_status?(non_neg_integer() | nil) :: boolean()
  def retryable_status?(status), do: status in @retryable_statuses

  # Reasons a new attempt can plausibly fix. A false negative is the costlier direction
  # here: a caller that retries on the hint would otherwise give up on a read timeout
  # while retrying a `503`, which is the reverse of what the hint is for.
  @transient_reasons [
    :timeout,
    :closed,
    :econnrefused,
    :econnreset,
    :etimedout,
    :epipe,
    :ehostunreach,
    :enetunreach,
    :nxdomain
  ]

  # The reasons Finch's HTTP/2 pool reports when its single connection is not usable. They
  # are a different vocabulary from the `:econn*` atoms Mint returns on HTTP/1, and missing
  # them meant every one was classified permanent — the opposite of what they mean. Finch's
  # own documentation says of `:connection_not_ready` that "callers should retry", and the
  # rest are the same fact: the connection dropped, has not been established yet, or its
  # process restarted. `:read_only` and `:unprocessed` are deliberately absent — the first
  # is a one-way connection and the second a request rejected before it was sent.
  @http2_transient_reasons [
    :disconnected,
    :connection_closed,
    :pool_not_available,
    :connection_process_went_down,
    :could_not_connect,
    :connection_dead,
    :connection_not_ready
  ]

  # Finch answers an exhausted HTTP/1 pool by reraise/2ing a sentence, not by returning a
  # tagged reason, so this text is all that survives into the error. The caller's request
  # was never sent and the provider never saw it: this is local overload, which is the one
  # `:transport` failure a new attempt (or a larger pool) does fix. A test drives a real
  # checkout timeout, so an upstream rewording fails rather than silently turning overload
  # back into "do not retry".
  # The tags of the tuples the client produces for a `:transport` failure. A codec's
  # verdict shares the `reason` namespace with them, so conformance refuses a `:provider`
  # verdict that names one.
  @transport_reason_tags [
    :unknown_pool,
    :exception,
    :tls_alert,
    :interrupted,
    :connection_exited
  ]

  @pool_checkout_sentence "unable to provide a connection within the timeout"

  @doc false
  @spec transport_reason?(term()) :: boolean()
  def transport_reason?(reason) when reason in @transient_reasons, do: true
  def transport_reason?(reason) when reason in @http2_transient_reasons, do: true
  def transport_reason?(:pool_timeout), do: true
  def transport_reason?(:exception), do: true
  def transport_reason?({tag, _value}) when tag in @transport_reason_tags, do: true
  def transport_reason?(_reason), do: false

  @doc false
  @spec from_transport(term()) :: t()
  def from_transport(reason) do
    normalized = transport_reason(reason)

    %__MODULE__{
      kind: :transport,
      message: transport_message(reason),
      reason: normalized,
      retryable?: transient?(normalized)
    }
  end

  defp transient?(reason) when reason in @transient_reasons, do: true
  defp transient?(reason) when reason in @http2_transient_reasons, do: true
  defp transient?(:pool_timeout), do: true
  defp transient?({:tls_alert, _alert}), do: true
  # A dropped lane is re-established by a new request; a lane that could not be routed
  # is a caller error.
  defp transient?({:interrupted, :reconnected}), do: true
  defp transient?({:interrupted, :max_age}), do: true
  defp transient?(_reason), do: false

  # Finch only returns `Finch.error/0` values or the tagged values this module
  # produces, but a transport that grows a new error shape must not crash a call.
  @dialyzer {:nowarn_function, transport_message: 1}
  defp transport_message({:unknown_pool, name}), do: "unknown pool: #{inspect(name)}"

  # The pool's own sentence names Finch and tells the reader to change pool options, and
  # the newline Finch prepends would land mid-message. Say what happened and how to change
  # the bound instead; the raw sentence is still in the unnormalized reason for a bug report.
  defp transport_message({:exception, message}), do: transport_message(message)

  defp transport_message(message) when is_binary(message) do
    if pool_checkout?(message),
      do:
        "transport error: pool checkout timed out, the connection pool is saturated " <>
          "(raise the pool's size or count, or the request's :pool_timeout)",
      else: "transport error: #{message}"
  end

  defp transport_message(%_{} = error) when is_exception(error),
    do: transport_message(Exception.message(error))

  defp transport_message(reason), do: "transport error: #{inspect(reason)}"

  @dialyzer {:nowarn_function, transport_reason: 1}
  defp transport_reason({:unknown_pool, _name} = reason), do: reason
  defp transport_reason({:exception, message}), do: unwrap(message, :exception)
  defp transport_reason(%Finch.HTTPError{reason: reason}), do: reason
  defp transport_reason(%Mint.TransportError{reason: reason}), do: reason
  defp transport_reason(%Finch.TransportError{reason: reason}), do: unwrap(reason, nil)
  defp transport_reason(%Finch.Error{reason: reason}), do: unwrap(reason, nil)
  defp transport_reason(reason), do: unwrap(reason, nil)

  # `@type reason :: atom() | tuple() | nil`, so anything else normalizes to the fallback
  # rather than passing through: a bare binary is a raise's surviving message, and a struct
  # nested inside a transport error is not a reason this library documents. The message
  # still carries the text.
  defp unwrap(message, fallback) when is_binary(message) do
    if pool_checkout?(message), do: :pool_timeout, else: fallback
  end

  defp unwrap(reason, _fallback) when is_atom(reason) or is_tuple(reason), do: reason

  # Anything else — a struct, a map, a number — is not a reason this library documents.
  defp unwrap(_reason, fallback), do: fallback

  defp pool_checkout?(message) when is_binary(message),
    do: String.contains?(message, @pool_checkout_sentence)
end
