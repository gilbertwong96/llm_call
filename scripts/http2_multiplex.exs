# Reproduces the HTTP/2 multiplexing numbers in the README.
#
#   MIX_ENV=test mix run scripts/http2_multiplex.exs
#
# No credential is needed: every request answers 401, and wall time is the
# measurement. This is not a test — the suite does not touch the network — so it is a
# one-shot measurement rather than an assertion.

# 8 concurrent requests, h1 size=1 vs h2 count=1, against a real h2 host.
# No credential: every request is a 401, and wall time is the measurement.
defmodule P do
  use LlmCall.Provider,
    base_url: "https://api.deepseek.com",
    auth: :bearer,
    codecs: [chat: LlmCall.Dialect.OpenAI.Chat]
end

request = %LlmCall.Request{
  model: "deepseek-chat",
  messages: [%LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: "hi"}]}]
}

run = fn label, pools, n ->
  pool = :"rt8_#{System.unique_integer([:positive])}"
  {:ok, _} = Finch.start_link(name: pool, pools: pools)
  client = P.client(api_key: "sk-invalid", http_opts: [name: pool], timeout: 30_000)

  # warm the connection
  _ = LlmCall.complete(client, request)

  {us, results} =
    :timer.tc(fn ->
      1..n
      |> Enum.map(fn _ -> Task.async(fn -> LlmCall.complete(client, request) end) end)
      |> Task.await_many(60_000)
    end)

  statuses =
    results
    |> Enum.map(fn
      {:error, e} -> e.status
      {:ok, _} -> :ok
    end)
    |> Enum.frequencies()

  IO.puts("#{label}  n=#{n}  wall=#{div(us, 1000)}ms  #{inspect(statuses)}")
  div(us, 1000)
end

IO.puts("== run 1 ==")
a = run.("h1 size=1 ", %{default: [size: 1]}, 8)
b = run.("h2 count=1", %{default: [size: 1, count: 1, protocols: [:http2]]}, 8)

IO.puts("\n== run 2 (repeat, to see variance) ==")
a2 = run.("h1 size=1 ", %{default: [size: 1]}, 8)
b2 = run.("h2 count=1", %{default: [size: 1, count: 1, protocols: [:http2]]}, 8)

IO.puts("\nh1: #{a}ms / #{a2}ms   h2: #{b}ms / #{b2}ms")
