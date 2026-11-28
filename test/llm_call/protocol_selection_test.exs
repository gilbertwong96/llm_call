defmodule LlmCall.ProtocolSelectionTest do
  # Not async: it inspects the shared pools.
  use ExUnit.Case, async: false

  alias LlmCall.Application
  alias LlmCall.TestHTTPServer, as: TestHTTP

  defmodule NoPoolProvider do
    @moduledoc "A provider that declares no pool, so the scheme decides."

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake]
  end

  setup do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    :ok
  end

  test "a plaintext base_url is served by the HTTP/1 pool with no configuration" do
    # This is what makes `http://localhost:11434` (Ollama) work out of the box. curl does
    # the same thing: over `http://` it speaks HTTP/1.1. HTTP/2 over plaintext is h2c — Mint
    # assumes prior knowledge and sends `PRI * HTTP/2.0` — so an HTTP/1 server cannot
    # answer it, and the scheme is therefore the whole rule.
    client = NoPoolProvider.client(api_key: "k", base_url: TestHTTP.url())
    assert client.http_opts[:name] == Application.h1_pool_name()

    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"ok":true})}})
    {:ok, encoded} = LlmCall.encode(LlmCall.Dialect.OpenAI.Chat, request())

    assert {:ok, %{status: 200}} = LlmCall.execute(client, encoded)
  end

  test "a plaintext stream works too, which is what the suite relies on" do
    client = NoPoolProvider.client(api_key: "k", base_url: TestHTTP.url())

    TestHTTP.put_events([
      {:data, "data: " <> ~s({"choices":[{"index":0,"delta":{"content":"a"}}]}) <> "\n\n"},
      {:data, "data: " <> "[" <> "DONE" <> "]" <> "\n\n"}
    ])

    assert {:ok, stream} = LlmCall.stream(client, request())
    assert [_ | _] = Enum.to_list(stream)
  end

  test "an https base_url is served by the HTTP/2 pool" do
    client = NoPoolProvider.client(api_key: "k", base_url: "https://api.example.test")
    assert client.http_opts[:name] == Application.h2_pool_name()
  end

  test "an explicit pool name is never replaced" do
    name = :"llm_call_selection_#{System.unique_integer([:positive])}"
    start_supervised!({Finch, name: name, pools: %{default: Application.h1_pool_opts()}})

    client =
      NoPoolProvider.client(
        api_key: "k",
        base_url: "https://api.example.test",
        http_opts: [name: name]
      )

    assert client.http_opts[:name] == name
  end

  defp request do
    %LlmCall.Request{
      model: "m",
      messages: [%LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: "x"}]}]
    }
  end
end
