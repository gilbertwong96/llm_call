defmodule LlmCall.StreamTransportTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Content, Error, Message, Request, StreamEvent, TestWSServer}
  alias LlmCall.Dialect.OpenAI.Responses.Connection

  defmodule WSProvider do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "http://127.0.0.1",
      auth: :bearer,
      codecs: [chat: LlmCall.Dialect.OpenAI.Responses]
  end

  setup do
    TestWSServer.start(mode: :responses)
    on_exit(&TestWSServer.stop/0)
    :ok
  end

  defp client(api_key \\ "secret") do
    WSProvider.client(
      api_key: api_key,
      base_url: String.replace(TestWSServer.url(), "ws://", "http://")
    )
  end

  defp request do
    %Request{
      model: "gpt-4.1",
      messages: [%Message{role: :user, content: [%Content.Text{text: "hi"}]}]
    }
  end

  defp connect do
    {:ok, connection} =
      Connection.start_link(client: client(), ws_opts: [timeout: 2_000], max_age_ms: 60_000)

    on_exit(fn -> if Process.alive?(connection), do: Connection.close(connection) end)
    connection
  end

  test "the websocket transport yields the same events the connection does" do
    connection = connect()

    assert {:ok, stream} =
             LlmCall.stream(client(), request(), transport: {:websocket, connection})

    events = Enum.to_list(stream)

    assert Enum.map(events, & &1.type) == [
             :message_start,
             :content_start,
             :text_delta,
             :content_stop,
             :message_delta,
             :message_stop
           ]

    assert Enum.all?(events, &match?(%StreamEvent{}, &1))
  end

  test "a lane failure raises WS.Error carrying the canonical error" do
    # `:hold` sends only `response.created`, so the lane is still open when `reconnect/1`
    # interrupts it. Against `:responses` the whole sequence can land first and the lane is
    # gone, which makes this the test that flaps rather than the code.
    TestWSServer.set_mode(:hold)
    connection = connect()

    assert {:ok, stream} =
             LlmCall.stream(client(), request(), transport: {:websocket, connection})

    assert :ok = Connection.reconnect(connection)

    exception = assert_raise LlmCall.WS.Error, fn -> Enum.to_list(stream) end

    assert %Error{kind: :transport, reason: {:interrupted, :reconnected}} =
             LlmCall.WS.Error.error(exception)
  end

  test "codec: does not apply to the websocket transport" do
    connection = connect()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.stream(
               client(),
               request(),
               transport: {:websocket, connection},
               codec: :chat
             )

    assert message =~ "codec"
    assert TestWSServer.frames() == []
  end

  test "on_event: does not apply to the websocket transport" do
    connection = connect()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.stream(
               client(),
               request(),
               transport: {:websocket, connection},
               on_event: fn _ -> :ok end
             )

    assert message =~ "on_event"
    assert TestWSServer.frames() == []
  end

  test "a client that is not the connection's is refused" do
    connection = connect()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.stream(
               client("another-key"),
               request(),
               transport: {:websocket, connection}
             )

    assert message =~ "connection"
    assert TestWSServer.frames() == []
  end

  test "a connection that is not running is a transport error" do
    connection = connect()
    Connection.close(connection)
    Process.sleep(10)

    assert {:error, %Error{kind: :transport, message: message}} =
             LlmCall.stream(client(), request(), transport: {:websocket, connection})

    assert message =~ "connection"
  end

  test "a connection that is not a GenServer server is a validation error, not a crash" do
    # `GenServer.whereis/1` raises a `FunctionClauseError` on these, which used to escape
    # `stream/3` — a crash where every neighbouring mistake is a tagged error.
    for bad <- ["conn", {:no, :such, :name}, nil] do
      assert {:error, %Error{kind: :validation, message: message}} =
               LlmCall.stream(client(), request(), transport: {:websocket, bad})

      assert message =~ "GenServer.server()"
    end

    # A name is a valid server shape; not running is a transport failure, not a typo.
    assert {:error, %Error{kind: :transport}} =
             LlmCall.stream(
               client(),
               request(),
               transport: {:websocket, :llm_call_no_such_connection}
             )
  end

  test "headers: does not apply to the websocket transport" do
    connection = connect()

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.stream(
               client(),
               request(),
               transport: {:websocket, connection},
               headers: [{"x-beta", "1"}]
             )

    assert message =~ "start_link"
    assert TestWSServer.frames() == []
  end

  # The SSE path accepts all three shapes, so a host that keeps one option list must not be
  # refused by the transport switch for repeating them. One call per test: `TestWSServer`
  # serves a single connection at a time, and a connection that does not echo `stream_id`
  # accepts a second lane only while it has observed no events — so a second `stream/3` on
  # one connection would pass or fail on whether a frame had arrived yet.
  test "on_event: nil is how a caller spells \"none\" and is accepted" do
    assert {:ok, _stream} =
             LlmCall.stream(
               client(),
               request(),
               transport: {:websocket, connect()},
               on_event: nil
             )
  end

  test "headers: nil is accepted" do
    assert {:ok, _stream} =
             LlmCall.stream(
               client(),
               request(),
               transport: {:websocket, connect()},
               headers: nil
             )
  end

  test "headers: [] is accepted" do
    assert {:ok, _stream} =
             LlmCall.stream(
               client(),
               request(),
               transport: {:websocket, connect()},
               headers: []
             )
  end

  test "a reference the runtime cannot resolve is a transport error, not a raise" do
    # `{:via, module, term}` is a valid server shape, but `GenServer.whereis/1` calls into
    # that module; one that is not loaded raises before any exit is involved.
    for bad <- [{:via, :no_such_via_module, :x}, {:global, :llm_call_no_such_global}] do
      assert {:error, %Error{kind: :transport, message: message}} =
               LlmCall.stream(client(), request(), transport: {:websocket, bad})

      assert message =~ "not reachable"
    end
  end

  test "a lane is a one-shot cursor, so reducing it again blocks" do
    # The lane is created in this task, because the subscriber check ties the reduce to the
    # process that asked for it. A second reduce has no messages left and no `:DOWN` to
    # wait for, so it blocks; the documented recovery is a new `stream/3` call.
    connection = connect()
    # `TestWSServer.url/0` answers from the test process's dictionary, so the client is
    # resolved here and only used inside the task.
    conn_client = client()

    task =
      Task.async(fn ->
        {:ok, stream} =
          LlmCall.stream(conn_client, request(), transport: {:websocket, connection})

        assert [_ | _] = Enum.to_list(stream)

        length(Enum.to_list(stream))
      end)

    assert nil == Task.yield(task, 500), "the second reduce returned instead of blocking"
    Task.shutdown(task, :brutal_kill)
  end

  test "the stream must be reduced by the process that asked for it" do
    connection = connect()

    assert {:ok, stream} =
             LlmCall.stream(client(), request(), transport: {:websocket, connection})

    # The raise happens inside the task, so it is caught there and carried back: awaiting a
    # task that raised would take the test process down with it.
    task =
      Task.async(fn ->
        try do
          Enum.to_list(stream)
          :no_raise
        rescue
          error in ArgumentError -> {:raised, error}
        end
      end)

    assert {:raised, %ArgumentError{message: message}} = Task.await(task, 5_000)
    assert message =~ "must be reduced by the process that created it"
  end
end
