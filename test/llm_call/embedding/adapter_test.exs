defmodule LlmCall.TestCodec.FakeEmbedding do
  @moduledoc """
  Batching embedding codec fake, used to exercise the shared adapter pipeline.
  """

  use LlmCall.Embedding.Dialect.Adapter, codec: :fake_embedding, namespaces: [:openai]

  @impl true
  @spec info() :: Codec.Info.t()
  def info do
    %Codec.Info{name: :fake_embedding, protocol: :fake_embedding, version: nil, ir_version: 1}
  end

  @impl true
  @spec capabilities(Request.t(), Config.t()) :: Capabilities.t()
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [:document, :query], dimensions: true, batch: true, max_batch: 2}
  end

  @impl true
  @spec encode_embedding(Request.t(), Config.t()) ::
          {:ok, EncodedRequest.t()} | {:error, Error.t()}
  def encode_embedding(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config) do
      body = %{"model" => request.model, "input" => request.input}

      {:ok, %EncodedRequest{path: "/fake/embeddings", body: body}}
    end
  end

  @impl true
  @spec decode_embedding(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_embedding(%{"embeddings" => values}, %Config{}) when is_list(values) do
    embeddings =
      values
      |> Enum.with_index()
      |> Enum.map(fn {values, index} -> %Vector{values: values, index: index} end)

    {:ok, %Response{embeddings: embeddings}}
  end

  def decode_embedding(_term, _config) do
    {:error, %Error{kind: :invalid_response, message: "fake_embedding: no embeddings"}}
  end

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(term, %Config{}) do
    %Error{kind: :provider, message: "fake_embedding: #{inspect(term)}"}
  end

  @spec validate_params(map()) :: :ok | {:error, Error.t()}
  def validate_params(%{unsupported: value}) when not is_nil(value) do
    Helpers.error(@codec, "params unsupported is not supported")
  end

  def validate_params(_params), do: :ok

  @spec validate_provider_options(Request.t(), Config.t()) :: :ok | {:error, Error.t()}
  def validate_provider_options(%Request{provider_options: options}, %Config{}) do
    options
    |> Map.get(:openai, %{})
    |> Helpers.validate_option_keys(~w(model input dimensions), @codec)
  end
end

defmodule LlmCall.TestCodec.FakeEmbeddingSingle do
  @moduledoc """
  Embedding codec fake that declares no batching, purpose, or dimensions support.
  """

  use LlmCall.Embedding.Dialect.Adapter, codec: :fake_embedding_single, namespaces: [:openai]

  @impl true
  @spec info() :: Codec.Info.t()
  def info do
    %Codec.Info{
      name: :fake_embedding_single,
      protocol: :fake_embedding_single,
      version: nil,
      ir_version: 1
    }
  end

  @impl true
  @spec capabilities(Request.t(), Config.t()) :: Capabilities.t()
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [], dimensions: false, batch: false, max_batch: nil}
  end

  @impl true
  @spec encode_embedding(Request.t(), Config.t()) ::
          {:ok, EncodedRequest.t()} | {:error, Error.t()}
  def encode_embedding(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config) do
      {:ok, %EncodedRequest{path: "/fake/embeddings", body: %{"model" => request.model}}}
    end
  end

  @impl true
  @spec decode_embedding(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_embedding(%{"embedding" => values}, %Config{}) when is_list(values) do
    {:ok, %Response{embeddings: [%Vector{values: values, index: 0}]}}
  end

  def decode_embedding(_term, _config) do
    {:error, %Error{kind: :invalid_response, message: "fake_embedding_single: no embedding"}}
  end

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(term, %Config{}) do
    %Error{kind: :provider, message: "fake_embedding_single: #{inspect(term)}"}
  end

  @spec validate_params(map()) :: :ok | {:error, Error.t()}
  def validate_params(_params), do: :ok

  @spec validate_provider_options(Request.t(), Config.t()) :: :ok | {:error, Error.t()}
  def validate_provider_options(%Request{}, %Config{}), do: :ok
end

defmodule LlmCall.Embedding.AdapterTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Config, Error}
  alias LlmCall.Embedding.{Capabilities, Request}
  alias LlmCall.Embedding.Dialect.Adapter
  alias LlmCall.TestCodec.{FakeEmbedding, FakeEmbeddingSingle}

  defp request(overrides \\ []) do
    struct(%Request{model: "text-embedding-3-small", input: "hello"}, overrides)
  end

  test "a namespace outside the declaration is a validation error" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(request(provider_options: %{voyage: %{}}), %Config{})

    assert message =~ "voyage"
    assert message =~ "is not used by this codec"
  end

  test "default_provider_options with an undeclared namespace is not fatal" do
    config = %Config{default_provider_options: %{voyage: %{}, openai: %{}}}

    assert :ok = FakeEmbedding.validate_request(request(), config)
  end

  test "model: nil is a validation error naming model" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(request(model: nil), %Config{})

    assert message =~ "model"
  end

  test "a non-string model is a validation error naming model" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(request(model: 123), %Config{})

    assert message =~ "model"
  end

  test "a model id containing a colon is accepted" do
    assert :ok =
             FakeEmbedding.validate_request(
               request(model: "amazon.titan-embed-text-v2:0"),
               %Config{}
             )
  end

  test "input: [] is a validation error naming input" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(request(input: []), %Config{})

    assert message =~ "input"
  end

  test "input: \"\" is a validation error naming input" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(request(input: ""), %Config{})

    assert message =~ "input"
  end

  test "a list containing an empty string is a validation error naming input" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(request(input: ["a", ""]), %Config{})

    assert message =~ "input"
  end

  test "input that is neither a string nor a list of strings is a validation error" do
    for input <- [nil, 123, ["a", 1]] do
      assert {:error, %Error{kind: :validation, message: message}} =
               FakeEmbedding.validate_request(request(input: input), %Config{})

      assert message =~ "input"
    end
  end

  test "input longer than max_batch is a validation error naming input" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(request(input: ["a", "b", "c"]), %Config{})

    assert message =~ "input"
    assert message =~ "at most 2"
  end

  test "input within max_batch is accepted" do
    assert :ok = FakeEmbedding.validate_request(request(input: ["a", "b"]), %Config{})
  end

  test "a batch is accepted when the codec declares no max_batch" do
    capabilities = %Capabilities{batch: true, max_batch: nil}

    assert :ok =
             Adapter.validate_embedding_request(
               request(input: ["a", "b"]),
               capabilities,
               :fake_embedding
             )
  end

  test ~s(input: ["a", "b"] with batch: false is a validation error) do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbeddingSingle.validate_request(request(input: ["a", "b"]), %Config{})

    assert message =~ "input"
  end

  test "input: [\"a\"] with batch: false is accepted by validate_request/2" do
    assert :ok = FakeEmbeddingSingle.validate_request(request(input: ["a"]), %Config{})
  end

  test "purpose: :document with purpose: [] is a validation error naming purpose" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbeddingSingle.validate_request(request(purpose: :document), %Config{})

    assert message =~ "purpose"
  end

  test "dimensions: 512 with dimensions: false is a validation error naming dimensions" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbeddingSingle.validate_request(request(dimensions: 512), %Config{})

    assert message =~ "dimensions"
  end

  test "a non-positive dimensions value is a validation error naming dimensions" do
    for dimensions <- [0, -1] do
      assert {:error, %Error{kind: :validation, message: message}} =
               FakeEmbeddingSingle.validate_request(request(dimensions: dimensions), %Config{})

      assert message =~ "dimensions"
      assert message =~ "positive integer"
    end
  end

  test "a non-integer dimensions value is a validation error naming dimensions" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbeddingSingle.validate_request(request(dimensions: "512"), %Config{})

    assert message =~ "dimensions"
    assert message =~ "positive integer"
  end

  test "dimensions within the declared capability is accepted" do
    assert :ok = FakeEmbedding.validate_request(request(dimensions: 256), %Config{})
  end

  test "the codec's own params check runs before the family checks" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(
               request(params: %{unsupported: 1}, input: []),
               %Config{}
             )

    assert message =~ "params"
  end

  test "the codec's own provider-options check runs before the family checks" do
    assert {:error, %Error{kind: :validation, message: message}} =
             FakeEmbedding.validate_request(
               request(provider_options: %{openai: %{"model" => "x"}}, input: []),
               %Config{}
             )

    assert message =~ "canonical field"
  end
end
