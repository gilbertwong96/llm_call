defmodule LlmCall.PathsTest do
  use ExUnit.Case, async: false

  alias LlmCall.{Client, Content, EncodedRequest, Message, Request}
  alias LlmCall.TestHTTPServer, as: TestHTTP

  defmodule Declaring do
    @moduledoc false

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :none,
      paths: %{"/fake" => "/declared"},
      codecs: [chat: LlmCall.TestCodec.Fake],
      http_opts: [name: LlmCall.TestProvider.Finch]
  end

  defmodule TwoFamilies do
    @moduledoc false

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :none,
      codecs: [chat: LlmCall.TestCodec.Fake, images: LlmCall.Media.Dialect.OpenAI.Images],
      http_opts: [name: LlmCall.TestProvider.Finch]
  end

  defmodule Gemini do
    @moduledoc false

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :none,
      codecs: [chat: LlmCall.Dialect.Gemini.GenerateContent],
      http_opts: [name: LlmCall.TestProvider.Finch]
  end

  setup do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    :ok
  end

  defp client(opts) do
    Declaring.client(
      Keyword.merge(
        [base_url: TestHTTP.url(), http_opts: [name: LlmCall.TestProvider.Finch]],
        opts
      )
    )
  end

  defp request do
    %Request{model: "m", messages: [%Message{role: :user, content: [%Content.Text{text: "x"}]}]}
  end

  test "a declared paths map reaches the client" do
    assert %Client{paths: %{"/fake" => "/declared"}} = Declaring.client()
  end

  test "a client paths option merges over the declaration on the same key" do
    client = Declaring.client(paths: %{"/fake" => "/mine", "/other" => "/x"})

    assert client.paths == %{"/fake" => "/mine", "/other" => "/x"}
  end

  test "paths defaults to an empty map" do
    assert LlmCall.TestProvider.client(api_key: "k").paths == %{}
  end

  test "a malformed paths option is rejected at build time" do
    for paths <- [
          :bad,
          ["/fake"],
          %{fake: "/x"},
          %{"/fake" => :nope},
          %{"/fake" => "no-slash"},
          %{"/fake" => "/x?y=1"},
          %{"/fake" => "/x#frag"},
          %{"/fake" => ""}
        ] do
      assert_raise ArgumentError, ~r/:paths/, fn -> Declaring.client(paths: paths) end
    end
  end

  test "a malformed paths declaration is rejected at use time" do
    assert_raise ArgumentError, ~r/:paths/, fn ->
      Code.compile_string("""
      defmodule LlmCall.TestCodec.BadPaths do
        @moduledoc false
        use LlmCall.Provider,
          base_url: "https://x.test",
          auth: :none,
          paths: %{"/fake" => "no-slash"},
          codecs: [chat: LlmCall.TestCodec.Fake]
      end
      """)
    end
  end

  test "a listed path replaces the codec path" do
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"text":"pong"})}})

    assert {:ok, _response} =
             LlmCall.complete(client(paths: %{"/fake" => "/chat/completions"}), request())

    assert [sent] = TestHTTP.requests()
    assert sent.path == "/chat/completions"
  end

  test "the base URL prefix still comes first" do
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"text":"pong"})}})

    client =
      client(
        base_url: TestHTTP.url() <> "/api/paas/v4",
        paths: %{"/fake" => "/chat/completions"}
      )

    assert {:ok, _response} = LlmCall.complete(client, request())
    assert [sent] = TestHTTP.requests()
    assert sent.path == "/api/paas/v4/chat/completions"
  end

  test "a path the client does not list is unchanged" do
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"text":"pong"})}})

    client =
      LlmCall.TestProvider.client(
        api_key: "k",
        base_url: TestHTTP.url(),
        http_opts: [name: LlmCall.TestProvider.Finch],
        paths: %{"/other" => "/x"}
      )

    assert {:ok, _response} = LlmCall.complete(client, request())
    assert [sent] = TestHTTP.requests()
    assert sent.path == "/fake"
  end

  test "a codec path the client names does not swallow the variant it does not" do
    TestHTTP.put_events([{:status, 200}, {:data, "data: {}\n\n"}, {:data, "data: [DONE]\n\n"}])

    client =
      Gemini.client(
        base_url: TestHTTP.url(),
        paths: %{"/v1beta/models/m:generateContent" => "/v4/generate"}
      )

    assert {:ok, stream} = LlmCall.stream(client, request())
    _ = Enum.to_list(stream)

    assert [sent] = TestHTTP.requests()
    assert sent.path == "/v1beta/models/m:streamGenerateContent?alt=sse"
  end

  test "an override for one family does not touch another" do
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"data":[]})}})

    client =
      TwoFamilies.client(
        base_url: TestHTTP.url(),
        paths: %{"/fake" => "/chat/completions"}
      )

    encoded = %EncodedRequest{method: :post, path: "/v1/images/generations", body: %{}}

    assert {:ok, _response} = LlmCall.execute(client, encoded)
    assert [sent] = TestHTTP.requests()
    assert sent.path == "/v1/images/generations"
  end

  test "a paths function rewrites the path the codec encoded" do
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"text":"pong"})}})

    client =
      client(
        paths: fn
          "/fake" -> "/rewritten"
          other -> other
        end
      )

    assert {:ok, _response} = LlmCall.complete(client, request())
    assert [sent] = TestHTTP.requests()
    assert sent.path == "/rewritten"
  end

  test "a paths function replaces the declaration's map" do
    assert is_function(Declaring.client(paths: fn _ -> "/mine" end).paths, 1)
  end

  test "a paths function that does not return a path is a validation error" do
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: "{}"}})

    for fun <- [fn _ -> :nope end, fn _ -> "no-slash" end, fn _ -> "" end] do
      assert {:error, %LlmCall.Error{kind: :validation}} =
               LlmCall.complete(client(paths: fun), request())
    end

    assert TestHTTP.requests() == []
  end

  test "a paths function must take one argument" do
    assert_raise ArgumentError, ~r/1-arity function/, fn ->
      Declaring.client(paths: fn _path, _other -> "/x" end)
    end
  end

  test "a paths declaration cannot be a function" do
    assert_raise ArgumentError, ~r/:paths must be a literal/, fn ->
      Code.compile_string("""
      defmodule LlmCall.TestCodec.FunPaths do
        @moduledoc false
        use LlmCall.Provider,
          base_url: "https://x.test",
          auth: :none,
          paths: &String.upcase/1,
          codecs: [chat: LlmCall.TestCodec.Fake]
      end
      """)
    end
  end
end
