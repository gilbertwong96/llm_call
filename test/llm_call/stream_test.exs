defmodule LlmCall.StreamTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Error, HTTP, Request, StreamEvent}
  alias LlmCall.TestHTTPServer, as: TestHTTP

  defmodule StreamingCodec do
    @moduledoc "Codec fake whose stream is driven by JSON payloads."

    @behaviour LlmCall.Codec

    alias LlmCall.{Capabilities, Codec, EncodedRequest, Error, Response, StreamEvent, StreamState}
    alias LlmCall.StreamDelta

    @impl true
    def info, do: %Codec.Info{name: :streaming, protocol: :streaming, ir_version: 1}

    @impl true
    def validate_request(_request, _config), do: :ok

    @impl true
    def encode_request(_request, _config),
      do: {:ok, %EncodedRequest{method: :post, path: "/stream", body: %{"stream" => true}}}

    @impl true
    def decode_response(%{"text" => text}, _config),
      do: {:ok, %Response{content: [%LlmCall.Content.Text{text: text}]}}

    def decode_response(_term, _config),
      do: {:error, %Error{kind: :invalid_response, message: "bad"}}

    @impl true
    def decode_error(%{"error" => %{"message" => message}}, _config),
      do: %Error{kind: :provider, message: message}

    def decode_error(_term, _config), do: %Error{kind: :invalid_response, message: "bad"}

    @impl true
    def capabilities(_request, _config), do: %Capabilities{streaming: true}

    @impl true
    def init_stream(_request, _config), do: {:ok, StreamState.new(__MODULE__, %{})}

    @impl true
    def decode_stream_event(%{"text" => text}, _config, state),
      do: {:ok, [%StreamEvent{type: :text_delta, delta: %StreamDelta.Text{text: text}}], state}

    def decode_stream_event("DONE", _config, state), do: {:done, state}
    def decode_stream_event(_term, _config, state), do: {:ok, [], state}

    @impl true
    def finish_stream(state, _config),
      do: {:ok, [%StreamEvent{type: :message_stop}], state}
  end

  defmodule ChatProvider do
    @moduledoc "Provider wired to the real OpenAI Chat codec, for terminal-event tests."

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :none,
      codecs: [chat: LlmCall.Dialect.OpenAI.Chat]
  end

  defmodule StreamingProvider do
    @moduledoc "Provider for the streaming tests."

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :none,
      codecs: [chat: LlmCall.StreamTest.StreamingCodec]
  end

  defmodule NoDecodeErrorCodec do
    @moduledoc false

    alias LlmCall.{Capabilities, EncodedRequest, StreamState}

    def validate_request(_request, _config), do: :ok

    def encode_request(_request, _config),
      do: {:ok, %EncodedRequest{method: :post, path: "/stream", body: %{"stream" => true}}}

    def capabilities(_request, _config), do: %Capabilities{streaming: true}

    def init_stream(_request, _config), do: {:ok, StreamState.new(__MODULE__, %{})}

    def decode_stream_event(_term, _config, state), do: {:ok, [], state}

    def finish_stream(state, _config), do: {:ok, [], state}
  end

  defmodule NoDecodeErrorProvider do
    @moduledoc false

    use LlmCall.Provider,
      base_url: "http://127.0.0.1:1",
      auth: :none,
      codecs: [chat: NoDecodeErrorCodec],
      http_opts: [name: LlmCall.TestProvider.Finch]
  end

  defmodule RaisingCodec do
    @moduledoc false

    alias LlmCall.{Capabilities, EncodedRequest, StreamState}

    def validate_request(_request, _config), do: :ok

    def encode_request(_request, _config),
      do: {:ok, %EncodedRequest{method: :post, path: "/stream", body: %{"stream" => true}}}

    def capabilities(_request, _config), do: %Capabilities{streaming: true}

    def init_stream(_request, _config), do: {:ok, StreamState.new(__MODULE__, %{})}

    def decode_error(_term, _config), do: %LlmCall.Error{kind: :provider, message: "boom"}

    def decode_stream_event(_term, _config, _state), do: raise("boom")

    def finish_stream(state, _config), do: {:ok, [], state}
  end

  defmodule RaisingProvider do
    @moduledoc false

    use LlmCall.Provider,
      base_url: "http://127.0.0.1:1",
      auth: :none,
      codecs: [chat: RaisingCodec],
      http_opts: [name: LlmCall.TestProvider.Finch]
  end

  setup do
    TestHTTP.start()
    on_exit(&TestHTTP.stop/0)
    :ok
  end

  # The suite's server is plaintext HTTP/1, so the client has to name an HTTP/1 pool; the
  # provider's own `base_url` is `https://` and would otherwise pass the build-time check
  # while the override silently broke it.
  defp client(opts \\ []) do
    StreamingProvider.client(
      Keyword.merge(
        [base_url: TestHTTP.url(), http_opts: [name: LlmCall.TestProvider.Finch]],
        opts
      )
    )
  end

  defp request do
    %Request{
      model: "s",
      messages: [%LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: "hi"}]}]
    }
  end

  defp sse(payload), do: "data: #{payload}\n\n"

  test "a transport failure mid-body raises LlmCall.HTTP.Error" do
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"text":"x"}))},
      {:error, :closed}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{kind: :transport, message: message} = HTTP.Error.error(exception)
    assert message =~ "closed"
  end

  test "a mid-stream non-2xx unions the codec's verdict with the status" do
    # A 429 whose body the codec cannot classify must still read as retryable:
    # the status is the second signal, exactly as on the non-streaming path.
    TestHTTP.put_events([
      {:status, 429},
      {:data, "brand new body"}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{status: 429, retryable?: true} = HTTP.Error.error(exception)
  end

  test "a mid-stream status that is not retryable stays not retryable" do
    TestHTTP.put_events([{:status, 404}, {:data, "nope"}])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{status: 404, retryable?: false} = HTTP.Error.error(exception)
  end

  test "a null error body is a transport error, as it is off the stream path" do
    # `null` decodes to `nil`, which carries nothing for a codec to classify. The
    # non-streaming path reports that as a transport error keeping the status; the
    # stream path has to agree, or the same response reads as two different failures.
    TestHTTP.put_events([{:status, 400}, {:data, "null"}])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{kind: :transport, status: 400, message: message} = HTTP.Error.error(exception)
    assert message =~ "body is not a JSON object"
  end

  test "a payload that is not JSON names the payload and the decoder reason" do
    # A truncated fragment is the realistic case: the stream was cut, or a gateway
    # injected its own body. Neither is diagnosable from "is not JSON" alone.
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"text": ))},
      {:data, sse("plain text")}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{kind: :invalid_response, message: message} = HTTP.Error.error(exception)

    assert message =~ "stream payload is not JSON"
    assert message =~ ~s({"text": )
    assert message =~ "("
  end

  test "an oversized payload is truncated in the message" do
    long = String.duplicate("x", 500)
    TestHTTP.put_events([{:status, 200}, {:data, sse(long)}])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{kind: :invalid_response, message: message} = HTTP.Error.error(exception)

    assert message =~ "..."
    assert String.length(message) < 400
  end

  test "yields events in order and finishes the stream" do
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"text":"Hel"}))},
      {:data, sse(~s({"text":"lo"}))},
      {:data, sse(~s("DONE"))}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    events = Enum.to_list(stream)

    assert Enum.map(events, & &1.type) == [:text_delta, :text_delta, :message_stop]

    assert Enum.map(Enum.filter(events, &(&1.type == :text_delta)), & &1.delta.text) == [
             "Hel",
             "lo"
           ]
  end

  test "an invalid request is a tagged error before any request is made" do
    TestHTTP.put_events([])

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.stream(client(), request(), codec: :vision)

    assert message =~ ":vision"
    assert TestHTTP.requests() == []
  end

  test "stream: false is overridden, because the function is the intent" do
    TestHTTP.put_events([{:status, 200}, {:data, sse(~s("DONE"))}])

    assert {:ok, stream} = LlmCall.stream(client(), %{request() | stream: false})

    assert {:done, :ok} =
             LlmCall.Stream.reduce(stream, :ok, fn _event, acc -> {:cont, acc} end)
  end

  test "a non-2xx stream carries Retry-After on the raised error" do
    TestHTTP.put_events([
      {:status, 429},
      {:headers, [{"retry-after", "1"}]},
      {:data, ~s({"error":{"message":"slow down"}})}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{status: 429, retry_after_ms: 1_000} = HTTP.Error.error(exception)
  end

  test "a stream transport failure carries the structured reason" do
    client =
      StreamingProvider.client(
        base_url: "http://127.0.0.1:1",
        http_opts: [name: LlmCall.NoSuchPool]
      )

    assert {:ok, stream} = LlmCall.stream(client, request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end

    assert %Error{kind: :transport, reason: {:unknown_pool, LlmCall.NoSuchPool}, message: message} =
             HTTP.Error.error(exception)

    assert message == "unknown pool: LlmCall.NoSuchPool"
  end

  test "a 429 whose error body dies mid-read keeps its status and Retry-After" do
    # The status and headers arrived before the connection dropped, so the reducer's
    # accumulator still holds them; dropping it would report this retryable rate limit as
    # a bare transport failure.
    TestHTTP.put_events([
      {:status, 429},
      {:headers, [{"retry-after", "3"}]},
      {:data, ~s({"error":)},
      {:error, :closed}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())
    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end

    assert %Error{
             kind: :transport,
             status: 429,
             retry_after_ms: 3_000,
             retryable?: true
           } = HTTP.Error.error(exception)
  end

  test "a body that ends without [DONE] is reported, not completed silently" do
    # The body is well framed but truncated: no terminator ever arrives.
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"choices":[{"index":0,"delta":{"content":"Hel"}}]}))}
    ])

    chat =
      ChatProvider.client(base_url: TestHTTP.url(), http_opts: [name: LlmCall.TestProvider.Finch])

    assert {:ok, stream} = LlmCall.stream(chat, request())
    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end

    assert %Error{kind: :invalid_response, message: message} = HTTP.Error.error(exception)
    assert message =~ "without [DONE]"
  end

  test "a non-2xx stream with a non-JSON body reads cleanly" do
    TestHTTP.put_events([{:status, 500}, {:data, "<html>"}])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end

    assert %Error{kind: :transport, status: 500, reason: nil, message: message} =
             HTTP.Error.error(exception)

    assert message == "HTTP 500: body is not a JSON object"
  end

  test "a non-2xx body past the cap reports truncation instead of invalid JSON" do
    TestHTTP.put_events([{:status, 500}, {:data, String.duplicate("x", 70_000)}])

    assert {:ok, stream} = LlmCall.stream(client(), request())
    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end

    assert %Error{kind: :transport, message: message} = HTTP.Error.error(exception)
    assert message =~ "truncated"
  end

  test "a 401 raises with the decoded provider error and status" do
    TestHTTP.put_events([
      {:status, 401},
      {:data, ~s({"error":{"message":"bad key"}})}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception =
      assert_raise HTTP.Error, fn -> Enum.to_list(stream) end

    assert %Error{kind: :provider, message: "bad key", status: 401} = HTTP.Error.error(exception)
  end

  test "an unparseable payload raises :invalid_response" do
    TestHTTP.put_events([{:status, 200}, {:data, "data: not json\n\n"}])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{kind: :invalid_response} = HTTP.Error.error(exception)
  end

  test "halting stops the request and skips finish_stream" do
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"text":"one"}))},
      {:data, sse(~s({"text":"two"}))}
    ])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    assert {:halted, events} =
             LlmCall.Stream.reduce(stream, [], fn event, acc -> {:halt, [event | acc]} end)

    assert [%StreamEvent{type: :text_delta}] = events
  end

  test "on_event observes every event before the reducer, including finish_stream" do
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"text":"one"}))},
      {:data, sse(~s({"text":"two"}))}
    ])

    parent = self()

    assert {:ok, stream} =
             LlmCall.stream(client(), request(),
               on_event: fn event -> send(parent, {:observed, event.type}) end
             )

    assert [
             %StreamEvent{type: :text_delta},
             %StreamEvent{type: :text_delta},
             %StreamEvent{type: :message_stop}
           ] = Enum.to_list(stream)

    assert_received {:observed, :text_delta}
    assert_received {:observed, :text_delta}
    assert_received {:observed, :message_stop}
    refute_received {:observed, _}
  end

  test "on_event ignores its return value and stops after a halt" do
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"text":"one"}))},
      {:data, sse(~s({"text":"two"}))}
    ])

    parent = self()

    assert {:ok, stream} =
             LlmCall.stream(client(), request(),
               on_event: fn event ->
                 send(parent, {:observed, event.type})
                 :ignored
               end
             )

    assert {:halted, [_]} =
             LlmCall.Stream.reduce(stream, [], fn event, acc -> {:halt, [event | acc]} end)

    assert_received {:observed, :text_delta}
    refute_received {:observed, _}
  end

  test "a codec exception becomes HTTP.Error instead of escaping the stream" do
    TestHTTP.put_events([
      {:status, 200},
      {:data, sse(~s({"text":"x"}))}
    ])

    client =
      RaisingProvider.client(
        base_url: TestHTTP.url(),
        http_opts: [name: LlmCall.TestProvider.Finch]
      )

    assert {:ok, stream} = LlmCall.stream(client, request())

    exception = assert_raise HTTP.Error, fn -> Enum.to_list(stream) end
    assert %Error{kind: :invalid_response, message: message} = HTTP.Error.error(exception)
    assert message =~ "boom"
  end

  test "a codec without decode_error is a validation error before the request" do
    TestHTTP.put_events([{:status, 500}, {:data, ~s({"error":{"message":"bad"}})}])

    client =
      NoDecodeErrorProvider.client(
        base_url: TestHTTP.url(),
        http_opts: [name: LlmCall.TestProvider.Finch]
      )

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.stream(client, request())

    assert message =~ "decode_error/2"
    assert TestHTTP.requests() == []
  end

  test "a non-function on_event is a validation error" do
    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.stream(client(), request(), on_event: :log)

    assert message =~ "on_event"
  end

  test "a trailing event without a blank line is flushed" do
    TestHTTP.put_events([{:status, 200}, {:data, ~s(data: {"text":"tail"})}])

    assert {:ok, stream} = LlmCall.stream(client(), request())

    assert [
             %StreamEvent{type: :text_delta, delta: %{text: "tail"}},
             %StreamEvent{type: :message_stop}
           ] =
             Enum.to_list(stream)
  end
end
