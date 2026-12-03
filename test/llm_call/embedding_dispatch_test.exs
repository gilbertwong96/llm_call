defmodule LlmCall.EmbeddingDispatchTest.EmbeddingCodec do
  @moduledoc """
  Embedding codec fake for the dispatch tests.

  It reads usage from the payload, so a test can choose whether the provider
  reported token counts, and it applies `capture_raw` like a real codec.
  """

  use LlmCall.Embedding.Dialect.Adapter, codec: :dispatch_embedding, namespaces: []

  @impl true
  @spec info() :: Codec.Info.t()
  def info do
    %Codec.Info{
      name: :dispatch_embedding,
      protocol: :dispatch_embedding,
      version: nil,
      ir_version: 1
    }
  end

  @impl true
  @spec capabilities(Request.t(), Config.t()) :: Capabilities.t()
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [], dimensions: false, batch: true, max_batch: nil}
  end

  @impl true
  @spec encode_embedding(Request.t(), Config.t()) ::
          {:ok, EncodedRequest.t()} | {:error, Error.t()}
  def encode_embedding(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config) do
      {:ok,
       %EncodedRequest{
         path: "/fake/embeddings",
         body: %{"model" => request.model, "input" => request.input}
       }}
    end
  end

  @impl true
  @spec decode_embedding(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_embedding(%{"embeddings" => vectors} = payload, %Config{} = config)
      when is_list(vectors) do
    embeddings =
      vectors
      |> Enum.with_index()
      |> Enum.map(fn {values, index} -> %Vector{values: values, index: index} end)

    {:ok,
     %Response{
       embeddings: embeddings,
       usage: usage(payload),
       raw: if(config.capture_raw == :none, do: nil, else: payload)
     }}
  end

  def decode_embedding(_term, _config) do
    {:error, %Error{kind: :invalid_response, message: "dispatch_embedding: no embeddings"}}
  end

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(term, %Config{}) do
    %Error{kind: :provider, message: "dispatch_embedding: #{inspect(term)}"}
  end

  @spec validate_params(map()) :: :ok | {:error, Error.t()}
  def validate_params(_params), do: :ok

  @spec validate_provider_options(Request.t(), Config.t()) :: :ok | {:error, Error.t()}
  def validate_provider_options(%Request{}, %Config{}), do: :ok

  @spec usage(map()) :: Usage.t() | nil
  defp usage(%{"usage" => %{"input_tokens" => input, "total_tokens" => total}}) do
    %Usage{input_tokens: input, total_tokens: total}
  end

  defp usage(_payload), do: nil
end

defmodule LlmCall.EmbeddingDispatchTest.Provider do
  @moduledoc """
  One codec per family, so a wrong-family codec in a test is a declared one.
  """

  use LlmCall.Provider,
    base_url: "https://embedding.example.test",
    auth: :none,
    codecs: [
      chat: LlmCall.TestCodec.Fake,
      embeddings: LlmCall.EmbeddingDispatchTest.EmbeddingCodec
    ],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

defmodule LlmCall.EmbeddingDispatchTest do
  # The telemetry handler is global to the node; it forwards only the events whose
  # `model` this test named, the same guard `LlmCall.TelemetryTest` uses.
  use ExUnit.Case, async: true

  alias LlmCall.{Config, Content, Error, Message}
  alias LlmCall.Embedding.{Capabilities, Response, Vector}
  alias LlmCall.Embedding.Request, as: EmbeddingRequest
  alias LlmCall.EmbeddingDispatchTest.{EmbeddingCodec, Provider}
  alias LlmCall.TestHTTPServer, as: TestHTTP

  @events [
    [:llm_call, :request, :start],
    [:llm_call, :request, :stop]
  ]

  setup do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    :ok
  end

  defp client,
    do: Provider.client(base_url: TestHTTP.url(), http_opts: [name: LlmCall.TestProvider.Finch])

  defp embedding_request(overrides \\ []),
    do: struct(%EmbeddingRequest{model: "fake-embedding-1", input: "hello"}, overrides)

  defp chat_request,
    do: %LlmCall.Request{
      model: "fake-1",
      messages: [%Message{role: :user, content: [%Content.Text{text: "hi"}]}]
    }

  defp attach(model) do
    handler = {__MODULE__, make_ref()}
    :telemetry.attach_many(handler, @events, &__MODULE__.handle_event/4, {self(), model})
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  @doc false
  def handle_event(event, measurements, metadata, {test, model}) do
    if metadata[:model] == model,
      do: send(test, {:telemetry, event, measurements, metadata})
  end

  defp emitted(acc \\ []) do
    receive do
      {:telemetry, event, measurements, metadata} ->
        emitted([{event, measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "embed/3 requires codec:, like media" do
    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.embed(client(), embedding_request())

    assert message == "an embedding call requires codec: (for example codec: :embeddings)"
    assert TestHTTP.requests() == []
  end

  test "embed/3 rejects a chat codec instead of raising" do
    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.embed(client(), embedding_request(), codec: :chat)

    assert message =~ "does not export encode_embedding/2"
    assert TestHTTP.requests() == []
  end

  test "complete/3 rejects an embedding codec instead of raising" do
    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(client(), chat_request(), codec: :embeddings)

    assert message =~ "does not export encode_request/2"
    assert TestHTTP.requests() == []
  end

  test "embed/3 emits token measurements from Embedding.Response" do
    model = "telemetry-embedding"
    attach(model)

    TestHTTP.put_response(
      {:ok,
       %{
         status: 200,
         headers: [],
         body: ~s({"embeddings":[[0.1,0.2]],"usage":{"input_tokens":7,"total_tokens":7}})
       }}
    )

    assert {:ok, %Response{embeddings: [%Vector{values: [0.1, 0.2], index: 0}]}} =
             LlmCall.embed(client(), embedding_request(model: model), codec: :embeddings)

    assert [
             {[:llm_call, :request, :start], start_measurements, start_metadata},
             {[:llm_call, :request, :stop], stop_measurements, stop_metadata}
           ] = emitted()

    assert is_integer(start_measurements.system_time)

    assert %{operation: :embed, provider: Provider, codec: EmbeddingCodec, model: ^model} =
             start_metadata

    assert %{input_tokens: 7, total_tokens: 7} = stop_measurements
    assert %{outcome: :ok} = stop_metadata
  end

  test "embed/3 emits no measurements when the codec returns no usage" do
    model = "telemetry-embedding-no-usage"
    attach(model)

    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"embeddings":[[0.1]]})}})

    assert {:ok, %Response{usage: nil}} =
             LlmCall.embed(client(), embedding_request(model: model), codec: :embeddings)

    assert [
             {[:llm_call, :request, :start], _start_measurements, _start_metadata},
             {[:llm_call, :request, :stop], measurements, metadata}
           ] = emitted()

    assert metadata.outcome == :ok
    refute Map.has_key?(measurements, :input_tokens)
  end

  test "the tier-2 functions delegate to the embedding codec" do
    assert {:ok, %LlmCall.EncodedRequest{path: "/fake/embeddings"}} =
             LlmCall.encode_embedding(EmbeddingCodec, embedding_request(), %Config{})

    assert {:ok, %Response{embeddings: [%Vector{values: [0.1, 0.2], index: 0}], usage: nil}} =
             LlmCall.decode_embedding(EmbeddingCodec, %{"embeddings" => [[0.1, 0.2]]}, %Config{})

    assert :ok = LlmCall.validate_embedding(EmbeddingCodec, embedding_request(), %Config{})

    assert {:ok, %Capabilities{batch: true, max_batch: nil}} =
             LlmCall.embedding_capabilities(EmbeddingCodec, embedding_request(), %Config{})
  end
end
