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
  `:model_not_on_plan`, and `:reauthentication_required`. An ordinary per-minute
  `429` keeps the generic envelope, with no `reason` and `retryable?: true`.

  Auth is the caller's: the access token is an OAuth bearer, and `headers:` on the
  client is where it goes. DPoP proofs are not minted here.
  """

  use LlmCall.Dialect.Adapter, codec: :gemini_interactions, encode: false

  @api_version "v1beta"
  @path "/v1beta/interactions:createPerUserQuota"
  @json_headers [{"content-type", "application/json"}]
  @sse_headers [{"accept", "text/event-stream"}]

  @reserved_keys ~w(model store stream system_instruction tools generation_config input)

  @retryable_codes ~w(RESOURCE_EXHAUSTED UNAVAILABLE INTERNAL DEADLINE_EXCEEDED)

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
      builtin_tools: :passthrough,
      parallel_tool_calls: true,
      tool_choice: true,
      structured_output: :none,
      modalities: [:text, :image],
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
    with :ok <- validate_messages(request.messages),
         :ok <- Helpers.validate_modalities(request.modalities, [:text, :image], @codec),
         :ok <- validate_provider_options(request.provider_options, config) do
      :ok
    end
  end

  defp validate_messages([]) do
    Helpers.error(@codec, "a request needs at least one message")
  end

  defp validate_messages(messages) when is_list(messages), do: :ok

  defp validate_provider_options(options, %Config{}) do
    with :ok <- Helpers.validate_options(options, @codec, "provider_options"),
         nil <- Enum.find(Map.keys(options), &Helpers.reserved_key?(&1, @reserved_keys)) do
      validate_known_options(Map.keys(options))
    else
      key when is_binary(key) or is_atom(key) ->
        Helpers.error(@codec, "provider option #{inspect(key)} is a wire key")

      {:error, %Error{}} = error ->
        error
    end
  end

  defp validate_known_options([]), do: :ok

  defp validate_known_options([key | _rest]) do
    Helpers.error(@codec, "provider option #{inspect(key)} is not supported")
  end

  defp headers(%Request{stream: true}), do: @json_headers ++ @sse_headers
  defp headers(%Request{}), do: @json_headers

  defp body(%Request{} = request, %Config{}) do
    {:ok,
     %{
       "model" => request.model,
       "store" => false,
       "stream" => request.stream
     }}
  end

  @impl true
  @spec decode_response(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_response(_payload, %Config{}) do
    Helpers.error(@codec, "the interactions response decoder is not implemented")
  end

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(payload, %Config{} = config) do
    Helpers.decode_provider_error(payload, config, @codec, ["status"], @retryable_codes)
  end
end
