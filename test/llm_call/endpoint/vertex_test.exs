defmodule LlmCall.Endpoint.VertexTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Config, Content, Error, Message, Request}
  alias LlmCall.Dialect.Gemini.GenerateContent
  alias LlmCall.Embedding.Dialect.Gemini.BatchEmbedContents
  alias LlmCall.Embedding.Request, as: EmbeddingRequest
  alias LlmCall.Endpoint.Vertex
  alias LlmCall.Media.Dialect.Gemini.Predict
  alias LlmCall.Media.Request, as: MediaRequest
  alias LlmCall.TestHTTPServer, as: TestHTTP

  defp location_url(location), do: Vertex.base_url(location)

  test "the host carries the location" do
    assert location_url("us-central1") == "https://us-central1-aiplatform.googleapis.com"
    assert location_url("europe-west4") == "https://europe-west4-aiplatform.googleapis.com"
  end

  test "the global location has no prefix" do
    assert location_url("global") == "https://aiplatform.googleapis.com"
  end

  test "the multi-region locations have their own host" do
    assert location_url("us") == "https://aiplatform.us.rep.googleapis.com"
    assert location_url("eu") == "https://aiplatform.eu.rep.googleapis.com"
  end

  test "a location that is not a host label is refused" do
    for bad <- ["", "us-central1/../x", "US-CENTRAL1", :global, nil] do
      assert_raise ArgumentError, ~r/:location/, fn -> location_url(bad) end
    end
  end

  test "a project that is not a path segment is refused" do
    for bad <- ["", "a/b", nil] do
      assert_raise ArgumentError, ~r/:project/, fn ->
        Vertex.path(project: bad, location: "us-central1")
      end
    end
  end

  test "every Gemini codec's path lands on Vertex" do
    rewrite = Vertex.path(project: "p", location: "us-central1")
    config = %Config{}

    chat =
      struct(%Request{
        model: "gemini-3-pro",
        messages: [%Message{role: :user, content: [%Content.Text{text: "hi"}]}]
      })

    assert {:ok, encoded} = GenerateContent.encode_request(chat, config)

    assert rewrite.(encoded.path) ==
             "/v1/projects/p/locations/us-central1/publishers/google/models/" <>
               "gemini-3-pro:generateContent"

    assert {:ok, streaming} = GenerateContent.encode_request(%{chat | stream: true}, config)

    assert rewrite.(streaming.path) ==
             "/v1/projects/p/locations/us-central1/publishers/google/models/" <>
               "gemini-3-pro:streamGenerateContent"

    image = %MediaRequest{modality: :image, model: "imagen-4.0-generate-001", prompt: "a cat"}
    assert {:ok, encoded} = Predict.encode_submit(image, config)

    assert rewrite.(encoded.path) ==
             "/v1/projects/p/locations/us-central1/publishers/google/models/" <>
               "imagen-4.0-generate-001:predict"

    embedding = %EmbeddingRequest{model: "text-embedding-004", input: "hi"}
    assert {:ok, encoded} = BatchEmbedContents.encode_embedding(embedding, config)

    assert rewrite.(encoded.path) ==
             "/v1/projects/p/locations/us-central1/publishers/google/models/" <>
               "text-embedding-004:batchEmbedContents"
  end

  test "a path that is not a Gemini path is refused" do
    rewrite = Vertex.path(project: "p", location: "global")

    assert_raise ArgumentError, ~r/not a Gemini path/, fn -> rewrite.("/v1/chat/completions") end
  end

  test "client_options/1 carries the host and the rewrite, with the location written once" do
    opts = Vertex.client_options(project: "p", location: "global")

    assert opts[:base_url] == "https://aiplatform.googleapis.com"
    assert is_function(opts[:paths], 1)

    assert opts[:paths].("/v1beta/models/m:generateContent") ==
             "/v1/projects/p/locations/global/publishers/google/models/m:generateContent"
  end

  test "a Gemini client sends the Vertex path" do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    TestHTTP.put_events([{:status, 200}, {:data, "data: {}\n\n"}, {:data, "data: [DONE]\n\n"}])

    defmodule GeminiProvider do
      @moduledoc false

      use LlmCall.Provider,
        base_url: "https://api.example.test",
        auth: :none,
        codecs: [chat: LlmCall.Dialect.Gemini.GenerateContent],
        http_opts: [name: LlmCall.TestProvider.Finch]
    end

    client =
      GeminiProvider.client(
        Keyword.put(
          Vertex.client_options(project: "p", location: "us-central1"),
          :base_url,
          TestHTTP.url()
        )
      )

    request = %Request{
      model: "m",
      messages: [%Message{role: :user, content: [%Content.Text{text: "hi"}]}]
    }

    assert {:ok, stream} = LlmCall.stream(client, request)
    _ = Enum.to_list(stream)

    assert [sent] = TestHTTP.requests()

    assert sent.path ==
             "/v1/projects/p/locations/us-central1/publishers/google/models/" <>
               "m:streamGenerateContent?alt=sse"
  end

  test "a failed rewrite is a validation error, not a crash" do
    client = %LlmCall.Client{
      provider: LlmCall.TestProvider,
      codecs: %{chat: LlmCall.TestCodec.Fake},
      base_url: "https://api.example.test",
      headers: [],
      http_opts: [],
      timeout: 1_000,
      config: %Config{},
      paths: fn _ -> nil end
    }

    assert {:error, %Error{kind: :validation}} =
             LlmCall.execute(client, %LlmCall.EncodedRequest{})
  end
end
