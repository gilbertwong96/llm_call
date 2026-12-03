defmodule LlmCall.Embedding.Dialect.OpenAI.Embeddings do
  @moduledoc """
  OpenAI Embeddings (`POST /v1/embeddings`).

  `purpose` is refused: OpenAI has no task-type field, and the adapter refuses a
  value the wire cannot express rather than dropping it. `dimensions` is
  forwarded, and `input` is one string or a list of strings.

  A response's `data[]` is sorted by `index` — the position in `data[]` when the
  provider omits one — so `embeddings` lines up with the request's `input`.
  Usage carries `prompt_tokens` and `total_tokens`; the other
  `LlmCall.Usage` counters do not appear on this endpoint.

  `encoding_format` is accepted only as `"float"` or `nil` (the provider
  default, which is omitted from the encoded body): `Vector.values` are floats,
  and the base64 form would need a decoder this codec does not have.
  """

  use LlmCall.Embedding.Dialect.Adapter, codec: :openai_embeddings, namespaces: [:openai]

  alias LlmCall.Embedding.Dialect.Helpers, as: EmbeddingHelpers

  @path "/v1/embeddings"
  @headers [{"content-type", "application/json"}]
  @reserved_keys ~w(model input dimensions)
  @retryable_codes ~w(rate_limit_exceeded rate_limit_error server_error overloaded_error timeout)

  @impl true
  @spec info() :: Codec.Info.t()
  def info do
    %Codec.Info{name: @codec, protocol: @codec, version: nil, ir_version: 1}
  end

  @impl true
  @spec capabilities(Request.t(), Config.t()) :: Capabilities.t()
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [], dimensions: true, batch: true, max_batch: nil}
  end

  @impl true
  @spec encode_embedding(Request.t(), Config.t()) ::
          {:ok, EncodedRequest.t()} | {:error, Error.t()}
  def encode_embedding(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config) do
      body =
        %{"model" => request.model, "input" => request.input}
        |> Helpers.maybe_put("dimensions", request.dimensions)
        |> Config.deep_merge(provider_options(request, config))
        |> drop_nil_encoding_format()

      {:ok, Helpers.post(@path, @headers, body)}
    end
  end

  @impl true
  @spec decode_embedding(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_embedding(%{"data" => [_ | _] = data} = payload, %Config{} = config)
      when is_list(data) do
    with {:ok, embeddings} <- decode_vectors(data),
         embeddings = Enum.sort_by(embeddings, & &1.index),
         :ok <- validate_indexes(embeddings) do
      {:ok,
       %Response{
         embeddings: embeddings,
         model: payload["model"],
         usage: decode_usage(payload["usage"]),
         raw: Helpers.capture_response(config, payload)
       }}
    end
  end

  def decode_embedding(%{"data" => []}, %Config{} = _config) do
    {:error, invalid_response("payload has an empty data list")}
  end

  def decode_embedding(_term, _config) do
    {:error, invalid_response("payload has no embedding data")}
  end

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(payload, %Config{} = config) do
    Helpers.decode_provider_error(payload, config, @codec, ["code", "type"], @retryable_codes)
  end

  defp decode_vectors(data) do
    data
    |> Enum.with_index()
    |> Helpers.map_ok(fn {entry, position} -> decode_vector(entry, position) end)
  end

  defp decode_vector(%{"embedding" => values} = entry, position)
       when is_list(values) and values != [] do
    if Enum.all?(values, &is_number/1) do
      index = Helpers.index(entry["index"]) || position
      {:ok, %Vector{values: Enum.map(values, &(&1 / 1)), index: index}}
    else
      {:error, invalid_response("embedding values must be numbers")}
    end
  end

  defp decode_vector(_entry, _position) do
    {:error, invalid_response("every data entry needs a non-empty embedding list")}
  end

  defp validate_indexes(embeddings) do
    indexes = Enum.map(embeddings, & &1.index)
    expected = Enum.to_list(0..(length(embeddings) - 1))

    if indexes == expected do
      :ok
    else
      {:error,
       invalid_response(
         "embedding indexes must be unique and run from 0, got: #{inspect(indexes)}"
       )}
    end
  end

  defp decode_usage(nil), do: nil

  defp decode_usage(%{} = usage) do
    %Usage{
      input_tokens: Helpers.token(usage["prompt_tokens"]),
      total_tokens: Helpers.token(usage["total_tokens"])
    }
  end

  defp decode_usage(_usage), do: nil

  defp validate_params(params), do: EmbeddingHelpers.validate_params(params, @codec)

  defp validate_provider_options(request, config) do
    options = provider_options(request, config)

    with :ok <- Helpers.validate_option_keys(options, @reserved_keys, @codec) do
      validate_encoding_format(options)
    end
  end

  defp validate_encoding_format(%{"encoding_format" => format}) when format in [nil, "float"],
    do: :ok

  defp validate_encoding_format(%{"encoding_format" => format}) do
    Helpers.error(
      @codec,
      "provider_options.encoding_format #{inspect(format)} is not supported; " <>
        "this codec decodes only float vectors"
    )
  end

  defp validate_encoding_format(_options), do: :ok

  defp drop_nil_encoding_format(%{"encoding_format" => nil} = body),
    do: Map.delete(body, "encoding_format")

  defp drop_nil_encoding_format(body), do: body

  defp provider_options(request, config),
    do: EmbeddingHelpers.provider_options(request, config, :openai)

  defp invalid_response(message), do: EmbeddingHelpers.invalid_response(@codec, message)
end
