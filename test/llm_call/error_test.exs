defmodule LlmCall.ErrorTest do
  use ExUnit.Case, async: true

  alias LlmCall.Error

  # What Finch reraise/2s when NimblePool's checkout times out, copied so the classifier
  # can be exercised without a real pool. The test named "a real exhausted pool ..." is the
  # one that checks Finch still words it this way; a literal here would only prove that a
  # literal is still a literal.
  @checkout_sentence "Finch was unable to provide a connection within the timeout " <>
                       "due to excess queuing for connections. Consider adjusting the pool " <>
                       "size, count, timeout or reducing the rate of requests if it is " <>
                       "possible that the downstream service is unable to keep up with the " <>
                       "current rate."

  describe "from_transport/1" do
    test "a connection-level failure is worth another attempt" do
      for reason <- [
            :timeout,
            :closed,
            :econnrefused,
            :econnreset,
            :etimedout,
            :epipe,
            :ehostunreach,
            :enetunreach,
            :nxdomain,
            {:tls_alert, :handshake_failure},
            {:interrupted, :reconnected},
            {:interrupted, :max_age}
          ] do
        assert %Error{kind: :transport, reason: ^reason, retryable?: true} =
                 Error.from_transport(reason)
      end
    end

    test "a failure another attempt cannot fix is not" do
      for reason <- [
            {:unknown_pool, :pool},
            {:interrupted, {:unroutable_event, :stream_id_not_echoed}},
            {:exception, "boom"},
            :programming_error
          ] do
        assert %Error{kind: :transport, retryable?: false} = Error.from_transport(reason)
      end
    end

    test "the reason is normalized out of the transport struct" do
      assert %Error{reason: :timeout} =
               Error.from_transport(%Finch.TransportError{reason: :timeout})
    end

    test "a pool checkout timeout is its own reason, not :exception" do
      # Finch reraise/2s the checkout timeout as a RuntimeError, which `LlmCall.HTTP`
      # catches and reports as `{:exception, message}`. The sentence is the only evidence
      # left that the request queued rather than failed, so the classification is pinned
      # to it: naming it :exception told callers not to retry the one failure that is
      # purely local.
      # `LlmCall.HTTP` reports a caught RuntimeError as `{:exception, message}`, and
      # `from_transport/1` already prefixes `"transport error: "`. The matcher works on
      # the message either way, so a caller that only has the string is covered too.
      assert %Error{kind: :transport, reason: :pool_timeout, retryable?: true} =
               error =
               Error.from_transport({:exception, @checkout_sentence})

      assert error.message =~ "pool checkout timed out"

      assert %Error{kind: :transport, reason: :pool_timeout, retryable?: true} =
               Error.from_transport(%Finch.Error{reason: @checkout_sentence})
    end

    test "a real exhausted pool produces a message the matcher recognises" do
      # The matcher is a string, so something has to keep it honest. Reading the sentence
      # out of Finch's compiled beam was the first attempt and it was the wrong oracle: it
      # asserts a literal is still present, not that the message a caller receives still
      # matches. This drives a real `Finch.HTTP1.Pool` checkout timeout instead — one
      # connection, held, then a second request with a 50 ms `pool_timeout` — so a
      # reworded or restructured upstream fails here rather than silently turning overload
      # back into "do not retry".
      pool = :"llm_call_real_saturation_#{System.unique_integer([:positive])}"
      start_supervised!({Finch, name: pool, pools: %{default: [size: 1]}})

      server = funnel()
      on_exit(fn -> :gen_tcp.close(server.listen) end)

      url = "http://127.0.0.1:#{server.port}/v1/chat/completions"
      request = Finch.build(:post, url, [{"content-type", "application/json"}], "{}")

      holder = Task.async(fn -> Finch.request(request, pool, receive_timeout: 10_000) end)
      # The server reports when it is holding the pool's only connection, so the second
      # request cannot win the race and end up timing out against the peer instead.
      assert_receive {_pid, :holding}, 5_000

      caught =
        try do
          Finch.request(request, pool, pool_timeout: 50, receive_timeout: 10_000)
        rescue
          error -> error
        end

      refute match?({:ok, _}, caught), "the pool was not saturated after all"

      message = caught |> Exception.message() |> String.trim()
      error = Error.from_transport({:exception, message})

      assert %Error{reason: :pool_timeout, retryable?: true} = error,
             "a real checkout timeout was classified #{inspect(error.reason)}; the " <>
               "matcher in LlmCall.Error no longer matches Finch's wording: " <>
               String.slice(message, 0, 120)

      assert error.message =~ "pool checkout timed out"

      Task.shutdown(holder, :brutal_kill)
    end

    # Accepts one connection, reads the request, reports that it is holding it, then never
    # answers — so the pool's single connection stays checked out.
    defp funnel do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      owner = self()

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listen)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 10_000)
        send(owner, {self(), :holding})
        receive do: (:stop -> :gen_tcp.close(socket)), after: (10_000 -> :gen_tcp.close(socket))
      end)

      %{listen: listen, port: port}
    end

    test "an HTTP/2 connection failure is worth another attempt" do
      # These are the reasons Finch's HTTP/2 pool reports. None of them reached
      # `@transient_reasons`, so all were classified permanent — while a dropped or
      # not-yet-established connection is exactly what a new attempt fixes. Finch says the
      # same about `:connection_not_ready` in its own docs ("callers should retry").
      for reason <- [
            :disconnected,
            :connection_closed,
            :pool_not_available,
            :connection_process_went_down,
            :could_not_connect,
            :connection_dead
          ] do
        assert %Error{kind: :transport, reason: ^reason, retryable?: true} =
                 Error.from_transport(%Finch.Error{reason: reason}),
               "#{inspect(reason)} should be retryable"
      end
    end

    test "a reason that says the request itself is wrong is still permanent" do
      # `:read_only` is a one-way connection and `:unprocessed` means the request was
      # rejected before being sent; neither gets better by repeating it.
      for reason <- [:read_only, :unprocessed] do
        assert %Error{kind: :transport, retryable?: false} =
                 Error.from_transport(%Finch.Error{reason: reason})
      end
    end

    test "a bare binary reason never reaches reason, which the type forbids" do
      # `@type reason :: atom() | tuple() | nil`. A binary used to be normalized to `nil`
      # by its own clause; folding every shape into `unwrap/2` lost that, so a string
      # reason started leaking into the field — a caller matching on documented reasons
      # would silently miss it, and Dialyzer cannot help because `from_transport/1` takes
      # `term()`. The message still carries the text.
      assert %Error{reason: nil, message: "transport error: something broke"} =
               Error.from_transport("something broke")
    end

    test "a struct nested in a transport reason is not reported as the reason" do
      # `%Finch.TransportError{reason: %Mint.TransportError{}}` is not a documented reason
      # shape either. Same rule: normalize to nil rather than pass a struct through.
      assert %Error{reason: nil} =
               Error.from_transport(%Finch.TransportError{
                 reason: %Mint.TransportError{reason: :timeout}
               })
    end

    test "an exception that is not a pool checkout stays opaque" do
      assert %Error{kind: :transport, reason: :exception, retryable?: false} =
               Error.from_transport({:exception, "transport error: boom"})
    end
  end
end
