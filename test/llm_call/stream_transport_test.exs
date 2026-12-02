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
    # The `%LlmCall.Error{}` shape is the contract, not the exception module: the SSE path
    # raises `HTTP.Error`, this one `WS.Error`, and `error/1` answers the same struct from
    # both. `reconnect/1` interrupts an in-flight lane, which is how the error is produced.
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
