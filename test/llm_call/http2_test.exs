defmodule LlmCall.HTTP2Test do
  # Not async: these start Finch pools and read `config :llm_call, :pools`.
  use ExUnit.Case, async: false

  alias LlmCall.{Content, Error, HTTP, Message, Request}
  alias LlmCall.TestHTTPServer, as: TestHTTP

  setup do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    :ok
  end

  defp http2_pool do
    name = :"llm_call_h2_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Finch,
       name: name,
       pools: %{default: [size: 1, count: 1, protocols: [:http2], start_pool_metrics?: true]}}
    )

    name
  end

  defp request do
    %Request{model: "m", messages: [%Message{role: :user, content: [%Content.Text{text: "x"}]}]}
  end

  defp client(http_opts) do
    LlmCall.TestProvider.client(api_key: "k", base_url: TestHTTP.url(), http_opts: http_opts)
  end

  defp get(url, opts) do
    HTTP.request(
      %HTTP.Request{method: :get, url: url, headers: [], body: nil, receive_timeout: 5_000},
      opts
    )
  end

  describe "a pool configured for HTTP/2" do
    test "the protocol choice is passed to Finch, not dropped" do
      # `config :llm_call, :pools` reaches `Finch.start_link/1` unchanged, so a map with
      # `protocols: [:http2]` is what Finch sees. Asserted on the child spec rather than on
      # a started pool: a `:http2`-only pool cannot talk to an HTTP/1 test server, so
      # starting one here would only prove the test server's limitation.
      Elixir.Application.put_env(:llm_call, :pools, %{
        LlmCall.Finch.HTTP2 => [size: 4, protocols: [:http2]]
      })

      on_exit(fn -> Elixir.Application.delete_env(:llm_call, :pools) end)

      opts = LlmCall.Application.resolved_pool_opts(LlmCall.Finch.HTTP2)
      assert opts[:protocols] == [:http2]
      assert opts[:size] == 4
      assert opts[:http2][:ping_interval] == LlmCall.Application.default_ping_interval()
    end

    test "an HTTP/1-only server is a typed transport error, not a hang or a crash" do
      # `protocols: [:http2]` means "HTTP/2 only": there is no ALPN fallback, so an HTTP/1
      # server cannot serve it. Pinning the failure as a typed error is what turns a
      # confusing "socket closed" into "you pointed an h2-only pool at an h1 endpoint".
      #
      # `LlmCall.HTTP.request/2` hands back the transport's own term; the typed error is
      # `LlmCall.complete/3`'s. The reason depends on how far the handshake got
      # (`:disconnected` before the server's bytes arrive, `:connection_closed` after), so
      # only the struct is pinned.
      name = http2_pool()
      TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"ok":true})}})

      # Mint logs the HTTP/1 server's unparseable reply at :error. Captured so the suite
      # output stays readable; the assertions are the observation.
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, %Finch.Error{}} = get(TestHTTP.url() <> "/v1/x", name: name)

        assert {:error, %Error{kind: :transport}} =
                 LlmCall.complete(client(name: name), request())
      end)
    end
  end

  test "a pool listing both protocols serves an HTTP/1 server" do
    # `[:http1, :http2]` negotiates by ALPN. Against an HTTP/1 server that is HTTP/1,
    # and Finch documents that such a pool does *not* multiplex — so this is a
    # compatibility setting, not an HTTP/2 one.
    name = :"llm_call_alpn_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Finch,
       name: name,
       pools: %{default: [size: 2, protocols: [:http1, :http2], start_pool_metrics?: true]}}
    )

    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: ~s({"ok":true})}})
    assert {:ok, %{status: 200}} = get(TestHTTP.url() <> "/v1/x", name: name)

    assert {:ok, pools} = Finch.get_pool_status(name, :default)

    metrics = pools |> Map.values() |> List.flatten()

    assert [%Finch.HTTP1.PoolMetrics{} | _] = metrics,
           "[:http1, :http2] against an HTTP/1 server must resolve to an HTTP/1 pool, " <>
             "got: #{inspect(Enum.map(metrics, & &1.__struct__))}"
  end
end
