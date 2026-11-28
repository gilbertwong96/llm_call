defmodule LlmCall.TransportReasonTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Content, Error, Message, Request}
  alias LlmCall.TestHTTPServer, as: TestHTTP

  defp request do
    %Request{model: "m", messages: [%Message{role: :user, content: [%Content.Text{text: "x"}]}]}
  end

  test "an unknown pool is a structured reason" do
    client =
      LlmCall.TestProvider.client(
        api_key: "k",
        base_url: "http://127.0.0.1:1",
        http_opts: [name: LlmCall.NoSuchPool]
      )

    assert {:error, %Error{kind: :transport, reason: reason, message: message}} =
             LlmCall.complete(client, request())

    assert reason == {:unknown_pool, LlmCall.NoSuchPool}
    assert message == "unknown pool: LlmCall.NoSuchPool"
  end

  test "a connection failure carries the transport reason, not the struct" do
    client = LlmCall.TestProvider.client(api_key: "k", base_url: "http://127.0.0.1:1")

    assert {:error, %Error{kind: :transport, reason: reason, message: message}} =
             LlmCall.complete(client, request())

    assert reason == :econnrefused
    assert message == "transport error: connection refused"
  end

  test "a timeout carries :timeout" do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    TestHTTP.put_response({:ok, %{status: 200, headers: [], body: "{}", delay: 200}})

    client =
      LlmCall.TestProvider.client(
        api_key: "k",
        base_url: TestHTTP.url(),
        timeout: 50
      )

    assert {:error, %Error{kind: :transport, reason: reason, message: message}} =
             LlmCall.complete(client, request())

    assert reason == :timeout
    assert message == "transport error: timeout"
  end

  test "an HTTP status failure has no reason" do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    TestHTTP.put_response({:ok, %{status: 503, headers: [], body: ""}})

    client =
      LlmCall.TestProvider.client(
        api_key: "k",
        base_url: TestHTTP.url(),
        http_opts: [name: LlmCall.TestProvider.Finch]
      )

    encoded = %LlmCall.EncodedRequest{method: :get, path: "/asset"}

    assert {:error, %Error{kind: :transport, status: 503, reason: nil}} =
             LlmCall.execute(client, encoded)
  end

  test "a provider error has no reason" do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    TestHTTP.put_response({:ok, %{status: 401, headers: [], body: ~s({"error":{"message":"x"}})}})

    client =
      LlmCall.TestProvider.client(
        api_key: "k",
        base_url: TestHTTP.url(),
        http_opts: [name: LlmCall.TestProvider.Finch]
      )

    assert {:error, %Error{kind: :provider, status: 401, reason: nil}} =
             LlmCall.complete(client, request())
  end

  describe "a saturated connection pool" do
    # Finch raises this exact sentence when NimblePool's checkout times out, which is
    # escaped demand, not a fault of the provider or of the caller's request. A caller
    # following `retryable?` has to attempt it again; naming it :exception told them not
    # to. The pool is pinned by test, not documented away: Finch changing the sentence
    # must fail here rather than silently reclassify the failure.
    @saturation "Finch was unable to provide a connection within the timeout"

    test "is worth another attempt, and is not reported as an opaque exception" do
      error =
        Error.from_transport(%Finch.Error{
          reason:
            @saturation <>
              " due to excess queuing for connections. Consider adjusting the pool size, " <>
              "count, timeout or reducing the rate of requests if it is possible that " <>
              "the downstream service is unable to keep up with the current rate."
        })

      assert %Error{kind: :transport, reason: :pool_timeout, retryable?: true} = error
      assert error.message =~ "pool checkout timed out"
    end

    test "is reachable through complete/3 with a one-connection pool" do
      # The server signals when it holds the request open, so the second call is issued
      # only once the pool's single connection is certainly checked out. Sleeping instead
      # raced: the second call sometimes won the connection and timed out against the
      # peer, which is `:timeout`, not the overload this test is about.
      server = start_saturated_connection(self())
      on_exit(fn -> :gen_tcp.close(server.listen) end)

      pool = :"llm_call_saturated_#{System.unique_integer([:positive])}"
      start_supervised!({Finch, name: pool, pools: %{default: [size: 1]}})

      client =
        LlmCall.TestProvider.client(
          api_key: "k",
          base_url: "http://127.0.0.1:#{server.port}",
          http_opts: [name: pool, pool_timeout: 100],
          timeout: 5_000
        )

      holder = Task.async(fn -> LlmCall.complete(client, request()) end)
      assert_receive {_server, :holding}, 5_000

      assert {:error, %Error{kind: :transport, reason: :pool_timeout, retryable?: true}} =
               LlmCall.complete(client, request())

      Task.shutdown(holder, :brutal_kill)
    end

    # Accepts, reads the request, reports that it is holding the connection, then never
    # answers, so the pool's single connection stays checked out for the whole test.
    defp start_saturated_connection(owner) do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listen)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 10_000)
        send(owner, {self(), :holding})
        receive do: (:stop -> :gen_tcp.close(socket)), after: (10_000 -> :gen_tcp.close(socket))
      end)

      %{listen: listen, port: port}
    end
  end

  describe "over the Responses WebSocket" do
    alias LlmCall.Dialect.OpenAI.Responses.Connection

    setup do
      LlmCall.TestWSServer.start(mode: :hold)
      on_exit(&LlmCall.TestWSServer.stop/0)

      client = %LlmCall.Client{
        provider: LlmCall.TestProvider,
        codecs: %{chat: LlmCall.Dialect.OpenAI.Responses},
        base_url: String.replace(LlmCall.TestWSServer.url(), "ws://", "http://"),
        headers: [],
        http_opts: [],
        timeout: 5_000,
        config: %LlmCall.Config{}
      }

      {:ok, connection} =
        Connection.start_link(client: client, ws_opts: [timeout: 2_000], max_age_ms: 60_000)

      # `Process.alive?` followed by `GenServer.stop/1` is a race: the connection can exit in
      # between, and `stop/1` then raises `:shutdown` from `on_exit`, failing a test that
      # already passed. `reconnect/1` is what makes the window real, because it stops and
      # restarts the connection. Treat "already gone" as the success it is.
      on_exit(fn ->
        try do
          Connection.close(connection)
        catch
          :exit, _reason -> :ok
        end
      end)

      {:ok, connection: connection}
    end

    test "an interrupted lane reports its reason", %{connection: connection} do
      {:ok, stream} = Connection.create(connection, request(), stream_id: "main")
      :ok = Connection.reconnect(connection)

      exception = assert_raise LlmCall.WS.Error, fn -> Enum.to_list(stream) end

      assert %Error{kind: :transport, reason: {:interrupted, :reconnected}, message: message} =
               LlmCall.WS.Error.error(exception)

      assert message ==
               "responses connection: the in-flight response was interrupted (reconnected)"
    end

    test "create while disconnected reports :disconnected", %{connection: connection} do
      LlmCall.TestWSServer.stop()
      Process.sleep(100)

      assert {:error, %Error{kind: :transport, reason: :disconnected}} =
               Connection.create(connection, request(), stream_id: "later")
    end
  end
end
