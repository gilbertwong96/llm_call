defmodule LlmCall.Dialect.Helpers do
  @moduledoc """
  Validation and encoding primitives shared by dialect adapters.

  This is the public adapter-authoring surface: core's reference adapters and the
  vendored media adapters call it, so a change to the error shape, the
  reserved-key rule, or the `capture_raw` policy lands in one place.
  Reimplementing these in a package would produce adapters that
  `LlmCall.Codec.Conformance` cannot check consistently.

  The composite entry points — `encode_completion/6`, `validate_media_request/8`,
  and `validate_parts/3` — are what most adapters call. The individual checks
  (`validate_model/2`, `validate_modalities/3`, `validate_option_map/4`,
  `validate_tool_call_arguments/3`, ...) are public so a codec with an unusual
  pipeline can compose them instead of copying them; only some of them are used
  by every adapter. Four exist for a codec that reimplements a pipeline step:
  `capture_event/2`, `reserved_key?/2`, `validate_modality/3`, and
  `validate_prompt/2`.

  A codec's own name is injected as `@codec` by the adapter macros; pass it to
  `error/2`, `reject/3`, and `validate_options/3`, so every validation message is
  prefixed with the codec that rejected the request.

  ## Stability

  Because an out-of-tree adapter is meant to call these functions, they are API:
  a change here is a minor-version change, and a removal or a change to an error's
  `kind` is a breaking one. A function documented `@doc false` is internal and may
  change in a patch release; do not call those from a package.
  """

  alias LlmCall.{Config, Content, Error, Message, StreamEvent, ToolCall, ToolResult, ToolSpec}

  @type codec :: atom()

  @doc """
  Builds a `:validation` error prefixed with the codec name.

  The single constructor for validation errors, so a package cannot drift on the
  `kind` or the message shape the conformance suite expects.
  """
  @spec error(codec(), String.t()) :: {:error, Error.t()}
  def error(codec, message) do
    {:error, %Error{kind: :validation, message: "#{codec}: " <> message}}
  end

  @doc """
  Returns the first `{:error, _}` a `fun` produces, or `:ok`.

  Validation is written as a pipeline of checks; this preserves the first failure
  instead of reporting the last.
  """
  @spec first_error([term()], (term() -> :ok | {:error, Error.t()})) ::
          :ok | {:error, Error.t()}
  def first_error(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Puts a key unless the value is `nil`.

  Dialect bodies omit absent fields rather than sending JSON nulls.
  """
  @spec maybe_put(map(), term(), term()) :: map()
  def maybe_put(map, _key, nil), do: map
  def maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc """
  Returns `:ok` for `nil` and a validation error otherwise.

  For canonical fields a protocol has no equivalent for: absent is fine, present
  is refused.
  """
  @spec reject(term(), codec(), String.t()) :: :ok | {:error, Error.t()}
  def reject(nil, _codec, _message), do: :ok
  def reject(_value, codec, message), do: error(codec, message)

  @doc """
  Reports whether a `provider_options` key would replace a canonical field.

  Keys are normalised to strings and downcased, so `%{prompt: "x"}` is caught as
  well as `%{"prompt" => "x"}`.
  """
  @spec reserved_key?(term(), [String.t()]) :: boolean()
  def reserved_key?(key, reserved_keys) when is_binary(key) or is_atom(key) do
    key |> to_string() |> String.downcase() |> then(&(&1 in reserved_keys))
  end

  def reserved_key?(_key, _reserved_keys), do: false

  @doc """
  Checks that a `provider_options` namespace is a map.

  Adapters reject a malformed namespace rather than ignoring it.
  """
  @spec validate_options(term(), codec(), String.t()) :: :ok | {:error, Error.t()}
  def validate_options(options, _codec, _label) when is_map(options), do: :ok
  def validate_options(_options, codec, label), do: error(codec, "#{label} must be a map")

  @doc """
  Builds a `LlmCall.StreamEvent`, applying the `capture_raw` policy.

  `term` is the provider payload the event came from; it is kept only when
  `capture_raw: :all`.
  """
  @spec event(StreamEvent.type(), StreamEvent.index(), StreamEvent.delta(), term(), Config.t()) ::
          StreamEvent.t()
  def event(type, index, delta, term, config) do
    %StreamEvent{type: type, index: index, delta: delta, raw: capture_event(config, term)}
  end

  @doc """
  The provider event to retain on a `StreamEvent`, or `nil`.

  `capture_raw: :all` keeps every chunk; `:none` and `:response` keep none.
  """
  @spec capture_event(Config.t(), term()) :: map() | nil
  def capture_event(%Config{capture_raw: :all}, term) when is_map(term), do: term
  def capture_event(_config, _term), do: nil

  @doc """
  The retry hint: true when the provider code is in the codec's retryable set.

  Adapters keep their own set — providers name their codes differently — but
  share this rule and its `nil` handling, so the hint means the same thing
  everywhere.
  """
  @spec retryable?(term(), [String.t()]) :: boolean()
  def retryable?(code, codes) when is_binary(code), do: code in codes
  def retryable?(_code, _codes), do: false

  @doc """
  Normalizes a provider error envelope.

  `code_keys` names the fields that may carry the provider's machine code, in
  priority order (OpenAI and Seedance use `code` then `type`, Anthropic `type`,
  Google `status`). `retryable_codes` is the codec's own retryable set, and
  `Error.raw` follows `capture_raw`.
  """
  @spec decode_provider_error(term(), Config.t(), codec(), [String.t()], [String.t()]) ::
          Error.t()
  # `message` has to be a string: a gateway that answers `{"error": {"message": {…}}}`
  # would otherwise put a map in `%Error.message`, breaking the field's type and the
  # `Exception.message/1` path that renders it. A non-string falls to the clause below.
  def decode_provider_error(
        %{"error" => %{"message" => message} = error} = payload,
        %Config{} = config,
        _codec,
        code_keys,
        retryable_codes
      )
      when is_binary(message) do
    code = code_keys |> Enum.map(&error[&1]) |> Enum.find(&(not is_nil(&1))) |> code()

    %Error{
      kind: :provider,
      message: message,
      code: code,
      status: nil,
      retryable?: retryable?(code, retryable_codes),
      raw: capture_response(config, payload)
    }
  end

  def decode_provider_error(term, %Config{} = config, codec, _code_keys, _retryable_codes) do
    %Error{
      kind: :invalid_response,
      message: "#{codec}: unrecognized error payload#{payload_excerpt(term)}",
      raw: capture_response(config, term)
    }
  end

  defp payload_excerpt(term), do: LlmCall.Excerpt.of(term)

  @doc """
  Normalizes a Bedrock error body.

  Bedrock answers `{"message": "…"}` and names the error class in the
  `x-amzn-ErrorType` response header, which a codec never sees, so the error carries
  no code: claiming one would report a field the payload does not hold. A body that
  is not Bedrock's message shape falls back to `decode_provider_error/5`, which
  reports an unrecognized payload.
  """
  @spec decode_bedrock_error(term(), Config.t(), codec()) :: Error.t()
  def decode_bedrock_error(%{"message" => message} = payload, %Config{} = config, _codec)
      when is_binary(message) do
    %Error{kind: :provider, message: message, raw: capture_response(config, payload)}
  end

  def decode_bedrock_error(payload, %Config{} = config, codec),
    do: decode_provider_error(payload, config, codec, [], [])

  @doc """
  Encodes a Bedrock model id as one URL path segment.

  Bedrock model ids carry `:`, and an inference-profile ARN carries `/` and `:`
  as well; the endpoint path names the id as a single segment, so every byte
  outside the unreserved set is percent-encoded and the transport signs the
  encoded form verbatim.
  """
  @spec encode_model(LlmCall.model()) :: String.t()
  def encode_model(model), do: URI.encode(model, &URI.char_unreserved?/1)

  @model_id_pattern ~r/\A[A-Za-z0-9._-]+\z/

  @doc """
  Normalizes a provider-supplied stream index.

  A non-negative integer is kept; anything else (a string, a float, a negative
  number) becomes `nil`, so a malformed index cannot violate
  `LlmCall.StreamEvent.index` or crash `LlmCall.StreamAssembler`.
  """
  @spec index(term()) :: non_neg_integer() | nil
  def index(value) when is_integer(value) and value >= 0, do: value
  def index(_value), do: nil

  @doc """
  Normalizes a provider-supplied resource id.

  Providers mix string and numeric ids (MiniMax returns `file_id` as either). A
  non-empty string is kept, an integer is stringified, and anything else becomes
  `nil`, so an `Operation.id` or `Error.code` never violates its declared type.
  """
  @spec id(term()) :: String.t() | nil
  def id(value) when is_binary(value) and value != "", do: value
  def id(value) when is_integer(value), do: Integer.to_string(value)
  def id(_value), do: nil

  @doc """
  Normalizes a provider-supplied token count.

  A non-negative integer is kept; anything else (a stringified count, a float, an
  object) becomes `nil`, so a malformed usage field cannot violate
  `LlmCall.Usage.tokens` or break arithmetic on it.
  """
  @spec token(term()) :: non_neg_integer() | nil
  def token(value) when is_integer(value) and value >= 0, do: value
  def token(_value), do: nil

  @doc """
  Reads a nested map field, or `nil` when any level is missing or not a map.

  `get_in/2` raises when an intermediate value is not an `Access` container; a
  provider can send `"prompt_tokens_details": "10"`, so usage decoding reads
  through this instead.
  """
  @spec nested(term(), [String.t()]) :: term()
  def nested(value, []), do: value

  def nested(value, [key | rest]) when is_map(value), do: nested(value[key], rest)

  def nested(_value, _path), do: nil

  @doc """
  Validates a Gemini-style bare model id.

  The model is interpolated into a request path, so only characters that are
  safe in one path segment are accepted. A `/`, `:`, `?`, `#`, whitespace, or
  percent-encoded separator would build a different endpoint than the caller
  asked for.
  """
  @spec validate_model_id(LlmCall.model() | nil, codec()) :: :ok | {:error, Error.t()}
  def validate_model_id(model, codec) when is_binary(model) and model != "" do
    if Regex.match?(@model_id_pattern, model) do
      :ok
    else
      error(codec, "model must be a bare model id containing only letters, digits, ., _, or -")
    end
  end

  def validate_model_id(_model, codec), do: error(codec, "model is required")

  @doc """
  Decodes a provider's raw argument string into a map, or `nil` when it is not an
  object.

  Providers that hand arguments over as a JSON string (Anthropic, some Gemini
  shapes) share this so a malformed fragment never becomes `%{}`. `json` is the
  module from `LlmCall.Config.json`, threaded so a caller's implementation is
  used here too.
  """
  @spec decode_raw_arguments(String.t() | nil, module()) :: map() | nil
  def decode_raw_arguments(raw, json \\ LlmCall.JSON)

  def decode_raw_arguments(raw, json) when is_binary(raw) do
    case LlmCall.JSON.decode(json, raw) do
      {:ok, %{} = decoded} -> decoded
      _not_a_map -> nil
    end
  end

  def decode_raw_arguments(nil, _json), do: nil

  @doc """
  Builds a `POST` encoded request with no query parameters.
  """
  @spec post(String.t(), [{String.t(), String.t()}], map()) :: LlmCall.EncodedRequest.t()
  def post(path, headers, body) do
    %LlmCall.EncodedRequest{
      method: :post,
      path: path,
      query: %{},
      headers: headers,
      body: body
    }
  end

  @doc """
  Validates that a model id is a non-empty string.
  """
  @spec validate_model(LlmCall.model() | nil, codec()) :: :ok | {:error, Error.t()}
  def validate_model(model, _codec) when is_binary(model) and model != "", do: :ok
  def validate_model(_model, codec), do: error(codec, "model is required")

  @doc """
  Validates canonical messages: a non-empty list of user/assistant turns, each
  with a non-empty content list.
  """
  @spec validate_messages([Message.t()], codec()) :: :ok | {:error, Error.t()}
  def validate_messages([], codec), do: error(codec, "at least one message is required")

  def validate_messages(messages, codec) when is_list(messages) do
    with :ok <-
           first_error(messages, fn
             %Message{role: role, content: []} when role in [:user, :assistant] ->
               error(codec, "message requires at least one content part")

             %Message{role: role, content: content}
             when role in [:user, :assistant] and is_list(content) ->
               :ok

             %Message{role: role} when role in [:user, :assistant] ->
               error(codec, "message content must be a list")

             %Message{} ->
               error(codec, "message role must be :user or :assistant")

             _other ->
               error(codec, "messages must be LlmCall.Message structs")
           end) do
      validate_tool_result_pairing(messages, codec)
    end
  end

  def validate_messages(_messages, codec), do: error(codec, "messages must be a list")

  @doc """
  Validates that every tool result answers a tool call in the preceding turn.

  A `%LlmCall.ToolResult{}` is a reply to a `%LlmCall.ToolCall{}` the model made,
  and both OpenAI and Anthropic reject a history where the link is missing:
  OpenAI with "messages with role 'tool' must be a response to a preceding message
  with 'tool_calls'", Anthropic with "unexpected `tool_use_id` found in
  `tool_result` blocks". The history is what a caller repairs, so the error names
  the offending state instead of forwarding a provider message.

  The rule is the one both protocols enforce: a result belongs to a call in the
  immediately preceding message. A call with no result at all is left alone,
  because a truncated turn is the caller's decision and only the protocol can say
  whether it is recoverable.
  """
  @spec validate_tool_result_pairing([Message.t()], codec()) :: :ok | {:error, Error.t()}
  def validate_tool_result_pairing(messages, codec) when is_list(messages) do
    messages
    |> Enum.with_index()
    |> first_error(fn {%Message{} = message, index} ->
      validate_message_tool_results(message, Enum.at(messages, index - 1), index, codec)
    end)
  end

  def validate_tool_result_pairing(_messages, codec),
    do: error(codec, "messages must be a list")

  defp validate_message_tool_results(%Message{content: content}, previous, index, codec)
       when is_list(content) do
    case Enum.filter(content, &is_struct(&1, ToolResult)) do
      [] ->
        :ok

      [result | _rest] = results ->
        check_results(results, known_call_ids(previous), index, codec, result)
    end
  end

  defp validate_message_tool_results(_message, _previous, _index, _codec), do: :ok

  defp known_call_ids(%Message{role: :assistant, content: content}) when is_list(content) do
    for %ToolCall{id: id} <- content, is_binary(id), do: id
  end

  defp known_call_ids(_previous), do: []

  defp check_results(results, call_ids, index, codec, _first) do
    Enum.find_value(results, :ok, fn %ToolResult{call_id: call_id} ->
      cond do
        not is_binary(call_id) ->
          nil

        call_id in call_ids ->
          nil

        true ->
          error(
            codec,
            "messages[#{index}] has a tool result for #{inspect(call_id)}, " <>
              "but the preceding message declares no tool call with that id"
          )
      end
    end)
  end

  @doc """
  Validates every content part in every message, applying the shared role rules
  before the codec's `shape_fun`.

  Dialect-specific role rules (for example OpenAI rejecting images in assistant
  turns) stay in the codec's own `validate_part/2`.
  """
  @spec validate_parts(
          [Message.t()],
          codec(),
          (Message.role(), Content.part() -> :ok | {:error, Error.t()})
        ) :: :ok | {:error, Error.t()}
  def validate_parts(messages, codec, shape_fun) do
    first_error(messages, fn %Message{role: role, content: content} ->
      first_error(content, &validate_part(role, &1, codec, shape_fun))
    end)
  end

  defp validate_part(role, part, codec, shape_fun) do
    with :ok <- validate_role(role, part, codec),
         :ok <- validate_part_values(part, codec) do
      shape_fun.(role, part)
    end
  end

  defp validate_part_values(%Content.Text{text: text}, codec) do
    validate_text(text, "text content", codec)
  end

  defp validate_part_values(%Content.Thinking{text: text, signature: signature, id: id}, codec) do
    with :ok <- validate_text(text, "thinking", codec),
         :ok <- validate_optional_string(signature, "thinking signature", codec) do
      validate_optional_string(id, "thinking id", codec)
    end
  end

  defp validate_part_values(%Content.Image{source: source, media_type: media_type}, codec) do
    with :ok <- validate_source(source, "image", codec),
         :ok <- validate_optional_string(media_type, "image media_type", codec),
         :ok <- validate_media_type(media_type, "image media_type", codec) do
      validate_base64_source(source, "image", codec)
    end
  end

  defp validate_part_values(
         %Content.File{source: source, media_type: media_type, filename: filename},
         codec
       ) do
    with :ok <- validate_source(source, "file", codec),
         :ok <- validate_optional_string(media_type, "file media_type", codec),
         :ok <- validate_media_type(media_type, "file media_type", codec) do
      with :ok <- validate_optional_string(filename, "file filename", codec) do
        validate_base64_source(source, "file", codec)
      end
    end
  end

  defp validate_part_values(%Content.Video{source: source, media_type: media_type}, codec) do
    with :ok <- validate_source(source, "video", codec),
         :ok <- validate_optional_string(media_type, "video media_type", codec),
         :ok <- validate_media_type(media_type, "video media_type", codec) do
      validate_base64_source(source, "video", codec)
    end
  end

  defp validate_part_values(%Content.Raw{data: data}, codec) do
    validate_raw_data(data, codec)
  end

  defp validate_part_values(%ToolCall{} = call, codec) do
    with :ok <- validate_optional_string(call.id, "tool call id", codec),
         :ok <- validate_optional_string(call.name, "tool call name", codec),
         :ok <- validate_optional_string(call.raw_arguments, "tool call raw_arguments", codec) do
      validate_arguments_map(call.arguments, codec)
    end
  end

  defp validate_part_values(%ToolResult{} = result, codec) do
    with :ok <- validate_optional_string(result.call_id, "tool result call_id", codec),
         :ok <- validate_optional_string(result.name, "tool result name", codec) do
      validate_boolean(result.is_error, "tool result is_error", codec)
    end
  end

  defp validate_part_values(_part, _codec), do: :ok

  # Struct types describe well-formed values; runtime validation still rejects
  # values a caller built around the types.
  @dialyzer {:nowarn_function, validate_boolean: 3}
  @spec validate_boolean(term(), String.t(), codec()) :: :ok | {:error, Error.t()}
  defp validate_boolean(value, _label, _codec) when is_boolean(value), do: :ok

  defp validate_boolean(_value, label, codec),
    do: error(codec, "#{label} must be a boolean")

  @dialyzer {:nowarn_function, validate_text: 3}
  @spec validate_text(term(), String.t(), codec()) :: :ok | {:error, Error.t()}
  defp validate_text(text, label, codec) do
    if is_binary(text), do: :ok, else: error(codec, "#{label} requires a string")
  end

  @dialyzer {:nowarn_function, validate_raw_data: 2}
  @spec validate_raw_data(term(), codec()) :: :ok | {:error, Error.t()}
  defp validate_raw_data(data, _codec) when is_map(data), do: :ok

  defp validate_raw_data(_data, codec),
    do: error(codec, "raw content requires a map payload")

  defp validate_optional_string(nil, _label, _codec), do: :ok

  defp validate_optional_string(value, _label, _codec) when is_binary(value) and value != "",
    do: :ok

  defp validate_optional_string(_value, label, codec),
    do: error(codec, "#{label} must be a non-empty string")

  @spec validate_arguments_map(term(), codec()) :: :ok | {:error, Error.t()}
  defp validate_arguments_map(nil, _codec), do: :ok
  defp validate_arguments_map(arguments, _codec) when is_map(arguments), do: :ok

  defp validate_arguments_map(_arguments, codec),
    do: error(codec, "tool call arguments must be a map")

  @media_type_pattern ~r{\A[a-z0-9][a-z0-9!#$&^_.+-]*/[a-z0-9][a-z0-9!#$&^_.+-]*\z}i

  defp validate_media_type(media_type, label, codec)
       when is_binary(media_type) and media_type != "" do
    if Regex.match?(@media_type_pattern, media_type) do
      :ok
    else
      error(
        codec,
        "#{label} #{inspect(media_type)} is not a media type; use `type/subtype`, such as \"image/png\""
      )
    end
  end

  defp validate_media_type(_media_type, _label, _codec), do: :ok

  @base64_alphabet ~r|\A[A-Za-z0-9+/]+={0,2}\z|

  defp validate_base64_source({:base64, data}, label, codec) when is_binary(data) do
    if base64?(data), do: :ok, else: error(codec, "#{label} base64 data is not valid base64")
  end

  defp validate_base64_source(_source, _label, _codec), do: :ok

  # Padding may be omitted, which is what the canonical examples use: the
  # alphabet plus a body length that leaves no single trailing character.
  defp base64?(data) do
    unencoded? = Regex.match?(@base64_alphabet, data) and rem(String.length(data), 4) != 1
    unencoded? or match?({:ok, _decoded}, Base.decode64(data))
  end

  @spec validate_source(term(), String.t(), codec()) :: :ok | {:error, Error.t()}
  defp validate_source(source, _label, _codec) when is_binary(source) and source != "", do: :ok

  defp validate_source({kind, value}, _label, _codec)
       when kind in [:url, :base64, :file_id, :uri] and is_binary(value) and value != "",
       do: :ok

  defp validate_source(_source, label, codec),
    do: error(codec, "#{label} source must be a non-empty string or tagged string")

  @doc """
  Validates the system field: `nil`, a string, or a list of content parts.

  A list carries `Content.Text` parts, and `Content.Raw` when the codec says so with
  `raw?: true` — the escape hatch a protocol needs before a caller can place something the
  IR has no field for, such as a cache breakpoint. A codec that refuses `Content.Raw` in a
  message refuses it here too, and says so for the system field rather than crashing in its
  encoder.
  """
  @spec validate_system(LlmCall.Request.system(), codec(), keyword()) ::
          :ok | {:error, Error.t()}
  def validate_system(system, codec, opts \\ [])

  def validate_system(nil, _codec, _opts), do: :ok
  def validate_system(text, _codec, _opts) when is_binary(text), do: :ok

  def validate_system(parts, codec, opts) when is_list(parts) do
    raw? = Keyword.get(opts, :raw?, false)

    first_error(parts, fn
      %Content.Text{text: text} when is_binary(text) -> :ok
      %Content.Text{} -> error(codec, "system text part requires text")
      %Content.Raw{} when not raw? -> error(codec, "raw content is not supported in a request")
      %Content.Raw{data: %{}} -> :ok
      %Content.Raw{} -> error(codec, "raw content requires a map payload")
      _part -> error(codec, "system only supports text parts")
    end)
  end

  def validate_system(_system, codec, _opts),
    do: error(codec, "system must be a string or a list of content parts")

  @doc """
  Validates the tool list and delegates the tool-choice rules to the codec.

  `spec_validator` is the codec's `validate_tool_spec/1`; `choice_validator` is
  its `validate_tool_choice/2`, which owns the per-protocol choice union.
  """
  @spec validate_tools(
          [ToolSpec.t()],
          LlmCall.Request.tool_choice(),
          codec(),
          (ToolSpec.t() -> :ok | {:error, Error.t()}),
          (term(), [ToolSpec.t()] -> :ok | {:error, Error.t()})
        ) ::
          :ok | {:error, Error.t()}
  def validate_tools(tools, tool_choice, codec, spec_validator, choice_validator)
      when is_list(tools) do
    with :ok <- first_error(tools, spec_validator),
         :ok <- validate_unique_tool_names(tools, codec) do
      choice_validator.(tool_choice, tools)
    end
  end

  def validate_tools(_tools, _tool_choice, codec, _spec_validator, _choice_validator),
    do: error(codec, "tools must be a list")

  @doc """
  Validates that no tool name is declared twice.

  Each protocol identifies a tool by name, so two entries under one name either
  make the second unreachable or make the provider reject the request.
  """
  @spec validate_unique_tool_names([ToolSpec.t()], codec()) :: :ok | {:error, Error.t()}
  def validate_unique_tool_names(tools, codec) when is_list(tools) do
    tools
    |> Enum.map(fn %ToolSpec{name: name} -> name end)
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
    |> Enum.filter(fn {_name, count} -> count > 1 end)
    |> case do
      [] ->
        :ok

      [{name, _count} | _rest] ->
        error(codec, "tool name #{inspect(name)} is declared more than once")
    end
  end

  def validate_unique_tool_names(_tools, codec), do: error(codec, "tools must be a list")

  @doc """
  Validates the types of known native provider options.

  `schema` maps a native key (string or atom) to `:boolean`, `:string`, `:map`,
  `:list`, `:number`, `:integer`, or `{:enum, values}`. Unknown keys pass: a
  provider may add a field before the codec learns about it.
  """
  @spec validate_native_options(map(), map(), codec(), String.t()) ::
          :ok | {:error, Error.t()}
  def validate_native_options(options, schema, codec, label \\ "provider_options")

  def validate_native_options(options, schema, codec, label) when is_map(options) do
    first_error(Map.to_list(options), fn {key, value} ->
      case Map.fetch(schema, key) do
        :error -> validate_native_key(key, value, schema, codec, label)
        {:ok, spec} -> validate_native_value(spec, value, key, codec, label)
      end
    end)
  end

  def validate_native_options(_options, _schema, codec, label) do
    error(codec, "#{label} must be a map")
  end

  defp validate_native_key(key, value, schema, codec, label) do
    case Map.fetch(schema, to_string(key)) do
      {:ok, spec} -> validate_native_value(spec, value, key, codec, label)
      :error -> :ok
    end
  end

  defp validate_native_value(:boolean, value, _key, _codec, _label) when is_boolean(value),
    do: :ok

  defp validate_native_value(:string, value, _key, _codec, _label) when is_binary(value),
    do: :ok

  defp validate_native_value(:map, value, _key, _codec, _label) when is_map(value), do: :ok
  defp validate_native_value(:list, value, _key, _codec, _label) when is_list(value), do: :ok
  defp validate_native_value(:number, value, _key, _codec, _label) when is_number(value), do: :ok

  defp validate_native_value(:integer, value, _key, _codec, _label) when is_integer(value),
    do: :ok

  defp validate_native_value({:enum, values}, value, key, codec, label) do
    if value in values,
      do: :ok,
      else: error(codec, "#{label}.#{key} must be #{describe_spec({:enum, values})}")
  end

  defp validate_native_value(spec, _value, key, codec, label) do
    error(codec, "#{label}.#{key} must be #{describe_spec(spec)}")
  end

  defp describe_spec({:enum, values}), do: "one of #{inspect(values)}"
  defp describe_spec(:boolean), do: "a boolean"
  defp describe_spec(:string), do: "a string"
  defp describe_spec(:map), do: "a map"
  defp describe_spec(:list), do: "a list"
  defp describe_spec(:number), do: "a number"
  defp describe_spec(:integer), do: "an integer"

  @doc """
  Validates a tool call's arguments: a decoded map, or a raw string that decodes
  to an object. A malformed fragment is an error, never `%{}`. A map that the
  configured JSON module cannot encode is an error too, because the codec has to
  emit it as a string.

  A call the decoder produced with an `arguments_error` is the exception: the
  payload is already known not to decode, and `encode_call_arguments/3` sends
  `raw_arguments` verbatim, so the fragment must stay replayable. A model does not
  always generate valid JSON, and the caller's repair is to send that assistant
  turn back with a tool result saying so; refusing it would close the loop.
  """
  @spec validate_tool_call_arguments(ToolCall.t(), codec(), module()) ::
          :ok | {:error, Error.t()}
  def validate_tool_call_arguments(%ToolCall{arguments_error: error}, _codec, _json)
      when not is_nil(error),
      do: :ok

  def validate_tool_call_arguments(%ToolCall{raw_arguments: raw}, codec, json)
      when is_binary(raw) do
    case LlmCall.JSON.decode(json, raw) do
      {:ok, %{}} -> :ok
      _not_an_object -> error(codec, "tool call raw_arguments must decode to an object")
    end
  end

  def validate_tool_call_arguments(%ToolCall{arguments: arguments}, codec, json)
      when is_map(arguments) do
    case LlmCall.JSON.encode(json, arguments) do
      {:ok, _encoded} -> :ok
      {:error, _reason} -> error(codec, "tool call arguments must be JSON-encodable")
    end
  end

  def validate_tool_call_arguments(%ToolCall{raw_arguments: nil}, _codec, _json), do: :ok

  def validate_tool_call_arguments(%ToolCall{}, codec, _json) do
    error(codec, "tool call raw_arguments must be a string")
  end

  @doc """
  Encodes tool-call arguments with the configured JSON module.

  `validate_request/2` has already proven this succeeds; the error tuple exists so
  a codec never raises on a custom implementation that behaves differently.
  """
  @spec encode_arguments(map(), codec(), module()) :: {:ok, String.t()} | {:error, Error.t()}
  def encode_arguments(arguments, codec, json) do
    case LlmCall.JSON.encode(json, arguments) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, _reason} -> error(codec, "tool call arguments must be JSON-encodable")
    end
  end

  @doc """
  Encodes a tool call's arguments: `raw_arguments` wins, otherwise the decoded map
  is encoded with the configured JSON module.
  """
  @spec encode_call_arguments(ToolCall.t(), codec(), module()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def encode_call_arguments(%ToolCall{raw_arguments: raw}, _codec, _json)
      when is_binary(raw),
      do: {:ok, raw}

  def encode_call_arguments(%ToolCall{arguments: arguments}, codec, json),
    do: encode_arguments(arguments || %{}, codec, json)

  @doc """
  Decodes a tool call's wire arguments into a map.

  Returns `{arguments, nil}` or `{nil, {:invalid_json, reason}}`; `reason` is a
  message, not the payload, and the caller keeps the payload it passed in.
  """
  @spec decode_arguments(term(), module()) ::
          {map() | nil, nil | {:invalid_json, String.t()}}
  def decode_arguments(nil, _json), do: {nil, nil}

  def decode_arguments(raw, json) when is_binary(raw) do
    case LlmCall.JSON.decode(json, raw) do
      {:ok, decoded} when is_map(decoded) ->
        {decoded, nil}

      {:ok, _not_an_object} ->
        {nil, {:invalid_json, "tool arguments are not a JSON object"}}

      {:error, _reason} ->
        {nil, {:invalid_json, "tool arguments are not valid JSON"}}
    end
  end

  def decode_arguments(_raw, _json),
    do: {nil, {:invalid_json, "tool arguments must be a JSON string"}}

  @doc """
  Validates the tool choices whose native shapes match across OpenAI-style
  protocols: `:auto`, `:none`, `:required`, and `{:tool, name}`.
  """
  @spec validate_tool_choice(LlmCall.Request.tool_choice(), [ToolSpec.t()], codec()) ::
          :ok | {:error, Error.t()}
  def validate_tool_choice(:auto, _tools, _codec), do: :ok
  def validate_tool_choice(:none, _tools, _codec), do: :ok

  def validate_tool_choice(choice, tools, codec) when choice in [:required] or is_tuple(choice) do
    if tools == [] do
      error(codec, "tool_choice requires at least one tool")
    else
      validate_tool_choice_value(choice, tools, codec)
    end
  end

  def validate_tool_choice(choice, _tools, codec) do
    error(codec, "tool_choice #{inspect(choice)} is not supported")
  end

  defp validate_tool_choice_value(:required, _tools, _codec), do: :ok

  defp validate_tool_choice_value({:tool, name}, tools, codec)
       when is_binary(name) and name != "",
       do: validate_chosen_tool(name, tools, codec)

  defp validate_tool_choice_value({:tool, _name}, _tools, codec),
    do: error(codec, "tool_choice tool name is required")

  defp validate_tool_choice_value({:allowed, _names}, _tools, codec),
    do: error(codec, "tool_choice {:allowed, names} is not supported")

  defp validate_tool_choice_value(choice, _tools, codec),
    do: error(codec, "tool_choice #{inspect(choice)} is not supported")

  @doc """
  Validates that a chosen tool name is one the request declares.

  Both OpenAI and Anthropic reject a `tool_choice` naming a tool that is not in
  `tools` (Anthropic: "tool_choice not in tools"), and Gemini requires its
  `allowedFunctionNames` to match a `FunctionDeclaration.name`. The request holds
  both sides, so the mismatch is a local `:validation` error instead of a 400.
  """
  @spec validate_chosen_tool(String.t(), [ToolSpec.t()], codec()) :: :ok | {:error, Error.t()}
  def validate_chosen_tool(name, tools, codec) do
    if Enum.any?(tools, &match?(%ToolSpec{name: ^name}, &1)) do
      :ok
    else
      error(
        codec,
        "tool_choice names #{inspect(name)}, which no tool in the request declares"
      )
    end
  end

  @doc """
  Validates a list of allowed tool names, one entry at a time.

  An empty list is rejected: a protocol that sets `mode: ANY` from it would
  require a call while allowing none, which contradicts itself.
  """
  @spec validate_allowed_tools([String.t()], [ToolSpec.t()], codec()) ::
          :ok | {:error, Error.t()}
  def validate_allowed_tools([], _tools, codec),
    do: error(codec, "tool_choice {:allowed, names} requires at least one name")

  def validate_allowed_tools(names, tools, codec) when is_list(names) do
    first_error(names, fn name ->
      if is_binary(name) and name != "" do
        validate_chosen_tool(name, tools, codec)
      else
        error(codec, "tool_choice {:allowed, names} entries must be non-empty strings")
      end
    end)
  end

  @doc """
  Validates the response format shared by OpenAI-style protocols.
  """
  @spec validate_output(LlmCall.Request.output(), codec()) :: :ok | {:error, Error.t()}
  def validate_output(:text, _codec), do: :ok
  def validate_output(:json_object, _codec), do: :ok

  def validate_output({:json_schema, name, schema, strict}, _codec)
      when is_binary(name) and name != "" and is_map(schema) and
             (is_boolean(strict) or is_nil(strict)),
      do: :ok

  def validate_output({:json_schema, _name, schema, _strict}, codec) when not is_map(schema),
    do: error(codec, "json_schema output requires a map schema")

  def validate_output(output, codec),
    do: error(codec, "output #{inspect(output)} is not supported")

  @doc """
  Validates a reasoning effort against the protocol's supported levels.
  """
  @spec validate_effort(LlmCall.Reasoning.effort(), [LlmCall.Reasoning.level()], codec()) ::
          :ok | {:error, Error.t()}
  def validate_effort(nil, _efforts, _codec), do: :ok

  def validate_effort(effort, efforts, codec) do
    if effort in efforts,
      do: :ok,
      else: error(codec, "reasoning effort #{inspect(effort)} is not supported")
  end

  @doc """
  Validates tool-result content: a string or a list of text parts.
  """
  @spec validate_tool_result_content(term(), codec()) :: :ok | {:error, Error.t()}
  def validate_tool_result_content(content, _codec) when is_binary(content), do: :ok

  def validate_tool_result_content(content, codec) when is_list(content) do
    first_error(content, fn
      %Content.Text{text: text} when is_binary(text) -> :ok
      %Content.Text{} -> error(codec, "tool result text requires a string")
      _part -> error(codec, "tool result only supports text content")
    end)
  end

  def validate_tool_result_content(_content, codec),
    do: error(codec, "tool result content must be a string or content parts")

  @doc """
  Validates a media request's modality.
  """
  @spec validate_modality(term(), :image | :video, codec()) :: :ok | {:error, Error.t()}
  def validate_modality(expected, expected, _codec), do: :ok

  def validate_modality(modality, expected, codec) do
    error(codec, "modality must be #{inspect(expected)}, got: #{inspect(modality)}")
  end

  @doc """
  Runs a media adapter's validation pipeline.

  The shared steps are modality, model, prompt, and the codec's own param,
  reference, and provider-option checks, passed as functions so each codec keeps
  its protocol-specific rules.
  """
  @spec validate_media_request(
          LlmCall.Media.Request.t(),
          Config.t(),
          codec(),
          :image | :video,
          (LlmCall.model() | nil, codec() -> :ok | {:error, Error.t()}),
          (map() -> :ok | {:error, Error.t()}),
          (term() -> :ok | {:error, Error.t()}),
          (LlmCall.Media.Request.t(), Config.t() -> :ok | {:error, Error.t()})
        ) :: :ok | {:error, Error.t()}
  def validate_media_request(
        request,
        config,
        codec,
        modality,
        model_fun,
        params_fun,
        references_fun,
        options_fun
      ) do
    with :ok <- validate_modality(request.modality, modality, codec),
         :ok <- model_fun.(request.model, codec),
         :ok <- validate_prompt(request.prompt, codec),
         :ok <- params_fun.(request.params),
         :ok <- references_fun.(request.references) do
      options_fun.(request, config)
    end
  end

  @doc """
  Validates a media reference image source.
  """
  @spec validate_media_reference(term(), codec()) :: :ok | {:error, Error.t()}
  def validate_media_reference(%Content.Image{source: {:url, url}}, _codec)
      when is_binary(url) and url != "",
      do: :ok

  def validate_media_reference(%Content.Image{source: source}, _codec)
      when is_binary(source) and source != "",
      do: :ok

  def validate_media_reference(%Content.Image{source: {:base64, _data}, media_type: nil}, codec),
    do: error(codec, "base64 reference requires media_type")

  def validate_media_reference(
        %Content.Image{source: {:base64, data}, media_type: media_type},
        _codec
      )
      when is_binary(data) and data != "" and is_binary(media_type) and media_type != "",
      do: :ok

  def validate_media_reference(%Content.Image{}, codec),
    do: error(codec, "reference image source is not supported")

  def validate_media_reference(_part, codec),
    do: error(codec, "only an image reference is supported")

  @doc """
  Validates that a media prompt is a non-empty string.
  """
  @spec validate_prompt(String.t() | nil, codec()) :: :ok | {:error, Error.t()}
  def validate_prompt(prompt, _codec) when is_binary(prompt) and prompt != "", do: :ok
  def validate_prompt(_prompt, codec), do: error(codec, "prompt is required")

  @doc """
  Validates `params.n` against the codec's declared maximum.
  """
  @spec validate_n(pos_integer() | nil, pos_integer() | :unsupported, codec()) ::
          :ok | {:error, Error.t()}
  def validate_n(nil, _max_n, _codec), do: :ok
  def validate_n(_n, :unsupported, codec), do: error(codec, "params.n is not supported")
  def validate_n(n, max_n, _codec) when is_integer(n) and n > 0 and n <= max_n, do: :ok
  def validate_n(_n, max_n, codec), do: error(codec, "params.n must be between 1 and #{max_n}")

  @doc """
  Validates that a content part may appear in that role.

  Tool calls and thinking belong to assistant turns, tool results to user turns;
  everything else is the protocol's business.
  """
  @spec validate_role(Message.role(), LlmCall.Content.part(), codec()) ::
          :ok | {:error, Error.t()}
  def validate_role(:user, %ToolCall{}, codec),
    do: error(codec, "tool calls belong to assistant messages")

  def validate_role(:user, %Content.Thinking{}, codec),
    do: error(codec, "thinking content belongs to assistant messages")

  def validate_role(:assistant, %ToolResult{}, codec),
    do: error(codec, "tool results belong to user messages")

  def validate_role(_role, _part, _codec), do: :ok

  @doc """
  Validates then encodes a completion request as a `POST` with no query.
  """
  @spec encode_completion(
          LlmCall.Request.t(),
          Config.t(),
          String.t(),
          [{String.t(), String.t()}],
          (LlmCall.Request.t(), Config.t() -> :ok | {:error, Error.t()}),
          (LlmCall.Request.t(), Config.t() -> {:ok, map()} | {:error, Error.t()})
        ) :: {:ok, LlmCall.EncodedRequest.t()} | {:error, Error.t()}
  def encode_completion(request, config, path, headers, validate_fun, body_fun) do
    with :ok <- validate_fun.(request, config),
         {:ok, body} <- body_fun.(request, config) do
      {:ok, post(path, headers, body)}
    end
  end

  @doc """
  Runs `fun` over `items`, stopping at the first error.

  Used where a body builds a list of encoded parts and any part can fail: the
  result is `{:ok, values}` in input order, or the first `{:error, _}`.
  """
  @spec map_ok([term()], (term() -> {:ok, term()} | {:error, Error.t()})) ::
          {:ok, [term()]} | {:error, Error.t()}
  def map_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  @doc """
  Validates the requested output modalities.

  `allowed` is the protocol's output surface: OpenAI Chat and Anthropic accept
  text only, Gemini also accepts images. Anything outside `[:text, :image,
  :video]` or duplicated is a structural error.
  """
  @spec validate_modalities([LlmCall.modality()], [LlmCall.modality()], codec()) ::
          :ok | {:error, Error.t()}
  def validate_modalities(modalities, allowed, codec)
      when is_list(modalities) and modalities != [] do
    cond do
      Enum.any?(modalities, &(&1 not in [:text, :image, :video])) ->
        error(codec, "modality must be :text, :image or :video")

      length(Enum.uniq(modalities)) != length(modalities) ->
        error(codec, "modalities must not repeat a value")

      Enum.any?(modalities, &(&1 not in allowed)) ->
        unsupported = Enum.reject(modalities, &(&1 in allowed))
        error(codec, "output modality #{inspect(unsupported)} is not supported")

      true ->
        :ok
    end
  end

  def validate_modalities(_modalities, _allowed, codec),
    do: error(codec, "modalities must be a non-empty list")

  @doc """
  Validates a tool spec.

  `strict: true` lets the protocol forward `strict`; otherwise a non-nil value is
  rejected. `options: true` lets the protocol forward `provider_options`.
  """
  @spec validate_tool_spec(ToolSpec.t(), codec(), keyword()) :: :ok | {:error, Error.t()}
  def validate_tool_spec(%ToolSpec{} = spec, codec, opts) do
    with :ok <- validate_tool_spec_fields(spec, codec) do
      do_validate_tool_spec(spec, codec, opts)
    end
  end

  def validate_tool_spec(_spec, codec, _opts),
    do: error(codec, "tools must be LlmCall.ToolSpec structs")

  defp do_validate_tool_spec(%ToolSpec{kind: :builtin} = spec, codec, opts) do
    with :ok <- validate_builtin_name(spec, codec),
         :ok <- validate_builtin_shape(spec, codec),
         :ok <- validate_builtin_allowed(spec, codec, Keyword.get(opts, :builtin_tools, false)) do
      if Keyword.get(opts, :options, false),
        do: validate_options(spec.provider_options, codec, "tool provider_options"),
        else: :ok
    end
  end

  defp do_validate_tool_spec(%ToolSpec{name: name} = spec, codec, opts)
       when is_binary(name) and name != "" do
    strict =
      if Keyword.get(opts, :strict, false),
        do: :ok,
        else: reject(spec.strict, codec, "tool strict mode is not supported")

    options =
      if Keyword.get(opts, :options, false),
        do: validate_options(spec.provider_options, codec, "tool provider_options"),
        else: :ok

    with :ok <- validate_tool_name(name, codec, Keyword.get(opts, :name_pattern, :any)),
         :ok <- strict do
      options
    end
  end

  defp do_validate_tool_spec(%ToolSpec{}, codec, _opts),
    do: error(codec, "function tool requires a name")

  @doc """
  Validates a function tool name against a protocol's published class.

  `pattern` is `:any` when the protocol publishes no constraint, otherwise a
  `{regex, max_length, label}` tuple transcribed from its documentation.
  """
  @spec validate_tool_name(String.t(), codec(), :any | {Regex.t(), pos_integer(), String.t()}) ::
          :ok | {:error, Error.t()}
  def validate_tool_name(_name, _codec, :any), do: :ok

  def validate_tool_name(name, codec, {pattern, max_length, label}) do
    cond do
      String.length(name) > max_length ->
        error(codec, "tool name #{inspect(name)} exceeds #{label}'s #{max_length} characters")

      not Regex.match?(pattern, name) ->
        error(
          codec,
          "tool name #{inspect(name)} must match #{label}'s #{inspect(pattern.source)}"
        )

      true ->
        :ok
    end
  end

  # Struct types describe well-formed values; validation still protects callers
  # that constructed the struct manually.
  @dialyzer {:nowarn_function, validate_tool_spec_fields: 2}
  defp validate_tool_spec_fields(%ToolSpec{} = spec, codec) do
    cond do
      spec.kind not in [:function, :builtin] ->
        error(codec, "tool kind must be :function or :builtin")

      not is_nil(spec.parameters) and not is_map(spec.parameters) ->
        error(codec, "tool parameters must be a map")

      not is_nil(spec.strict) and not is_boolean(spec.strict) ->
        error(codec, "tool strict must be a boolean")

      true ->
        :ok
    end
  end

  defp validate_builtin_name(%ToolSpec{name: name}, _codec)
       when is_binary(name) and name != "",
       do: :ok

  defp validate_builtin_name(_spec, codec), do: error(codec, "builtin tool requires a name")

  defp validate_builtin_shape(%ToolSpec{parameters: nil, strict: nil}, _codec), do: :ok

  defp validate_builtin_shape(_spec, codec) do
    error(codec, "builtin tools take provider_options, not parameters or strict")
  end

  defp validate_builtin_allowed(_spec, _codec, :passthrough), do: :ok

  defp validate_builtin_allowed(_spec, codec, false),
    do: error(codec, "builtin tools are not supported")

  defp validate_builtin_allowed(%ToolSpec{name: name}, codec, allowed) when is_list(allowed) do
    if name in allowed,
      do: :ok,
      else: error(codec, "builtin tool #{inspect(name)} is not in the declared list")
  end

  defp validate_builtin_allowed(_spec, codec, _other),
    do: error(codec, "builtin tools are not supported")

  @doc """
  Validates `params` against a per-key spec, the common codec entry point.

  Combines the key whitelist and the per-key value shape so a codec declares one
  `@param_spec` instead of repeating a two-step wrapper.
  """
  @spec validate_params_with_spec(term(), [atom()], %{atom() => param_spec()}, codec()) ::
          :ok | {:error, Error.t()}
  def validate_params_with_spec(params, allowed_keys, spec, codec) when is_map(params),
    do: validate_param_values(params, allowed_keys, spec, codec)

  def validate_params_with_spec(_params, _allowed_keys, _spec, codec),
    do: error(codec, "params must be a map")

  @doc """
  Validates that `params` only contains supported keys and that each value is
  acceptable to the protocol.

  `spec` maps each allowed key to its accepted shape:

    * `{:number, min, max}` - an integer or float within the inclusive bounds;
    * `{:integer, min, max}` - an integer within the inclusive bounds;
    * `{:stop, max}` - a string, or a list of at most `max` non-empty strings;
    * `:any` - any non-nil value.

  A key absent from `spec` is not checked beyond membership in `allowed_keys`.
  """
  @typedoc "Accepted shape for one `params` key."
  @type param_spec ::
          :any
          | :number
          | :integer
          | {:number, number(), number() | :infinity}
          | {:integer, integer() | :neg_infinity, integer() | :infinity}
          | {:stop, pos_integer() | :infinity}

  @spec validate_param_values(map(), [atom()], %{atom() => param_spec()}, codec()) ::
          :ok | {:error, Error.t()}
  def validate_param_values(params, allowed_keys, spec, codec) do
    with :ok <- validate_param_keys(params, allowed_keys, codec) do
      params
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> first_error(fn {key, value} -> validate_param_value(key, value, spec, codec) end)
    end
  end

  defp validate_param_value(key, value, spec, codec) do
    case Map.fetch(spec, key) do
      {:ok, shape} -> validate_param_shape(key, value, shape, codec)
      :error -> :ok
    end
  end

  defp validate_param_shape(_key, value, :number, _codec) when is_number(value), do: :ok

  defp validate_param_shape(key, _value, :number, codec),
    do: error(codec, "params #{key} must be a number")

  defp validate_param_shape(_key, value, :integer, _codec) when is_integer(value), do: :ok

  defp validate_param_shape(key, _value, :integer, codec),
    do: error(codec, "params #{key} must be an integer")

  # `:infinity` is not a number, so the bound is matched in a head of its own rather
  # than compared to a literal inside a guard.
  defp validate_param_shape(key, value, {:number, min, max}, codec) when is_number(value) do
    if at_least?(value, min) and at_most?(value, max),
      do: :ok,
      else: error(codec, "params #{key} must be a number #{range(min, max)}")
  end

  defp validate_param_shape(key, _value, {:number, min, max}, codec),
    do: error(codec, "params #{key} must be a number #{range(min, max)}")

  defp validate_param_shape(key, value, {:integer, min, max}, codec) when is_integer(value) do
    if at_least?(value, min) and at_most?(value, max),
      do: :ok,
      else: error(codec, "params #{key} must be an integer #{range(min, max)}")
  end

  defp validate_param_shape(key, _value, {:integer, min, max}, codec),
    do: error(codec, "params #{key} must be an integer #{range(min, max)}")

  defp validate_param_shape(key, value, {:stop, max}, codec) do
    limit = if max == :infinity, do: nil, else: max

    if stop?(value, limit),
      do: :ok,
      else: error(codec, stop_message(key, limit))
  end

  defp validate_param_shape(_key, _value, :any, _codec), do: :ok

  # `:neg_infinity` and `:infinity` are not numbers, so each bound is matched in a
  # head of its own instead of being compared to a literal inside a guard.
  defp at_least?(_value, :neg_infinity), do: true
  defp at_least?(value, min), do: value >= min

  defp at_most?(_value, :infinity), do: true
  defp at_most?(value, max), do: value <= max

  defp stop?(stop, _limit) when is_binary(stop), do: stop != ""

  defp stop?(stops, limit) when is_list(stops) do
    stops != [] and (is_nil(limit) or length(stops) <= limit) and
      Enum.all?(stops, &(is_binary(&1) and &1 != ""))
  end

  defp stop?(_value, _limit), do: false

  defp stop_message(key, nil),
    do: "params #{key} must be a non-empty string or a list of non-empty strings"

  defp stop_message(key, max),
    do: "params #{key} must be a non-empty string or a list of 1..#{max} strings"

  defp range(min, :infinity), do: "of at least #{min}"
  defp range(:neg_infinity, max), do: "of at most #{max}"
  defp range(min, max), do: "between #{min} and #{max}"

  @doc """
  Validates that a `params` map only contains supported keys.

  A `nil` value means "provider default" and is ignored; an unsupported key with
  a value is a validation error, never a silent drop.
  """
  @spec validate_param_keys(map(), [atom()], codec()) :: :ok | {:error, Error.t()}
  def validate_param_keys(params, allowed_keys, codec) do
    params
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.map(fn {key, _value} -> key end)
    |> first_error(fn key ->
      if key in allowed_keys,
        do: :ok,
        else: error(codec, "params key #{inspect(key)} is not supported")
    end)
  end

  @doc """
  Validates that a provider-options namespace only contains keys a codec can
  forward without replacing a canonical field.
  """
  @spec validate_option_keys(map(), [String.t()], codec()) :: :ok | {:error, Error.t()}
  def validate_option_keys(options, reserved_keys, codec) when is_map(options) do
    options
    |> Map.keys()
    |> first_error(fn key ->
      cond do
        not is_binary(key) ->
          error(codec, "provider option key #{inspect(key)} must be a string")

        reserved_key?(key, reserved_keys) ->
          error(codec, "provider option #{inspect(key)} would replace a canonical field")

        true ->
          :ok
      end
    end)
  end

  def validate_option_keys(_options, _reserved_keys, codec),
    do: error(codec, "provider options must be a map")

  @doc """
  Collapses an alias namespace into its primary and deep-merges the two sources.

  Gemini accepts both `:gemini` and its `:google` alias, and each source may use
  either spelling. Collapsing per source before merging keeps the documented
  rule — a request value wins over a config default — even when the two disagree
  on the name, and deep-merging lets a request extend a defaulted native object
  instead of replacing it.
  """
  @spec alias_options(map(), map(), atom(), atom()) :: map()
  def alias_options(defaults, request, primary, alias) do
    defaults
    |> collapse_alias(primary, alias)
    |> Config.deep_merge(collapse_alias(request, primary, alias))
  end

  defp collapse_alias(options, primary, alias) do
    case {Map.get(options, primary), Map.get(options, alias)} do
      {nil, nil} -> %{}
      {primary_value, nil} -> primary_value
      {nil, alias_value} -> alias_value
      {primary_value, alias_value} -> Config.deep_merge(alias_value, primary_value)
    end
  end

  @doc """
  Validates a provider-options container against the namespaces a codec consumes.

  Three things must hold, or the caller would get a valid-looking request whose
  options are silently ignored or would raise later:

    * the container is a map;
    * every key is an atom, and with `strict?: true` one the codec reads
      (`:openai`, `[:gemini, :google]`, ...) — a typo or a string key is an error,
      not a drop;
    * every present declared namespace holds a map, so
      `LlmCall.Config.deep_merge/2` is never handed a non-map.

  Pass `strict?: false` for `Config.default_provider_options`: a default map is
  application-wide and legitimately carries namespaces for other providers, so
  only the namespaces this codec reads are checked.
  """
  @spec validate_option_map(term(), codec(), String.t(), [atom()], keyword()) ::
          :ok | {:error, Error.t()}
  def validate_option_map(options, codec, label, namespaces, opts \\ [])

  def validate_option_map(options, codec, label, namespaces, opts) when is_map(options) do
    strict? = Keyword.get(opts, :strict?, true)

    options
    |> Map.keys()
    |> first_error(fn key -> validate_namespace_key(key, namespaces, codec, label, strict?) end)
    |> then(fn
      :ok -> validate_namespace_values(options, namespaces, codec, label)
      error -> error
    end)
  end

  def validate_option_map(_options, codec, label, _namespaces, _opts),
    do: error(codec, "#{label} must be a map")

  defp validate_namespace_key(key, namespaces, codec, label, strict?) do
    cond do
      not is_atom(key) ->
        error(codec, "#{label} namespace #{inspect(key)} must be an atom")

      strict? and key not in namespaces ->
        error(
          codec,
          "#{label} namespace #{inspect(key)} is not used by this codec " <>
            "(expected #{inspect(namespaces)})"
        )

      true ->
        :ok
    end
  end

  defp validate_namespace_values(options, namespaces, codec, label) do
    first_error(namespaces, fn key ->
      case Map.fetch(options, key) do
        :error -> :ok
        {:ok, value} when is_map(value) and not is_struct(value) -> :ok
        {:ok, _other} -> error(codec, "#{label}.#{key} must be a map")
      end
    end)
  end

  @doc """
  Normalizes a provider's error code to a string or `nil`.

  Providers type this field inconsistently (a string for OpenAI and Google, an
  integer for MiniMax); `LlmCall.Error.code` is always a string so callers can
  compare it without type juggling.
  """
  @spec code(term()) :: String.t() | nil
  def code(value) when is_binary(value), do: value
  def code(value) when is_integer(value), do: Integer.to_string(value)
  def code(_value), do: nil

  @doc """
  The provider payload to retain on a response or media response, or `nil`.

  `:response` and `:all` keep it; `:none` does not.
  """
  @spec capture_response(Config.t(), term()) :: map() | nil
  def capture_response(%Config{capture_raw: raw}, term)
      when raw in [:response, :all] and is_map(term),
      do: term

  def capture_response(_config, _term), do: nil
end
