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
    TestExitingSignerProvider,
    TestMalformedSignerProvider,
    TestRaisingSignerProvider,
    TestRewritingSignerProvider,
    TestSignerProvider,
    TestThrowingSignerProvider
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

        # The digest has to be of the bytes the server received. A signer that hashed a
        # re-encoding of the body would still produce two different valid digests, so
        # only this comparison pins "the serialized body".
        assert header(sent, "x-body-hash") ==
                 :crypto.hash(:sha256, sent.body) |> Base.encode16(case: :lower)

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

  test "a signer's credential map is whatever that signer reads" do
    respond()

    signed = client(TestSignerProvider, credentials: %{private_key: "k", token: "t"})

    assert {:ok, _response} = LlmCall.complete(signed, request())

    assert [sent] = TestHTTP.requests()
    assert "present" == header(sent, "x-signer-credentials")
  end

  test "a credentials function runs once per request, and nothing caches it" do
    counter = :counters.new(1, [])

    credentials = fn ->
      :counters.add(counter, 1, 1)
      %{token: "t"}
    end

    signed = client(TestSignerProvider, credentials: credentials)

    respond()
    assert {:ok, _response} = LlmCall.complete(signed, request())
    assert :counters.get(counter, 1) == 1

    # A short-lived secret is fresh per request, so the next call resolves it again.
    respond()
    assert {:ok, _response} = LlmCall.complete(signed, request())
    assert :counters.get(counter, 1) == 2
  end

  test "a stream signs once, when it is built, not on every reduction" do
    counter = :counters.new(1, [])

    credentials = fn ->
      :counters.add(counter, 1, 1)
      %{token: "t"}
    end

    TestHTTP.put_events([
      {:status, 200},
      {:data, ~s(data: {"delta":"x"}\n\n)},
      {:data, "data: [DONE]\n\n"}
    ])

    assert {:ok, stream} =
             LlmCall.stream(client(TestSignerProvider, credentials: credentials), request())

    # The proof is spent before any reduction: `stream/3` signs while it builds.
    assert :counters.get(counter, 1) == 1

    assert [_ | _] = Enum.to_list(stream)
    assert [_ | _] = Enum.to_list(stream)

    # Both reductions re-sent, and neither signed again. A single-use proof is spent by
    # the first attempt, which is what the contract tells a caller to expect.
    assert :counters.get(counter, 1) == 1
    assert [_, _] = TestHTTP.requests()
  end

  test "region: belongs to SigV4 and is refused for another signer" do
    assert_raise ArgumentError, ~r/only used by :sigv4 auth/, fn ->
      client(TestSignerProvider, region: "us-east-1")
    end
  end

  test "a client's inspect names the signer without printing its options" do
    signed = client(TestSignerProvider, credentials: %{private_key: "super-secret-key"})

    inspected = inspect(signed)

    # Which signer ran is the first thing a bug report needs; the declaration's options
    # are the obvious place for a signing key, so they stay out.
    assert inspected =~ "LlmCall.TestSigner"
    refute inspected =~ "super-secret-key"
    refute inspected =~ "declared"
  end

  test "a signer that raises fails the call with a typed error" do
    respond()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(client(TestRaisingSignerProvider), request())

    assert message =~ "TestRaisingSigner"
    assert message =~ "signer bug"
  end

  test "a signer that returns neither a request nor an error fails the call" do
    respond()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(client(TestMalformedSignerProvider), request())

    assert message =~ "must return"
  end

  test "a lane with no body hands the signer nil, which it treats as empty bytes" do
    respond()

    encoded = %LlmCall.EncodedRequest{method: :get, path: "/assets/1"}

    assert {:ok, %{status: 200}} = LlmCall.fetch(client(TestSignerProvider), encoded)

    assert [sent] = TestHTTP.requests()

    # The digest of no bytes. A signer that hashed something else — a re-encoded empty
    # map, a default — would not produce it.
    assert header(sent, "x-body-hash") ==
             :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)
  end

  test "a signer that throws fails the call with a typed error" do
    respond()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(client(TestThrowingSignerProvider), request())

    assert message =~ "TestThrowingSigner"
    assert message =~ "threw"
    assert message =~ "signer_bug"
  end

  test "a signer that exits fails the call with a typed error" do
    respond()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(client(TestExitingSignerProvider), request())

    assert message =~ "TestExitingSigner"
    assert message =~ "exited"
    assert message =~ "signer_bug"
  end

  test "a credentials function that throws is reported under its own name" do
    respond()

    signed = client(TestSignerProvider, credentials: fn -> throw(:credentials_bug) end)

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(signed, request())

    assert message =~ "the credentials function threw"
    assert message =~ "credentials_bug"
    refute message =~ "sign/2"
  end

  test "a credentials function that exits is reported under its own name" do
    respond()

    signed = client(TestSignerProvider, credentials: fn -> exit(:credentials_bug) end)

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(signed, request())

    assert message =~ "the credentials function exited"
    assert message =~ "credentials_bug"
    refute message =~ "sign/2"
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

  test "api_key: is refused for an auth shape that does not read it" do
    # The key would be dropped without a word, and the request would go out with only
    # the signer's credential — or with none at all, when the signer reads none.
    assert_raise ArgumentError, ~r/api_key is not read by a signer/, fn ->
      client(TestSignerProvider, api_key: "sk-test")
    end
  end
end
