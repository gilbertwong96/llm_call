defmodule LlmCall.TestHTTPServerTest do
  use ExUnit.Case, async: true

  alias LlmCall.TestHTTPServer

  test "the server stops when the test that started it exits" do
    {:ok, holder} = Agent.start(fn -> nil end)

    # `on_exit` callbacks run in reverse registration order, so registering these
    # before `start/0` puts both after the stop callback it registers.
    on_exit(fn -> Agent.stop(holder) end)

    on_exit(fn ->
      pid = Agent.get(holder, & &1)
      refute Process.alive?(pid), "the test server leaked a listening process"
    end)

    pid = TestHTTPServer.start()
    Agent.update(holder, fn _ -> pid end)
  end
end
