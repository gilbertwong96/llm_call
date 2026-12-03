defmodule LlmCall.Embedding.Dialect.Bedrock.InvokeModel do
  @moduledoc """
  Bedrock's `InvokeModel` API for text embeddings (`POST /model/{modelId}/invoke`).

  `InvokeModel` is Bedrock's per-model surface: the body is the model's own JSON,
  so this codec speaks the Titan Text Embeddings body — `inputText`, and
  `dimensions` where the model takes one. `input` is one string: Titan embeds one
  text per call, so a list of two or more is refused by `batch: false`, while
  `["one"]` is accepted as that one string.

  A model ID is one path segment: Bedrock IDs carry `:`, and an inference-profile
  ARN carries `/` as well, so the ID is percent-encoded here and signed verbatim
  by the transport. The codec adds no credential header of its own; signing comes
  from the provider's `{:sigv4, …}` auth declaration.

  `dimensions` is forwarded as given. Titan V2 serves 512 and 1024, but which sizes
  a model offers is that model's answer, not the protocol's: capabilities say the
  endpoint can carry `dimensions` at all, and a size Titan does not serve is a
  provider error.

  `purpose` is refused: the wire has no task-type field, and the adapter refuses a
  value the wire cannot express rather than dropping it.

  `provider_options.bedrock` merges into the top level of the body, so a Titan
  field this codec does not name, such as `normalize`, is reachable; `inputText`
  and `dimensions` are reserved, because the codec owns them.

  Usage is `inputTextTokenCount`, which covers the whole request, so it fills both
  `input_tokens` and `total_tokens`. An error body is `{"message": …}`, and
  `x-amzn-ErrorType` is a response header, which a codec never sees, so a decoded
  error carries no code.
  """

  use LlmCall.Embedding.Dialect.Adapter, codec: :bedrock_embeddings, namespaces: [:bedrock]

  alias LlmCall.Embedding.Dialect.Helpers, as: EmbeddingHelpers

  @headers [{"content-type", "application/json"}]
  @reserved_keys ~w(inputtext dimensions)

  @impl true
  @spec info() :: Codec.Info.t()
  def info do
    %Codec.Info{name: @codec, protocol: @codec, version: nil, ir_version: 1}
  end

  @impl true
  @spec capabilities(Request.t(), Config.t()) :: Capabilities.t()
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [], dimensions: true, batch: false, max_batch: nil}
  end

  @impl true
  @spec encode_embedding(Request.t(), Config.t()) ::
          {:ok, EncodedRequest.t()} | {:error, Error.t()}
  def encode_embedding(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config) do
      body =
        %{"inputText" => single_input(request.input)}
        |> Helpers.maybe_put("dimensions", request.dimensions)
        |> Config.deep_merge(provider_options(request, config))

      {:ok, Helpers.post(path(request.model), @headers, body)}
    end
  end

  @impl true
  @spec decode_embedding(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_embedding(%{"embedding" => []}, %Config{} = _config) do
    {:error, invalid_response("embedding needs a non-empty values list")}
  end

  def decode_embedding(%{"embedding" => values} = payload, %Config{} = config)
      when is_list(values) do
    with :ok <- validate_values(values) do
      {:ok,
       %Response{
         embeddings: [%Vector{values: Enum.map(values, &(&1 / 1)), index: 0}],
         model: nil,
         usage: decode_usage(payload["inputTextTokenCount"]),
         raw: Helpers.capture_response(config, payload)
       }}
    end
  end

  def decode_embedding(%{"embedding" => _values}, %Config{} = _config) do
    {:error, invalid_response("embedding must be a list of numbers")}
  end

  def decode_embedding(_term, _config) do
    {:error, invalid_response("payload has no embedding")}
  end

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(payload, %Config{} = config),
    do: Helpers.decode_bedrock_error(payload, config, @codec)

  defp path(model), do: "/model/" <> EmbeddingHelpers.encode_model(model) <> "/invoke"

  defp single_input([text]), do: text
  defp single_input(text) when is_binary(text), do: text

  defp validate_values(values) do
    if Enum.all?(values, &is_number/1),
      do: :ok,
      else: {:error, invalid_response("embedding values must be numbers")}
  end

  defp decode_usage(count) when is_integer(count) and count >= 0 do
    %Usage{input_tokens: count, total_tokens: count}
  end

  defp decode_usage(_count), do: nil

  defp validate_params(params), do: EmbeddingHelpers.validate_params(params, @codec)

  defp validate_provider_options(request, config) do
    Helpers.validate_option_keys(provider_options(request, config), @reserved_keys, @codec)
  end

  defp provider_options(request, config),
    do: EmbeddingHelpers.provider_options(request, config, :bedrock)

  defp invalid_response(message), do: EmbeddingHelpers.invalid_response(@codec, message)
end
