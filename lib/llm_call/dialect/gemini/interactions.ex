defmodule LlmCall.Dialect.Gemini.Interactions do
  @moduledoc """
  Google's `interactions` endpoint, for the plan models `generateContent` does not
  serve.

  ```
  POST /v1beta/interactions:createPerUserQuota
  ```

  The model travels in the body, not the path. A request is one flat list of
  conversation *steps* — `user_input`, `thought`, `model_output`, `function_call`,
  `function_result` — rather than role-tagged messages, and the stream reports
  steps rather than candidates. Two consequences a `contents`-shaped encoder
  cannot express:

    * a `function_call` must follow a `thought` carrying the model's signature, so
      a replayed assistant turn needs the `Content.Thinking.signature` the decoder
      put on it. A hand-built turn has none, and this codec refuses it rather than
      inventing one; `provider_options: %{thought_signature: :skip}` writes the
      endpoint's `skip_thought_signature_validator` sentinel explicitly.
    * a `function_result` carries both `call_id` and `name`; neither is optional.

  Usage arrives once, on `interaction.completed`. Thought tokens are billed as
  output, and are reported separately in `Usage.reasoning_tokens`.

  A plan call fails in ways an HTTP status cannot carry. This codec classifies
  them in `LlmCall.Error.reason`: `{:quota_exhausted, period}`,
  `:model_not_on_plan`, `:reauthentication_required` and `:plan_unavailable`. An
  ordinary per-minute `429` keeps the generic envelope, with no `reason` and
  `retryable?: true`.

  Auth is the caller's: the access token is an OAuth bearer, and `headers:` on the
  client is where it goes. DPoP proofs are not minted here.
  """

  use LlmCall.Dialect.Adapter, codec: :gemini_interactions, encode: false

  @api_version "v1beta"
  @path "/v1beta/interactions:createPerUserQuota"
  @json_headers [{"content-type", "application/json"}]
  @sse_headers [{"accept", "text/event-stream"}]

  @reserved_keys ~w(model store stream system_instruction tools generation_config input)

  @efforts [:low, :medium, :high, :xhigh]
  @param_keys [:max_tokens]
  @signature_options [:require, :skip]
  @signature_sentinel "skip_thought_signature_validator"
  @content_steps ~w(thought model_output)

  @retryable_codes ~w(RESOURCE_EXHAUSTED UNAVAILABLE INTERNAL DEADLINE_EXCEEDED)

  @content_filter_reasons ~w(SAFETY RECITATION LANGUAGE BLOCKLIST PROHIBITED_CONTENT SPII
                             IMAGE_SAFETY IMAGE_PROHIBITED_CONTENT IMAGE_RECITATION ESCALATION)

  @failed_generation_reasons ~w(MALFORMED_FUNCTION_CALL UNEXPECTED_TOOL_CALL TOO_MANY_TOOL_CALLS
                                MISSING_THOUGHT_SIGNATURE MALFORMED_RESPONSE NO_IMAGE
                                IMAGE_OTHER PUP_LIMITED_DISABLED)

  @impl true
  @spec info() :: LlmCall.Codec.Info.t()
  def info do
    %Codec.Info{
      name: @codec,
      protocol: @codec,
      version: @api_version,
      ir_version: 1
    }
  end

  @impl true
  @spec capabilities(Request.t(), Config.t()) :: Capabilities.t()
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{
      tools: true,
      builtin_tools: false,
      parallel_tool_calls: true,
      tool_choice: true,
      structured_output: :none,
      modalities: [:text],
      image_input: %Capabilities.Input{inline: true},
      file_input: %Capabilities.Input{},
      reasoning: %ReasoningCapabilities{
        supported: true,
        efforts: [:low, :medium, :high, :xhigh],
        default_effort: nil,
        budget_tokens: false,
        adaptive: true,
        summary: [:auto]
      },
      streaming_tool_calls: true,
      prompt_cache: true,
      stateful: false,
      streaming: true
    }
  end

  @impl true
  @spec encode_request(Request.t(), Config.t()) ::
          {:ok, EncodedRequest.t()} | {:error, Error.t()}
  def encode_request(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config),
         {:ok, body} <- body(request, config) do
      {:ok,
       %EncodedRequest{
         method: :post,
         path: @path,
         query: %{},
         headers: headers(request),
         body: body
       }}
    end
  end

  @impl true
  @spec validate_request(Request.t(), Config.t()) :: :ok | {:error, Error.t()}
  def validate_request(%Request{} = request, %Config{} = config) do
    with :ok <- Helpers.validate_model(request.model, @codec),
         :ok <- Helpers.validate_messages(request.messages, @codec),
         :ok <- Helpers.validate_parts(request.messages, @codec, &validate_part/2),
         :ok <- Helpers.validate_modalities(request.modalities, [:text], @codec),
         :ok <- validate_output(request.output),
         :ok <- validate_params(request.params),
         :ok <- validate_reasoning(request.reasoning),
         :ok <- Helpers.validate_system(request.system, @codec),
         :ok <-
           Helpers.validate_tools(
             request.tools,
             request.tool_choice,
             @codec,
             &validate_tool_spec/1,
             &validate_tool_choice/2
           ),
         :ok <- validate_provider_options(request.provider_options, config) do
      # Last, because it reads `provider_options`: the options are shape-checked above, so
      # nothing here has to guard the map it reads.
      validate_signatures(request)
    end
  end

  defp validate_provider_options(options, %Config{}) do
    with :ok <- Helpers.validate_options(options, @codec, "provider_options"),
         nil <- Enum.find(Map.keys(options), &Helpers.reserved_key?(&1, @reserved_keys)) do
      validate_known_options(options)
    else
      key when is_binary(key) or is_atom(key) ->
        Helpers.error(@codec, "provider option #{inspect(key)} is a wire key")

      {:error, %Error{}} = error ->
        error
    end
  end

  defp validate_known_options(options) do
    case Enum.find_value(Map.keys(options), fn
           :thought_signature -> nil
           key -> key
         end) do
      nil -> validate_thought_signature(Map.get(options, :thought_signature, :require))
      key -> Helpers.error(@codec, "provider option #{inspect(key)} is not supported")
    end
  end

  defp validate_thought_signature(policy) when policy in @signature_options, do: :ok

  defp validate_thought_signature(policy) do
    Helpers.error(
      @codec,
      "provider option :thought_signature must be :require or :skip, got: #{inspect(policy)}"
    )
  end

  defp validate_output(:text), do: :ok

  defp validate_output(other) do
    Helpers.error(@codec, "output #{inspect(other)} is not supported by this protocol")
  end

  defp validate_params(params) when is_map(params) do
    case Map.keys(params) -- @param_keys do
      [] -> validate_max_tokens(Map.get(params, :max_tokens))
      [key | _rest] -> Helpers.error(@codec, "parameter #{inspect(key)} is not supported")
    end
  end

  defp validate_params(_params), do: Helpers.error(@codec, "params must be a map")

  defp validate_max_tokens(nil), do: :ok
  defp validate_max_tokens(tokens) when is_integer(tokens) and tokens > 0, do: :ok

  defp validate_max_tokens(_tokens) do
    Helpers.error(@codec, "max_tokens must be a positive integer")
  end

  defp validate_reasoning(nil), do: :ok

  defp validate_reasoning(%Reasoning{} = reasoning) do
    with :ok <- validate_effort(reasoning.effort),
         :ok <- validate_budget(reasoning.budget_tokens),
         :ok <- validate_summary(reasoning.summary) do
      validate_reasoning_options(reasoning.provider_options)
    end
  end

  defp validate_reasoning(other) do
    Helpers.error(@codec, "reasoning must be a LlmCall.Reasoning, got: #{inspect(other)}")
  end

  defp validate_budget(nil), do: :ok

  defp validate_budget(budget) do
    Helpers.error(
      @codec,
      "this protocol selects a thinking level, not a token budget; " <>
        "reasoning budget_tokens #{inspect(budget)} cannot be expressed"
    )
  end

  defp validate_effort(nil), do: :ok
  defp validate_effort(effort) when effort in @efforts, do: :ok

  defp validate_effort(effort) do
    Helpers.error(
      @codec,
      "reasoning effort #{inspect(effort)} is not supported; this protocol takes " <>
        Enum.map_join(@efforts, ", ", &inspect/1)
    )
  end

  defp validate_summary(nil), do: :ok
  defp validate_summary(:auto), do: :ok

  defp validate_summary(summary) do
    Helpers.error(@codec, "reasoning summary #{inspect(summary)} is not supported")
  end

  defp validate_reasoning_options(options) when map_size(options) == 0, do: :ok

  defp validate_reasoning_options(_options) do
    Helpers.error(@codec, "reasoning provider_options is not supported by this protocol")
  end

  defp validate_tool_spec(%ToolSpec{kind: :builtin, name: name}) do
    Helpers.error(
      @codec,
      "a builtin tool #{inspect(name)} is not supported by this protocol"
    )
  end

  defp validate_tool_spec(%ToolSpec{kind: :function, name: name} = spec)
       when is_binary(name) and name != "" do
    with :ok <- validate_tool_strict(spec),
         :ok <- validate_tool_options(spec),
         do: LlmCall.Dialect.Gemini.Schema.validate_tool(spec, @codec)
  end

  defp validate_tool_spec(%ToolSpec{name: name}) do
    Helpers.error(@codec, "tool name must be a non-empty string, got: #{inspect(name)}")
  end

  defp validate_tool_spec(spec) do
    Helpers.error(@codec, "tools must be LlmCall.ToolSpec structs, got: #{inspect(spec)}")
  end

  defp validate_tool_strict(%ToolSpec{strict: nil}), do: :ok

  defp validate_tool_strict(%ToolSpec{strict: strict}) do
    Helpers.error(@codec, "tool strict: #{inspect(strict)} cannot be expressed by this protocol")
  end

  defp validate_tool_options(%ToolSpec{provider_options: options}) when map_size(options) == 0,
    do: :ok

  defp validate_tool_options(%ToolSpec{provider_options: options}) do
    Helpers.error(
      @codec,
      "tool provider_options #{inspect(Map.keys(options))} cannot be expressed by this protocol"
    )
  end

  defp validate_tool_choice(choice, tools),
    do: Helpers.validate_tool_choice(choice, tools, @codec)

  defp validate_part(:user, %Content.Image{source: {:base64, data}}) when is_binary(data), do: :ok

  defp validate_part(:user, %Content.Image{}),
    do: Helpers.error(@codec, "image input must be inline base64")

  defp validate_part(_role, %Content.Image{}),
    do: Helpers.error(@codec, "image input belongs to a user turn")

  defp validate_part(_role, %Content.File{}) do
    Helpers.error(@codec, "file input is not supported by this protocol")
  end

  defp validate_part(_role, %Content.Video{}) do
    Helpers.error(@codec, "video input is not supported by this protocol")
  end

  defp validate_part(:assistant, %ToolCall{} = call), do: validate_call(call)
  defp validate_part(:user, %ToolResult{} = result), do: validate_result(result)
  defp validate_part(_role, _part), do: :ok

  defp validate_call(%ToolCall{name: name}) when is_binary(name) and name != "", do: :ok

  defp validate_call(%ToolCall{name: name}) do
    Helpers.error(@codec, "tool call name must be a non-empty string, got: #{inspect(name)}")
  end

  defp validate_result(%ToolResult{call_id: call_id, name: name} = result)
       when is_binary(call_id) and call_id != "" and is_binary(name) and name != "" do
    Helpers.validate_tool_result_content(result.content, @codec)
  end

  defp validate_result(%ToolResult{call_id: call_id, name: name}) do
    Helpers.error(
      @codec,
      "a function result needs both call_id and name, got: #{inspect({call_id, name})}"
    )
  end

  defp validate_signatures(%Request{provider_options: options, messages: messages}) do
    if Map.get(options, :thought_signature, :require) == :skip do
      :ok
    else
      first_unsigned_call(messages)
    end
  end

  # Each assistant turn starts unsigned: the endpoint wants the signature on the thought
  # that precedes a call *within* a turn, so nothing carries across messages.
  defp first_unsigned_call(messages) do
    Enum.reduce_while(messages, :ok, fn
      %Message{role: :assistant, content: content}, :ok ->
        case Enum.reduce_while(content, {:ok, false}, &signature_step/2) do
          {:ok, _signed?} -> {:cont, :ok}
          {:error, %Error{}} = error -> {:halt, error}
        end

      _message, :ok ->
        {:cont, :ok}
    end)
  end

  defp signature_step(%Content.Thinking{signature: signature}, {:ok, _seen}) do
    {:cont, {:ok, signed_thought?(signature)}}
  end

  defp signature_step(%ToolCall{}, {:ok, true}), do: {:cont, {:ok, true}}

  defp signature_step(%ToolCall{}, {:ok, false}) do
    {:halt,
     Helpers.error(
       @codec,
       "a function_call needs a preceding thought with a signature; replay the decoded " <>
         "Content.Thinking, or set provider_options: %{thought_signature: :skip}"
     )}
  end

  defp signature_step(_part, {:ok, seen}), do: {:cont, {:ok, seen}}

  defp signed_thought?(signature), do: is_binary(signature) and signature != ""

  defp headers(%Request{stream: true}), do: @json_headers ++ @sse_headers
  defp headers(%Request{}), do: @json_headers

  defp body(%Request{} = request, %Config{}) do
    {:ok,
     %{
       "model" => request.model,
       "store" => false,
       "stream" => request.stream,
       "input" => encode_steps(request.messages, signature_policy(request))
     }
     |> Helpers.maybe_put("generation_config", generation_config(request))
     |> Helpers.maybe_put("system_instruction", system_instruction(request.system))
     |> Helpers.maybe_put("tools", encode_tools(request.tools))}
  end

  defp system_instruction(nil), do: nil
  defp system_instruction([]), do: nil
  defp system_instruction(text) when is_binary(text), do: text

  defp system_instruction(parts) when is_list(parts) do
    Enum.map_join(parts, "\n", & &1.text)
  end

  defp encode_tools([]), do: nil

  defp encode_tools(specs) do
    Enum.map(specs, fn %ToolSpec{} = spec ->
      %{"type" => "function", "name" => spec.name, "parameters" => spec.parameters || %{}}
      |> Helpers.maybe_put("description", spec.description)
    end)
  end

  defp generation_config(%Request{} = request) do
    %{}
    |> Helpers.maybe_put("tool_choice", tool_choice_for(request))
    |> Helpers.maybe_put("max_output_tokens", Map.get(request.params, :max_tokens))
    |> Helpers.maybe_put("thinking_level", thinking_level(request.reasoning))
    |> Helpers.maybe_put("thinking_summaries", thinking_summaries(request.reasoning))
    |> empty_to_nil()
  end

  defp empty_to_nil(map) when map_size(map) == 0, do: nil
  defp empty_to_nil(map), do: map

  # A tool choice with no tools to choose from is noise the endpoint need not accept.
  defp tool_choice_for(%Request{tools: []}), do: nil
  defp tool_choice_for(%Request{tool_choice: choice}), do: tool_choice(choice)

  defp thinking_level(%Reasoning{effort: effort}) when effort in @efforts,
    do: Atom.to_string(effort)

  defp thinking_level(_reasoning), do: nil

  defp thinking_summaries(%Reasoning{summary: :auto}), do: "auto"
  defp thinking_summaries(_reasoning), do: nil

  defp tool_choice(:auto), do: "auto"
  defp tool_choice(:none), do: "none"
  defp tool_choice(:required), do: "any"
  defp tool_choice({:tool, name}) when is_binary(name), do: name

  defp signature_policy(%Request{provider_options: options}) do
    Map.get(options, :thought_signature, :require)
  end

  defp encode_steps(messages, policy) do
    Enum.flat_map(messages, &encode_message(&1, policy))
  end

  defp encode_message(%Message{role: :user, content: content}, _policy) do
    {results, parts} = Enum.split_with(content, &match?(%ToolResult{}, &1))

    user_input =
      case Enum.map(parts, &user_part/1) do
        [] -> []
        steps -> [%{"type" => "user_input", "content" => steps}]
      end

    Enum.map(results, &function_result_step/1) ++ user_input
  end

  defp encode_message(%Message{role: :assistant, content: content}, policy) do
    {steps, _signed?} =
      Enum.reduce(content, {[], false}, fn part, {steps, signed?} ->
        {part_steps, signed?} = assistant_step(part, signed?, policy)
        {steps ++ part_steps, signed?}
      end)

    steps
  end

  defp user_part(%Content.Text{text: text}), do: %{"type" => "text", "text" => text}

  defp user_part(%Content.Image{source: {:base64, data}, media_type: media_type}) do
    %{"type" => "image", "mime_type" => media_type, "data" => data}
  end

  defp user_part(%Content.Raw{data: data}), do: data

  defp assistant_step(%Content.Thinking{} = thinking, _signed?, _policy) do
    step =
      %{"type" => "thought"}
      |> Helpers.maybe_put("summary", thought_summary(thinking.text))
      |> Helpers.maybe_put("signature", thinking.signature)

    {[step], signed_thought?(thinking.signature)}
  end

  defp assistant_step(%Content.Text{text: text}, signed?, _policy) do
    {[model_output_step(text)], signed?}
  end

  defp assistant_step(%ToolCall{} = call, true, _policy) do
    {[function_call_step(call)], true}
  end

  defp assistant_step(%ToolCall{} = call, false, :skip) do
    {[sentinel_thought(), function_call_step(call)], true}
  end

  defp assistant_step(%Content.Raw{data: data}, signed?, _policy), do: {[data], signed?}

  # An empty thought carries no summary; the endpoint need not accept an empty one.
  defp thought_summary(text) do
    if String.trim(text) == "", do: nil, else: [%{"type" => "text", "text" => text}]
  end

  defp sentinel_thought do
    %{"type" => "thought", "signature" => @signature_sentinel}
  end

  defp model_output_step(text) do
    %{"type" => "model_output", "content" => [%{"type" => "text", "text" => text}]}
  end

  defp function_call_step(%ToolCall{} = call) do
    %{
      "type" => "function_call",
      "id" => call.id,
      "name" => call.name,
      "arguments" => call.arguments || %{}
    }
  end

  defp function_result_step(%ToolResult{} = result) do
    %{
      "type" => "function_result",
      "call_id" => result.call_id,
      "name" => result.name,
      "result" => result_text(result.content)
    }
    |> Helpers.maybe_put("is_error", if(result.is_error, do: true))
  end

  defp result_text(text) when is_binary(text), do: text
  defp result_text(parts) when is_list(parts), do: Enum.map_join(parts, "\n", & &1.text)

  @impl true
  @spec decode_response(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_response(%{"interaction" => %{} = interaction} = payload, %Config{} = config) do
    with {:ok, content} <- decode_steps(interaction["steps"]) do
      {:ok,
       %Response{
         id: Helpers.id(interaction["id"]),
         content: content,
         stop_reason: stop_reason(interaction),
         usage: decode_usage(interaction["usage"]),
         raw: Helpers.capture_response(config, payload)
       }}
    end
  end

  def decode_response(_payload, %Config{}) do
    {:error, invalid_response("response has no interaction")}
  end

  defp decode_steps(nil), do: {:ok, []}

  defp decode_steps(steps) when is_list(steps) do
    {:ok, Enum.flat_map(steps, &decode_step/1)}
  end

  defp decode_steps(_steps), do: {:error, invalid_response("interaction steps must be a list")}

  defp decode_step(%{"type" => "thought"} = step) do
    [
      %Content.Thinking{
        text: summary_text(step["summary"]),
        signature: Helpers.id(step["signature"])
      }
    ]
  end

  defp decode_step(%{"type" => "model_output"} = step), do: decode_content(step["content"])

  defp decode_step(%{"type" => "function_call"} = step) do
    [
      %ToolCall{
        id: Helpers.id(step["id"]),
        name: Helpers.id(step["name"]),
        arguments: map_or_nil(step["arguments"])
      }
    ]
  end

  defp decode_step(%{"type" => type} = step) when is_binary(type) do
    [%Content.Raw{type: type, data: step}]
  end

  defp decode_step(%{} = step), do: [%Content.Raw{data: step}]
  defp decode_step(_step), do: []

  defp decode_content(parts) when is_list(parts) do
    Enum.flat_map(parts, fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [%Content.Text{text: text}]
      %{} = part -> [%Content.Raw{type: optional_text(part["type"]), data: part}]
      _part -> []
    end)
  end

  defp decode_content(_parts), do: []

  defp summary_text(summary) when is_list(summary) do
    Enum.map_join(summary, "", fn
      %{"text" => text} when is_binary(text) -> text
      _part -> ""
    end)
  end

  defp summary_text(_summary), do: ""

  defp map_or_nil(%{} = value), do: value
  defp map_or_nil(_value), do: nil

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(payload, %Config{} = config) do
    status = first_status(payload)
    error = Helpers.decode_provider_error(status, config, @codec, ["status"], @retryable_codes)

    case error do
      %Error{kind: :provider} -> with_plan_verdict(error, status)
      _other -> error
    end
  end

  # Google's 401 and gateway 403 arrive as a JSON array whose elements wrap a
  # `google.rpc.Status` in an `error` key; the first element is the one that is read.
  defp first_status([status | _rest]), do: status
  defp first_status(payload), do: payload

  # The verdict is read only for a `:provider` failure: building the tuple eagerly would
  # run the classifiers over a payload `decode_provider_error/5` already rejected.
  defp with_plan_verdict(%Error{} = error, payload) do
    case plan_verdict(payload) do
      nil -> error
      verdict -> %{error | reason: verdict, retryable?: false}
    end
  end

  defp plan_verdict(%{"error" => %{} = error}) do
    message = error_message(error)
    reason = error_info_reason(error)

    cond do
      not_on_plan?(error, message) -> :model_not_on_plan
      reauthentication?(error, message, reason) -> :reauthentication_required
      plan_unavailable?(error, message, reason) -> :plan_unavailable
      true -> quota_verdict(error, message)
    end
  end

  defp plan_verdict(_payload), do: nil

  defp error_message(error) do
    case error["message"] do
      message when is_binary(message) -> message
      _other -> ""
    end
  end

  # Google's own classifier reads `ErrorInfo.reason`; flat bodies carry none, so the
  # message is matched as well.
  defp error_info_reason(error) do
    error
    |> details()
    |> Enum.find_value(fn
      %{"@type" => type, "reason" => reason} when is_binary(type) and is_binary(reason) ->
        if String.ends_with?(type, "google.rpc.ErrorInfo"), do: reason

      _detail ->
        nil
    end)
  end

  defp not_on_plan?(error, message) do
    cond do
      code_is?(error["code"], 429) ->
        zero_limit_in_message?(message) or
          (not allowance_message?(message) and
             (zero_quota?(error) or upgrade_only?(message)))

      code_is?(error["code"], 400) ->
        String.match?(
          message,
          ~r/not supported for per-user quota|(?:isn't|aren't) supported for this request/i
        )

      true ->
        false
    end
  end

  # `quotaValue` is an int64, which JSON carries as a string.
  defp zero_quota?(error) do
    error
    |> violations()
    |> Enum.any?(&zero_quota_value?(&1["quotaValue"]))
  end

  defp zero_quota_value?(value) when is_number(value), do: value == 0

  defp zero_quota_value?(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {parsed, ""} -> parsed == 0
      _other -> false
    end
  end

  defp zero_quota_value?(_value), do: false

  defp zero_limit_in_message?(message) do
    case Regex.run(
           ~r/rate limit exceeded(?: for model \S+)? \((?:limit: (\d+) )?(?:tokens|requests|usage|allowance) per (?:month|day)\)/i,
           message
         ) do
      [_, "0"] -> true
      _other -> false
    end
  end

  defp allowance_message?(message),
    do: String.match?(message, ~r/reached (?:your monthly|today's) .*?(?:allowance|limit)/i)

  # A tier-upgrade text with no retry hint is Google's zero-limit answer for a model or
  # feature outside the plan.
  defp upgrade_only?(message) do
    String.contains?(message, "Please upgrade your tier") and
      not String.contains?(message, "Please retry in")
  end

  defp reauthentication?(error, message, reason) do
    error["status"] == "UNAUTHENTICATED" or
      code_is?(error["code"], 401) or
      reason == "ACCESS_TOKEN_SCOPE_INSUFFICIENT" or
      String.match?(message, ~r/ACCESS_TOKEN_SCOPE_INSUFFICIENT/) or
      String.match?(message, ~r/insufficient authentication scopes/i)
  end

  defp plan_unavailable?(error, message, reason) do
    reason == "SERVICE_DISABLED" or
      String.match?(message, ~r/oauth client is not authorized/i) or
      code_is?(error["code"], 402) or
      code_is?(error["code"], 403)
  end

  defp code_is?(code, expected), do: code == expected or code == Integer.to_string(expected)

  defp quota_verdict(error, message) do
    case Enum.find_value(violations(error), &period(&1["quotaId"])) do
      nil -> message_verdict(message)
      period -> {:quota_exhausted, period}
    end
  end

  defp message_verdict(message) do
    cond do
      String.match?(message, ~r/monthly allowance/i) -> {:quota_exhausted, :monthly}
      String.match?(message, ~r/weekly allowance/i) -> {:quota_exhausted, :weekly}
      String.match?(message, ~r/daily allowance/i) -> {:quota_exhausted, :daily}
      true -> nil
    end
  end

  defp period(quota_id) when is_binary(quota_id) do
    cond do
      String.contains?(quota_id, "Per30Days") -> :per_30_days
      String.contains?(quota_id, "Month") -> :monthly
      String.contains?(quota_id, "Week") -> :weekly
      String.contains?(quota_id, "Day") -> :daily
      true -> nil
    end
  end

  defp period(_quota_id), do: nil

  @impl true
  @spec stream_framing() :: module()
  def stream_framing, do: LlmCall.SSE

  @impl true
  @spec init_stream(Request.t(), Config.t()) :: {:ok, StreamState.t()} | {:error, Error.t()}
  def init_stream(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config) do
      {:ok, StreamState.new(__MODULE__, initial_state())}
    end
  end

  defp initial_state do
    %{
      steps: %{},
      usage: nil,
      stop_reason: nil,
      interaction_id: nil,
      stopped?: false
    }
  end

  @impl true
  @spec decode_stream_event(LlmCall.wire_value(), Config.t(), StreamState.t()) ::
          {:ok, [LlmCall.StreamEvent.t()], StreamState.t()}
          | {:done, StreamState.t()}
          | {:error, Error.t()}
  def decode_stream_event("[DONE]", %Config{}, %StreamState{} = state) do
    {:done, state}
  end

  def decode_stream_event(
        %{"event_type" => "step.start"} = term,
        %Config{} = config,
        %StreamState{} = state
      ) do
    data = StreamState.data(state)
    index = Helpers.index(term["index"])
    step = map_or_empty(term["step"])
    type = optional_text(step["type"])

    # Start and stop are correlated by index alone, and `nil` is a legal map key: two
    # index-less starts would overwrite each other, and a later stop would close the
    # wrong block. Without an index there is nothing to correlate, so the step keeps its
    # payload rather than opening a block nothing can close correctly.
    if is_nil(index) do
      {:ok, [raw_event(step, nil, term, config)], state}
    else
      data = %{data | steps: Map.put(data.steps, index, type)}

      {:ok, start_event(type, index, step, term, config), StreamState.new(__MODULE__, data)}
    end
  end

  def decode_stream_event(
        %{"event_type" => "step.delta"} = term,
        %Config{} = config,
        %StreamState{} = state
      ) do
    data = StreamState.data(state)
    index = Helpers.index(term["index"])
    delta = map_or_empty(term["delta"])

    # An index-less delta has no block to fill, for the same reason an index-less start
    # does not open one — and neither does an index whose block the stream never opened,
    # or whose type is not the one this delta belongs to.
    event =
      if is_nil(index),
        do: raw_event(delta, nil, term, config),
        else: delta_event(delta, index, Map.get(data.steps, index), term, config)

    {:ok, [event], StreamState.new(__MODULE__, data)}
  end

  def decode_stream_event(
        %{"event_type" => "step.stop"} = term,
        %Config{} = config,
        %StreamState{} = state
      ) do
    data = StreamState.data(state)
    index = Helpers.index(term["index"])
    step = map_or_empty(term["step"] || term["function_call"])
    closing = Map.get(data.steps, index)
    data = %{data | steps: Map.delete(data.steps, index)}

    case closing do
      "function_call" ->
        call = tool_call_delta(step, index, config)

        events =
          closing_delta(step, index, call, term, config) ++
            [Helpers.event(:tool_call_stop, index, call, term, config)]

        {:ok, events, StreamState.new(__MODULE__, data)}

      type when type in @content_steps ->
        {:ok, [Helpers.event(:content_stop, index, nil, term, config)],
         StreamState.new(__MODULE__, data)}

      _other ->
        # The start already carried the step as raw; there is no block to close.
        {:ok, [], StreamState.new(__MODULE__, data)}
    end
  end

  def decode_stream_event(
        %{"event_type" => "interaction.completed"} = term,
        %Config{} = config,
        %StreamState{} = state
      ) do
    data = StreamState.data(state)
    interaction = map_or_empty(term["interaction"])
    usage = decode_usage(interaction["usage"])
    stop_reason = stop_reason(interaction)

    {closes, steps} = close_open_steps(data.steps, term, config)

    data = %{
      data
      | steps: steps,
        usage: usage,
        stop_reason: stop_reason,
        interaction_id: Helpers.id(interaction["id"]),
        stopped?: true
    }

    events =
      closes ++
        [
          Helpers.event(
            :message_delta,
            nil,
            %StreamDelta.MessageDelta{stop_reason: stop_reason, usage: usage},
            term,
            config
          ),
          Helpers.event(:message_stop, nil, nil, term, config)
        ]

    {:ok, events, StreamState.new(__MODULE__, data)}
  end

  def decode_stream_event(%{"event_type" => "error"} = term, %Config{} = config, %StreamState{}) do
    {:error, decode_error(%{"error" => term["error"] || %{}}, config)}
  end

  def decode_stream_event(%{"error" => %{}} = term, %Config{} = config, %StreamState{}) do
    {:error, decode_error(term, config)}
  end

  # A frame this codec does not name still has to reach the caller: a new `event_type`, or
  # one spelled differently than the ones above, would otherwise vanish with no trace.
  def decode_stream_event(%{} = term, %Config{} = config, %StreamState{} = state) do
    {:ok, [raw_event(term, nil, term, config)], state}
  end

  def decode_stream_event(_term, _config, %StreamState{} = state), do: {:ok, [], state}

  defp start_event("function_call", index, step, term, config) do
    [
      Helpers.event(
        :tool_call_start,
        index,
        %StreamDelta.ToolCall{
          index: index,
          id: Helpers.id(step["id"] || step["call_id"]),
          name: Helpers.id(step["name"])
        },
        term,
        config
      )
    ]
  end

  defp start_event("thought", index, step, term, config) do
    [Helpers.event(:content_start, index, nil, term, config)] ++
      start_signature(step, index, term, config)
  end

  defp start_event(type, index, _step, term, config) when type in @content_steps,
    do: [Helpers.event(:content_start, index, nil, term, config)]

  defp start_event(_type, index, step, term, config), do: [raw_event(step, index, term, config)]

  # `content_start` carries no delta, so a signature that arrives with the step rides the
  # documented separate event: a `thinking_delta` whose `text` is `""`. Dropping it leaves
  # a thought that cannot be replayed, because `validate_request/2` then refuses the call
  # that follows it.
  defp start_signature(step, index, term, config) do
    case Helpers.id(step["signature"]) do
      nil ->
        []

      signature ->
        [
          Helpers.event(
            :thinking_delta,
            index,
            %StreamDelta.Thinking{text: "", signature: signature},
            term,
            config
          )
        ]
    end
  end

  defp raw_event(payload, index, term, config) do
    Helpers.event(:message_delta, index, %StreamDelta.Raw{data: payload}, term, config)
  end

  @impl true
  @spec finish_stream(StreamState.t(), Config.t()) ::
          {:ok, [LlmCall.StreamEvent.t()], StreamState.t()} | {:error, Error.t()}
  def finish_stream(%StreamState{} = state, %Config{} = _config) do
    # `interaction.completed` is the terminator, and it carries the usage, the stop
    # reason and the id. A stream that ended without it was cut short, so reporting it
    # as a finished turn would hand back a response with none of the three.
    if StreamState.data(state).stopped? do
      {:ok, [], state}
    else
      {:error, invalid_response("stream ended without interaction.completed")}
    end
  end

  # A block the endpoint never closed would reach the caller half-open. The assembler
  # finalises pending calls on `message_stop`, but a `content_stop` still has to arrive
  # for a content block, and a raw step opened no block to close.
  defp close_open_steps(steps, term, config) do
    events =
      steps
      |> Enum.sort()
      |> Enum.flat_map(fn {index, type} -> close_event(type, index, term, config) end)

    {events, %{}}
  end

  defp close_event("function_call", index, term, config) do
    [Helpers.event(:tool_call_stop, index, tool_call_delta(%{}, index, config), term, config)]
  end

  defp close_event(type, index, term, config) when type in @content_steps do
    [Helpers.event(:content_stop, index, nil, term, config)]
  end

  defp close_event(_type, _index, _term, _config), do: []

  defp delta_event(%{"type" => "text"} = delta, index, "model_output", term, config) do
    text = optional_text(delta["text"]) || ""
    Helpers.event(:text_delta, index, %StreamDelta.Text{text: text}, term, config)
  end

  defp delta_event(%{"type" => "thought_summary"} = delta, index, "thought", term, config) do
    text = thought_summary_text(delta["content"])

    Helpers.event(:thinking_delta, index, %StreamDelta.Thinking{text: text}, term, config)
  end

  defp delta_event(%{"type" => "thought_signature"} = delta, index, "thought", term, config) do
    signature = Helpers.id(delta["signature"])

    Helpers.event(
      :thinking_delta,
      index,
      %StreamDelta.Thinking{text: "", signature: signature},
      term,
      config
    )
  end

  defp delta_event(%{"type" => "arguments_delta"} = delta, index, "function_call", term, config) do
    call = %StreamDelta.ToolCall{
      index: index,
      id: Helpers.id(delta["id"]),
      name: Helpers.id(delta["name"]),
      arguments: optional_text(delta["arguments"])
    }

    Helpers.event(:tool_call_delta, index, call, term, config)
  end

  # A typed delta folds into a block the stream opened, so one whose index has no block —
  # or whose type is not that block's — would be folded into something it does not belong
  # to. Raw keeps the payload without claiming a block.
  defp delta_event(delta, index, _block, term, config), do: raw_event(delta, index, term, config)

  # The summary arrives as a content block rather than a bare string.
  defp thought_summary_text(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp thought_summary_text(_content), do: ""

  defp closing_delta(step, index, call, term, config) do
    if step["id"] || step["call_id"] || step["name"] do
      [Helpers.event(:tool_call_delta, index, call, term, config)]
    else
      []
    end
  end

  defp tool_call_delta(step, index, config) do
    %StreamDelta.ToolCall{
      index: index,
      id: Helpers.id(step["id"] || step["call_id"]),
      name: Helpers.id(step["name"]),
      arguments: arguments_text(step["arguments"], config)
    }
  end

  # A call delivered whole on `step.stop` carries its arguments as the object the
  # non-streaming decoder reads, and `StreamDelta.ToolCall.arguments` is the JSON text
  # the assembler parses back. Encoding here keeps one wire shape for both paths; a
  # value that will not encode is left out rather than sent as something unparsable.
  defp arguments_text(value, _config) when is_binary(value), do: value

  defp arguments_text(%{} = value, %Config{} = config) do
    case LlmCall.JSON.encode(config.json, value) do
      {:ok, json} -> json
      _other -> nil
    end
  end

  defp arguments_text(_value, _config), do: nil

  defp decode_usage(%{} = wire) do
    usage = %Usage{
      input_tokens: Helpers.token(wire["total_input_tokens"]),
      output_tokens: Helpers.token(wire["total_output_tokens"]),
      total_tokens: Helpers.token(wire["total_tokens"]),
      cache_read_tokens: Helpers.token(wire["total_cached_tokens"]),
      reasoning_tokens: Helpers.token(wire["total_thought_tokens"])
    }

    if usage == %Usage{}, do: nil, else: usage
  end

  defp decode_usage(_usage), do: nil

  defp stop_reason(%{"status" => "completed"}), do: :end_turn
  defp stop_reason(%{"status" => "requires_action"}), do: :tool_calls

  defp stop_reason(%{"status" => "incomplete"} = interaction) do
    incomplete_reason(interaction)
  end

  # A status this protocol does not name is not a finished turn: the interaction reported
  # something the three known statuses do not cover, and `:error` is the union's value for
  # a generation that failed. An absent status is not a verdict, so it stays unknown.
  defp stop_reason(%{"status" => status}) when is_binary(status), do: :error
  defp stop_reason(_interaction), do: :unknown

  # `incomplete_details.reason` is this endpoint's own vocabulary, which no document
  # pins down, so the families are the ones `generateContent`'s `finishReason` names.
  # A reason outside them is no verdict at all, which is what `:unknown` is for.
  defp incomplete_reason(interaction) do
    case Helpers.nested(interaction, ["incomplete_details", "reason"]) do
      reason when is_binary(reason) -> classify_incomplete(reason)
      _reason -> :unknown
    end
  end

  defp classify_incomplete(reason) do
    normalized = String.upcase(reason)

    cond do
      String.match?(reason, ~r/token|length/i) -> :max_tokens
      normalized in @content_filter_reasons -> :content_filter
      normalized in @failed_generation_reasons -> :error
      true -> :unknown
    end
  end

  defp map_or_empty(%{} = value), do: value
  defp map_or_empty(_value), do: %{}

  defp optional_text(value) when is_binary(value), do: value
  defp optional_text(_value), do: nil

  defp invalid_response(message) do
    %Error{kind: :invalid_response, message: "#{@codec}: " <> message}
  end

  defp details(error) do
    case error["details"] do
      details when is_list(details) -> Enum.filter(details, &is_map/1)
      _details -> []
    end
  end

  defp violations(error) do
    error
    |> details()
    |> Enum.flat_map(fn
      %{"violations" => violations} when is_list(violations) ->
        Enum.filter(violations, &is_map/1)

      _detail ->
        []
    end)
  end
end
