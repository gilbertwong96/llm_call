defmodule LlmCall.TestNotASigner do
  @moduledoc "A module that looks like a signer but exports `sign/1`."

  def sign(_request), do: :nope
end

defmodule LlmCall.TestBadSignerProvider do
  @moduledoc "A provider whose declared signer cannot sign. Building a client for it is the failure."

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: {:signer, LlmCall.TestNotASigner, []},
    codecs: [chat: LlmCall.TestCodec.Fake]
end

defmodule LlmCall.SignerTest do
  use ExUnit.Case, async: true

  alias LlmCall.Error
  alias LlmCall.TestHTTPServer, as: TestHTTP

  alias LlmCall.{
    TestRaisingSignerProvider,
    TestRewritingSignerProvider,
    TestSignerProvider
  }

  setup do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    :ok
  end

  defp client(provider, opts \\ []) do
    provider.client(
      Keyword.merge(
        [base_url: TestHTTP.url(), http_opts: [name: LlmCall.TestProvider.Finch]],
        opts
      )
    )
  end

  defp request(overrides \\ []) do
    struct(
      %LlmCall.Request{
        model: "fake-1",
        messages: [%LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: "hi"}]}]
      },
      overrides
    )
  end

  defp respond do
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"text":"pong"})}})
  end

  defp header(sent, name) do
    Enum.find_value(sent.headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  test "SigV4 declares the signer behaviour" do
    behaviours =
      LlmCall.Auth.SigV4.__info__(:attributes)
      |> Keyword.get_values(:behaviour)
      |> List.flatten()

    assert LlmCall.Auth.Signer in behaviours
  end

  test "a signer sees the serialized body, so two bodies hash differently" do
    hashes =
      for model <- ["fake-1", "fake-2"] do
        respond()

        assert {:ok, _response} =
                 LlmCall.complete(client(TestSignerProvider), request(model: model))

        assert sent = List.last(TestHTTP.requests())
        header(sent, "x-body-hash")
      end

    assert [_, _] = Enum.uniq(hashes)
    assert Enum.all?(hashes, &(&1 =~ ~r/\A[0-9a-f]{64}\z/))
  end

  test "the signer receives the declaration options, the query and the credentials" do
    respond()

    signed =
      client(TestSignerProvider,
        query: %{"a" => "1", "b" => "2"},
        credentials: %{access_key_id: "AKID", secret_access_key: "S"}
      )

    assert {:ok, _response} = LlmCall.complete(signed, request())

    assert [sent] = TestHTTP.requests()
    assert "declared" == header(sent, "x-signer-marker")
    assert "2" == header(sent, "x-signer-query")
    assert "present" == header(sent, "x-signer-credentials")
  end

  test "a client without credentials tells the signer so" do
    respond()
    assert {:ok, _response} = LlmCall.complete(client(TestSignerProvider), request())

    assert [sent] = TestHTTP.requests()
    assert "absent" == header(sent, "x-signer-credentials")
  end

  test "the transport sends the request the signer returned" do
    respond()

    assert {:ok, _response} =
             LlmCall.complete(client(TestRewritingSignerProvider), request())

    assert [sent] = TestHTTP.requests()
    assert sent.body =~ "rewritten"
  end

  test "a signer that raises fails the call with a typed error" do
    respond()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(client(TestRaisingSignerProvider), request())

    assert message =~ "TestRaisingSigner"
    assert message =~ "signer bug"
  end

  test "a declaration whose module cannot sign is refused when the client is built" do
    assert_raise ArgumentError, ~r/exporting sign\/2/, fn ->
      LlmCall.TestBadSignerProvider.client(base_url: TestHTTP.url())
    end
  end

  test "a declaration that tries to set a transport-owned option is refused" do
    assert_raise ArgumentError, ~r/may not set :query/, fn ->
      Code.compile_string("""
      defmodule LlmCall.TestOwnedOptionProvider do
        use LlmCall.Provider,
          base_url: "https://api.example.test",
          auth: {:signer, LlmCall.TestSigner, query: %{}},
          codecs: [chat: LlmCall.TestCodec.Fake]
      end
      """)
    end
  end
end
