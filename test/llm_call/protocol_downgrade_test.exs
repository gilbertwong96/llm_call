defmodule LlmCall.ProtocolDowngradeTest do
  # Not async: starts Finch pools and touches the default pool's name.
  use ExUnit.Case, async: false

  alias LlmCall.Protocol

  # `Finch.start_pool/3` starts a DynamicSupervisor child, so the registry entry appears just
  # after it returns. Polling for the expected module keeps the assertions about behaviour
  # rather than about timing.
  # `expected` is the pool module; the entry's name tuple is not asserted, since it is an
  # implementation detail of Finch's registry.
  defp await_pool_mod(pool, origin, expected, attempts \\ 50) do
    case Finch.Pool.Manager.get_pool_mod(pool, Finch.Pool.new(origin)) do
      {_name, ^expected} ->
        expected

      other when attempts == 0 ->
        flunk("expected #{inspect(expected)} for #{origin}, got #{inspect(other)}")

      _other ->
        Process.sleep(10)
        await_pool_mod(pool, origin, expected, attempts - 1)
    end
  end

  defp await_metrics(pool, origin, attempts \\ 50) do
    case Finch.get_pool_status(pool, origin) do
      {:ok, metrics} ->
        metrics

      _other when attempts == 0 ->
        flunk("no pool metrics for #{origin}")

      _other ->
        Process.sleep(10)
        await_metrics(pool, origin, attempts - 1)
    end
  end

  # Not `start_supervised!/1`: `downgrade/2` calls `Finch.stop_pool/2`, which stops a child of
  # this instance. Under `start_supervised!` that is reported as a failed child of the test's
  # own supervisor and takes the test process with it, which is an artefact of the fixture
  # rather than of the behaviour under test.
  defp fresh_pool do
    name = :"llm_call_proto_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Finch.start_link(name: name, pools: %{default: LlmCall.Application.h2_pool_opts()})

    on_exit(fn ->
      # `Stop` is not idempotent and the pool's own children may already be gone.
      try do
        if Process.alive?(pid), do: Supervisor.stop(pid)
      catch
        :exit, _reason -> :ok
      end
    end)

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

  describe "when the origin already has an HTTP/2 pool" do
    # The whole point of `downgrade/2`: the origin was served by the HTTP/2 pool and the
    # request failed because the host speaks only HTTP/1.1. `Finch.start_pool/3` is a no-op
    # when the origin already has a pool, so every test that used a fresh pool was asserting
    # the case that never happens.
    test "the origin is switched to HTTP/1, not left on HTTP/2" do
      pool = fresh_pool()
      origin = "https://was-h1-only.example.test"
      finch_pool = Finch.Pool.new(origin)

      # The origin is on HTTP/2, which is what a real deployment looks like before the
      # first request discovers the mismatch.
      :ok = Finch.start_pool(pool, finch_pool, LlmCall.Application.h2_pool_opts())
      assert Finch.HTTP2.Pool = await_pool_mod(pool, origin, Finch.HTTP2.Pool)

      assert :ok = Protocol.downgrade(pool, origin)

      assert Finch.HTTP1.Pool = await_pool_mod(pool, origin, Finch.HTTP1.Pool),
             "downgrade/2 left the origin on HTTP/2, so it did nothing"
    end

    test "the instance default is untouched" do
      # Only the one origin is corrected; every other host keeps the pool the scheme gave it.
      pool = fresh_pool()
      corrected = "https://corrected.example.test"
      :ok = Finch.start_pool(pool, Finch.Pool.new(corrected), LlmCall.Application.h2_pool_opts())

      assert :ok = Protocol.downgrade(pool, corrected)

      assert Finch.HTTP1.Pool = await_pool_mod(pool, corrected, Finch.HTTP1.Pool)

      # An origin with no entry of its own resolves through the instance's `:default`, which
      # stays HTTP/2 — so what matters is that no HTTP/1 entry was created for it.
      assert Finch.Pool.Manager.get_pool_mod(
               pool,
               Finch.Pool.new("https://untouched.example.test")
             ) == :not_found
    end

    test "the HTTP/1 ceiling is applied, not the HTTP/2 shape" do
      # HTTP/2 ignores `:size`, so inheriting the shape would give the corrected origin a
      # pool with no usable connection limit.
      pool = fresh_pool()
      origin = "https://sized.example.test"
      :ok = Finch.start_pool(pool, Finch.Pool.new(origin), LlmCall.Application.h2_pool_opts())

      assert :ok = Protocol.downgrade(pool, origin, start_pool_metrics?: true)
      assert Finch.HTTP1.Pool = await_pool_mod(pool, origin, Finch.HTTP1.Pool)

      # `h1_pool_opts/0` sets `protocols: [:http1]`; inheriting the HTTP/2 shape would have
      # carried `count: 1` and no `:size` at all. Metrics are registered by the pool process
      # itself, so this polls rather than reading once.
      metrics = await_metrics(pool, origin)
      assert [%Finch.HTTP1.PoolMetrics{pool_size: size} | _] = List.wrap(metrics)
      assert size == LlmCall.Application.default_pool_size()
    end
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

  test "origin_of/1 gives the origin Finch keys a pool on" do
    # The documented recovery has to name the origin, and `base_url` carries a path that is
    # not part of pool identity. This is the helper that example needs.
    client =
      LlmCall.TestProvider.client(
        api_key: "k",
        base_url: "https://api.example.test/v1",
        http_opts: [name: LlmCall.TestProvider.Finch]
      )

    assert Protocol.origin_of(client) == "https://api.example.test"
  end

  test "origin_of/1 keeps an explicit port, because it is part of the key" do
    client =
      LlmCall.TestProvider.client(
        api_key: "k",
        base_url: "https://api.example.test:8443/v1",
        http_opts: [name: LlmCall.TestProvider.Finch]
      )

    assert Protocol.origin_of(client) == "https://api.example.test:8443"
  end

  test "origin_of/1 refuses a base_url that has no origin" do
    # The `@spec` promises a `String.t()`, and `String.t()` cannot be empty here: an empty
    # origin would be handed to `downgrade/2`, which raises with a message about a URL the
    # caller never wrote. Failing where the value is derived names the actual input.
    for bad <- ["not-a-url", "", "https://"] do
      client = %LlmCall.Client{
        provider: LlmCall.TestProvider,
        codecs: %{},
        base_url: bad,
        headers: [],
        http_opts: [],
        timeout: 5_000,
        config: %LlmCall.Config{}
      }

      assert_raise ArgumentError, ~r/cannot find an origin in/, fn ->
        Protocol.origin_of(client)
      end
    end
  end

  test "the documented recovery works end to end" do
    # `protocol.ex`'s moduledoc shows this shape; it used to call
    # `LlmCall.Client.origin/1`, which does not exist.
    pool = fresh_pool()
    server = h1_server()
    on_exit(fn -> :gen_tcp.close(server.listen) end)

    client = %LlmCall.Client{
      provider: LlmCall.TestProvider,
      codecs: %{chat: LlmCall.TestCodec.Fake},
      base_url: "http://127.0.0.1:#{server.port}/v1",
      headers: [],
      http_opts: [name: pool],
      timeout: 5_000,
      config: %LlmCall.Config{}
    }

    origin = Protocol.origin_of(client)
    assert :ok = Protocol.downgrade(pool, origin)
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

  test "a second downgrade applies the new options" do
    # It used to warn that the configuration "is being replaced" while `Finch.start_pool/3`
    # silently did nothing. Now the pool is stopped and started, so the options take effect.
    pool = fresh_pool()
    origin = "https://second.example.test"
    finch_pool = Finch.Pool.new(origin)

    assert :ok = Protocol.downgrade(pool, origin, start_pool_metrics?: true, size: 5)

    assert [%Finch.HTTP1.PoolMetrics{pool_size: 5} | _] =
             List.wrap(elem(Finch.get_pool_status(pool, origin), 1))

    assert :ok = Protocol.downgrade(pool, origin, start_pool_metrics?: true, size: 11)

    assert [%Finch.HTTP1.PoolMetrics{pool_size: 11} | _] =
             List.wrap(elem(Finch.get_pool_status(pool, origin), 1))

    assert {_name, Finch.HTTP1.Pool} = Finch.Pool.Manager.get_pool_mod(pool, finch_pool)
  end

  test "downgrade/2 rejects a pool that is not running" do
    assert {:error, {:unknown_pool, LlmCall.NoSuchPoolForDowngrade}} =
             Protocol.downgrade(LlmCall.NoSuchPoolForDowngrade, "http://localhost:1")
  end

  describe "an origin already on HTTP/1 is left running" do
    test "a repeated downgrade does not restart the pool" do
      # It used to stop and restart a healthy pool on every call, which kills whatever is in
      # flight on that origin. A caller that corrects on every failed request would do this
      # once per request, forever, because the correction never converges.
      #
      # No options: that is the documented recovery shape, and the shape the short circuit
      # has to cover. An earlier version read the pool's configuration back to compare it,
      # which needs `start_pool_metrics?` — so with the default options the short circuit
      # never fired and the bug survived the test that was meant to catch it.
      pool = fresh_pool()
      origin = "https://converge.example.test"

      assert :ok = Protocol.downgrade(pool, origin)
      assert Finch.HTTP1.Pool = await_pool_mod(pool, origin, Finch.HTTP1.Pool)

      # Pool identity is the assertion: a restart produces a new supervisor pid even if every
      # observable option would match afterwards.
      {pid, _name, _mod, _count} =
        Finch.Pool.Manager.get_pool_supervisor(pool, Finch.Pool.new(origin))

      assert :ok = Protocol.downgrade(pool, origin)

      assert {^pid, _name, _mod, _count} =
               Finch.Pool.Manager.get_pool_supervisor(pool, Finch.Pool.new(origin)),
             "a second downgrade of an HTTP/1 origin restarted the pool"
    end

    test "options are applied even when the origin is already on HTTP/1" do
      # "Already on HTTP/1" is not "already correct": a caller asking for a specific
      # configuration gets it, or the ceiling becomes unchangeable.
      pool = fresh_pool()
      origin = "https://reoption.example.test"

      assert :ok = Protocol.downgrade(pool, origin, start_pool_metrics?: true, size: 3)
      assert :ok = Protocol.downgrade(pool, origin, start_pool_metrics?: true, size: 9)

      assert [%Finch.HTTP1.PoolMetrics{pool_size: 9} | _] =
               List.wrap(elem(Finch.get_pool_status(pool, origin), 1))
    end
  end

  describe "the recorded declaration is dropped" do
    test "after a correction, the snapshot no longer describes the running pool" do
      # The snapshot records what a provider declaration asked Finch for. `downgrade/2`
      # replaces the pool deliberately, so the record becomes fiction — and it is the record
      # that a later conflict warning reasons from, so it would blame the wrong declaration.
      pool = fresh_pool()
      origin = "https://api.forget.test"
      finch_pool = Finch.Pool.new(origin)
      snapshot = {pool, Finch.Pool.to_name(finch_pool)}
      table = LlmCall.Provider.pool_snapshots_table()
      on_exit(fn -> :ets.delete(table, snapshot) end)

      # Stand in for a provider that registered HTTP/2 options on this instance.
      :ets.insert(table, {snapshot, %{count: 1, protocols: [:http2]}})
      :ok = Finch.start_pool(pool, finch_pool, LlmCall.Application.h2_pool_opts())

      assert :ok = Protocol.downgrade(pool, origin)

      assert :ets.lookup(table, snapshot) == [],
             "downgrade/2 left a snapshot describing a pool it replaced"
    end

    test "an origin left alone keeps its snapshot" do
      # The short circuit does not touch the pool, so it must not touch the record either.
      pool = fresh_pool()
      origin = "https://api.keep.test"
      snapshot = {pool, Finch.Pool.to_name(Finch.Pool.new(origin))}
      table = LlmCall.Provider.pool_snapshots_table()
      on_exit(fn -> :ets.delete(table, snapshot) end)

      assert :ok = Protocol.downgrade(pool, origin)

      declared = %{size: 50, count: 1, protocols: [:http1]}
      :ets.insert(table, {snapshot, declared})

      assert :ok = Protocol.downgrade(pool, origin)

      assert [{^snapshot, ^declared}] = :ets.lookup(table, snapshot)
    end
  end

  describe "a correction that cannot take" do
    test "an origin that is not an http(s) URL is reported, not raised" do
      # `Finch.Pool.new/1` raises ArgumentError for an unknown scheme, and that escaped a
      # function whose `@spec` promises a return value.
      pool = fresh_pool()
      assert {:error, {:unknown_origin, _origin}} = Protocol.downgrade(pool, "ftp://nope.test")
    end

    test ":ok is only returned for an origin that really is on HTTP/1" do
      # The retry arms used to be ordered so that a bare `other when attempts > 1` swallowed
      # the two `:not_found` clauses below it, and the surviving `:not_found -> :ok` arm made
      # "the origin was never configured" indistinguishable from "the correction worked".
      # Exhausting the budget cannot be forced through the public API — `start_pool/3` either
      # raises or registers — so what is pinned here is the invariant the ordering broke:
      # a `:ok` always leaves the origin on the module it claims.
      pool = fresh_pool()

      for origin <- [
            "https://invariant-a.example.test",
            "https://invariant-b.example.test"
          ] do
        assert :ok = Protocol.downgrade(pool, origin)

        assert {_name, Finch.HTTP1.Pool} =
                 Finch.Pool.Manager.get_pool_mod(pool, Finch.Pool.new(origin)),
               "downgrade/2 returned :ok for an origin that is not on HTTP/1"
      end
    end
  end
end
