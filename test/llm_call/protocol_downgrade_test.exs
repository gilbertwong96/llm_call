defmodule LlmCall.ProtocolDowngradeTest do
  # Not async: starts Finch pools and touches the default pool's name.
  use ExUnit.Case, async: false

  alias LlmCall.Protocol

  defp fresh_pool do
    name = :"llm_call_proto_#{System.unique_integer([:positive])}"
    start_supervised!({Finch, name: name, pools: %{default: LlmCall.Application.h2_pool_opts()}})
    name
  end

  # A TLS-free server that answers HTTP/1 text, which is what an h2c client cannot parse.
  # Cheaper and deterministic compared with depending on a public h1-only host.
  defp h1_server do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    parent = self()

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, _request} = :gen_tcp.recv(socket, 0, 10_000)
      send(parent, {:accepted, self()})
      body = ~s({"ok":true})

      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
          "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
      )

      :gen_tcp.close(socket)
    end)

    %{listen: listen, port: port, url: "http://127.0.0.1:#{port}"}
  end

  test "a plaintext origin is given an HTTP/1 pool, so no probe is needed" do
    # `pool_opts_for/1` is the cheap half: the scheme is knowable, so it decides.
    assert LlmCall.Application.pool_opts_for("http://localhost:11434")[:protocols] == [:http1]
  end

  test "downgrade/2 registers an HTTP/1 pool for one origin and keeps the rest on HTTP/2" do
    pool = fresh_pool()
    server = h1_server()
    on_exit(fn -> :gen_tcp.close(server.listen) end)

    origin = "http://127.0.0.1:#{server.port}"
    assert :ok = Protocol.downgrade(pool, origin)

    # The origin is now served, and the default pool is untouched: a different origin still
    # resolves to the HTTP/2 default.
    request = Finch.build(:get, origin <> "/v1/x", [], nil)

    assert {:ok, %Finch.Response{status: 200}} =
             Finch.request(request, pool, receive_timeout: 5_000)

    assert {:error, :not_found} = Finch.get_pool_status(pool, "https://api.example.test"),
           "downgrading one origin must not start a pool for another"
  end

  test "downgrade/2 is idempotent" do
    # A caller that downgrades on every failed request must not accumulate pools or raise.
    pool = fresh_pool()
    server = h1_server()
    on_exit(fn -> :gen_tcp.close(server.listen) end)

    origin = "http://127.0.0.1:#{server.port}"
    assert :ok = Protocol.downgrade(pool, origin)
    assert :ok = Protocol.downgrade(pool, origin)
  end

  test "downgrade/2 rejects a pool that is not running" do
    assert {:error, {:unknown_pool, LlmCall.NoSuchPoolForDowngrade}} =
             Protocol.downgrade(LlmCall.NoSuchPoolForDowngrade, "http://localhost:1")
  end
end
