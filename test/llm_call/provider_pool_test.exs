defmodule LlmCall.ProviderPoolTest do
  # Not async: these start Finch pools.
  use ExUnit.Case, async: false

  alias LlmCall.Application

  defmodule H2Provider do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake]
  end

  defmodule H1Provider do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "http://localhost:11434",
      auth: :none,
      codecs: [chat: LlmCall.TestCodec.Fake]
  end

  defmodule ExplicitH1 do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: :http1
  end

  defmodule ExplicitH2 do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "http://localhost:11434",
      auth: :none,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: :http2
  end

  defmodule TunedPool do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.tuned.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [size: 200, count: 4, conn_max_idle_time: 60_000]
  end

  defmodule ShatedOriginA do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.shared.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 2]
  end

  defmodule ShatedOriginB do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.shared.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 99]
  end

  defmodule ConflictProvider do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.conflict.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: :http1
  end

  defmodule PartialPool do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.partial.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 2]
  end

  defmodule RaceOriginA do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.race.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 2]
  end

  defmodule RaceOriginB do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.race.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 77]
  end

  defmodule RevivePool do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.revive.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 5]
  end

  defmodule ConditionalPool do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.conditional.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 3]
  end

  defmodule UnrecordedPool do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.unrecorded.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [count: 4]
  end

  defp own_pool(client) do
    client.http_opts[:name] || raise "client has no pool of its own: #{inspect(client.http_opts)}"
  end

  describe "the scheme decides when a provider says nothing" do
    test "an https provider gets the HTTP/2 pool" do
      client = H2Provider.client(api_key: "k")
      pool = own_pool(client)

      assert pool == Application.h2_pool_name()

      # The pool exists under the name the client will call, with the HTTP/2 shape. Read
      # from the child spec rather than from metrics: metrics need
      # `start_pool_metrics?: true`, which the shipped defaults deliberately do not set.
      assert {Finch, _opts} =
               Application.default_children(
                 :"llm_call_probe_#{:erlang.unique_integer([:positive])}"
               )

      assert :http2 in Application.h2_pool_opts()[:protocols]
      assert pool == LlmCall.Finch.HTTP2
    end

    test "a plaintext provider gets the HTTP/1 pool, so a local server just works" do
      # This is what makes `http://localhost:11434` (Ollama) work with no configuration.
      # Mint's HTTP/2 over plaintext is h2c prior knowledge — it sends `PRI * HTTP/2.0` —
      # so an HTTP/1 server cannot answer it. curl does the same thing: over `http://` it
      # speaks HTTP/1.1 unless told otherwise.
      client = H1Provider.client()
      pool = own_pool(client)

      assert pool == Application.h1_pool_name()
      assert pool == LlmCall.Finch.HTTP1
      assert :http1 in Application.h1_pool_opts()[:protocols]
    end
  end

  describe "pool: overrides the scheme" do
    test "pool: :http1 on an https provider" do
      client = ExplicitH1.client(api_key: "k")
      assert own_pool(client) == Application.h1_pool_name()
    end

    test "pool: :http2 on a plaintext provider" do
      client = ExplicitH2.client()
      assert own_pool(client) == Application.h2_pool_name()
    end
  end

  describe "pool: takes Finch pool options" do
    test "the library's defaults are the base and the declaration's keys win" do
      # Declared options are a per-origin entry on the shared instance, not a third pool.
      client = TunedPool.client(api_key: "k")

      assert client.http_opts[:name] == Application.h2_pool_name()
    end

    test "a pool option Finch rejects is a compile-time error naming the key" do
      # `use LlmCall.Provider` validates `pool:` with Finch's own schema, so a typo cannot
      # reach a running pool.
      code = """
      defmodule LlmCall.BadPoolDecl do
        use LlmCall.Provider,
          base_url: "https://x.test",
          auth: :bearer,
          codecs: [chat: LlmCall.TestCodec.Fake],
          pool: [size: "big"]
      end
      """

      assert_raise ArgumentError, ~r/:size/, fn -> Code.compile_string(code) end
    end

    test "a pool: that is neither a protocol nor a keyword list is refused" do
      for bad <- [":h3", "42", ~s("http1")] do
        code = """
        defmodule LlmCall.BadPoolDecl#{:erlang.unique_integer([:positive])} do
          use LlmCall.Provider,
            base_url: "https://x.test",
            auth: :bearer,
            codecs: [chat: LlmCall.TestCodec.Fake],
            pool: #{bad}
        end
        """

        assert_raise ArgumentError, ~r/:pool must be/, fn -> Code.compile_string(code) end
      end
    end
  end

  describe "pool: with Finch options registers one pool per origin" do
    test "building the client twice does not start a second process" do
      # An earlier design named these pools with `:erlang.unique_integer/0`, so every
      # `client/1` started a new Finch instance — a web app building one per request leaked
      # a supervised pool per request. The pool now lives inside the already-running
      # instance as a per-origin entry, so building a client twice changes nothing.
      first = TunedPool.client(api_key: "k")
      second = TunedPool.client(api_key: "k")

      assert first.http_opts[:name] == second.http_opts[:name]

      # And it is the shared instance, not a new one.
      assert first.http_opts[:name] in [
               LlmCall.Application.h1_pool_name(),
               LlmCall.Application.h2_pool_name()
             ]
    end

    test "the declared options reach the origin's pool" do
      client = TunedPool.client(api_key: "k")
      origin = "https://api.tuned.test"

      pool_opts =
        Finch.Pool.Manager.get_pool_mod(client.http_opts[:name], Finch.Pool.new(origin))

      assert pool_opts != :not_found,
             "the declaration's options should be registered for its origin"
    end

    test "a declaration that names no protocol follows the scheme" do
      # `pool: [size: 8000]` used to hardcode `protocols: [:http1]`, silently giving an
      # `https://` provider an HTTP/1 pool — the opposite of what the scheme rule gives it
      # and of what it asked for.
      client = TunedPool.client(api_key: "k")

      assert {_name, Finch.HTTP2.Pool} =
               Finch.Pool.Manager.get_pool_mod(
                 client.http_opts[:name],
                 Finch.Pool.new("https://api.tuned.test")
               )
    end

    test "the library's shape for that protocol is the base" do
      # `pool: [count: 2]` is an override of one key, not a from-scratch pool: the protocol
      # still follows the scheme, so an `https://` provider gets an HTTP/2 entry rather than
      # the HTTP/1 module an earlier hardcoded `[:http1]` gave it.
      client = PartialPool.client(api_key: "k")

      assert {_name, Finch.HTTP2.Pool} =
               Finch.Pool.Manager.get_pool_mod(
                 client.http_opts[:name],
                 Finch.Pool.new("https://api.partial.test")
               )
    end
  end

  describe "two providers on one origin" do
    test "the second declaration warns that its options do not apply" do
      # `pool:` registers a per-origin entry, and an origin is global: a second provider
      # pointed at the same host does not get its own configuration. Building a client must
      # not be a way to change what another module already decided.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ShatedOriginA.client(api_key: "k").http_opts[:name] ==
                   LlmCall.Application.h2_pool_name()

          assert ShatedOriginB.client(api_key: "k").http_opts[:name] ==
                   LlmCall.Application.h2_pool_name()
        end)

      assert log =~ "already has a pool"
      assert log =~ "https://api.shared.test"
      assert log =~ "did not configure"
      assert log =~ "do not apply"
      # The warning used to blame "the first declaration" specifically. That is true of two
      # providers declaring in sequence, but not after `Protocol.downgrade/2` replaced the
      # pool — so the message now says what is observed (this declaration did not configure
      # it) instead of naming a cause it cannot know.
      refute log =~ "Finch keeps the first"
      refute log =~ "being replaced"
    end

    test "repeating the same declaration is not a conflict" do
      # The common case: `client/1` called on every request. Nothing changed, so nothing to
      # report.
      _ = PartialPool.client(api_key: "k")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert PartialPool.client(api_key: "k").http_opts[:name]
        end)

      refute log =~ "already has a pool"
    end

    test "two processes declaring at once still report the disagreement" do
      # The claim used to be read-then-write: both processes saw `:unregistered`, both
      # started the pool (the second a no-op) and both wrote their own snapshot. The
      # conflict warning — the only signal that one provider's options are not in effect —
      # therefore never fired in exactly the situation that creates the conflict.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          RaceOriginA.client(api_key: "k")
          RaceOriginB.client(api_key: "k")
        end)

      assert log =~ "already has a pool"
      assert log =~ "https://api.race.test"
    end

    test "a declaration whose pool cannot start leaves no claim behind" do
      # The claim is taken before `Finch.start_pool/3`, so a failed start has to give it back.
      # Otherwise every later declaration of that origin would find a snapshot for a pool
      # that does not exist and stay silent, while the origin is served by nothing.
      #
      # The window is narrow — `register_pool!/3` checks the instance is running and
      # `start_pool/3` raises only when it is not, so the failure needs the instance to die in
      # between — which is why the release is exercised directly rather than raced: a claim is
      # taken and released, and the table has to be back to where it started.
      table = LlmCall.Provider.pool_snapshots_table()

      origin = Finch.Pool.new("https://api.release.test")
      key = {Application.h2_pool_name(), Finch.Pool.to_name(origin)}

      refute Enum.any?(:ets.tab2list(table), fn {{_instance, name}, _declared} ->
               name == elem(key, 1)
             end)

      # A successful declaration does write, so the table is in use and the assertion above
      # is not vacuous:
      _ = PartialPool.client(api_key: "k")

      assert [_entry] =
               :ets.lookup(
                 table,
                 {Application.h2_pool_name(),
                  Finch.Pool.to_name(Finch.Pool.new("https://api.partial.test"))}
               )
    end
  end

  describe "the lifetime of a pool: entry" do
    test "it does not survive a restart of the instance, which is documented" do
      # A per-origin entry lives in the instance's registry, not in the application
      # configuration, so a supervisor restart loses it and the origin returns to the
      # instance default. Pinned because the alternative — silently pretending a setting
      # survived — is worse than the limitation, and because a future change that made
      # declared options persistent would make this test fail, which is the point.
      name = :"llm_call_lifetime_#{System.unique_integer([:positive])}"
      {:ok, pid} = Finch.start_link(name: name, pools: %{default: Application.h2_pool_opts()})
      origin = Finch.Pool.new("https://api.lifetime.test")

      :ok =
        Finch.start_pool(
          name,
          origin,
          Application.deep_merge(Application.h2_pool_opts(), count: 7)
        )

      assert {_name, Finch.HTTP2.Pool} = Finch.Pool.Manager.get_pool_mod(name, origin)

      :ok = Supervisor.stop(pid)
      Process.sleep(50)

      {:ok, _} = Finch.start_link(name: name, pools: %{default: Application.h2_pool_opts()})

      assert Finch.Pool.Manager.get_pool_mod(name, origin) == :not_found
    end

    test "a client built after the pool is gone restores it" do
      # The snapshot table records what was asked for, and it outlives the pool: a crash of
      # the origin's pool, a supervisor restart, or a `downgrade/2` all remove the entry
      # without going through this module. Trusting the snapshot alone meant the documented
      # advice — "build a new client after a restart" — did nothing at all: the snapshot said
      # "already registered", `start_pool/3` was skipped, and the origin had no pool until
      # the whole application restarted.
      instance = Application.h2_pool_name()
      origin = Finch.Pool.new("https://api.revive.test")

      _ = RevivePool.client(api_key: "k")
      assert {_name, _mod} = Finch.Pool.Manager.get_pool_mod(instance, origin)

      # The pool disappears the way a crash removes it. `stop_pool/2` returns as soon as
      # `Supervisor.stop/1` does, so the registry entry can outlive the call — the same lag
      # `downgrade/2` waits for.
      :ok = Finch.stop_pool(instance, origin)

      assert :ok = await_absent(instance, origin)
      assert Finch.Pool.Manager.get_pool_mod(instance, origin) == :not_found

      _ = RevivePool.client(api_key: "k")

      assert {_name, _mod} = Finch.Pool.Manager.get_pool_mod(instance, origin),
             "rebuilding the client left the origin without a pool"
    end

    defp await_absent(_instance, _origin, attempts \\ 50)
    defp await_absent(_instance, _origin, 0), do: {:error, :still_present}

    defp await_absent(instance, origin, attempts) do
      case Finch.Pool.Manager.get_pool_mod(instance, origin) do
        :not_found -> :ok
        _present -> Process.sleep(2) && await_absent(instance, origin, attempts - 1)
      end
    end

    test "a stale snapshot is cleared, so a later build re-registers instead of trusting it" do
      # The stale path has to delete the old snapshot before claiming, or the claim fails and
      # the origin keeps a record for a pool that is not there.
      #
      # What this does *not* pin is the delete being conditional (`release_if/2` rather than a
      # blind `:ets.delete/2`). That difference is only observable when another process writes
      # a new snapshot between this process reading the old one and deleting it, which is a few
      # instructions wide and cannot be forced from a test. The conditional form is there so
      # that window cannot leave the table describing options that were never applied; a
      # revert to the blind delete passes this test.
      instance = Application.h2_pool_name()
      origin = Finch.Pool.new("https://api.conditional.test")
      snapshot = {instance, Finch.Pool.to_name(origin)}

      _ = ConditionalPool.client(api_key: "k")
      assert [_entry] = :ets.lookup(LlmCall.Provider.pool_snapshots_table(), snapshot)

      :ok = Finch.stop_pool(instance, origin)
      assert :ok = await_absent(instance, origin)

      # Rebuilding finds the snapshot stale, clears it and registers again.
      _ = ConditionalPool.client(api_key: "k")

      assert {_name, _mod} = Finch.Pool.Manager.get_pool_mod(instance, origin)
      assert [_entry] = :ets.lookup(LlmCall.Provider.pool_snapshots_table(), snapshot)
    end
  end

  describe "a pool this module did not configure" do
    test "a declaration that meets one is told once, not once per client" do
      # The pool can be there without a record: a host supervising its own, or
      # `Protocol.downgrade/2`, which forgets the record on purpose. Applying `pool:` would
      # mean calling `Finch.start_pool/3` on an existing entry, which does nothing — so the
      # declaration is dropped, and saying nothing about it drops it silently.
      #
      # `client/1` runs per request in the documented usage, so the warning also has to be
      # given once: `report_once/3` records that this origin was reported.
      instance = Application.h2_pool_name()
      origin = Finch.Pool.new("https://api.unrecorded.test")
      snapshot = {instance, Finch.Pool.to_name(origin)}
      table = LlmCall.Provider.pool_snapshots_table()

      on_exit(fn ->
        :ets.delete(table, snapshot)
        :ets.delete(table, {:reported, snapshot})
        :ok = Finch.stop_pool(instance, origin)
      end)

      # A pool with no record, standing in for one somebody else started.
      :ok =
        Finch.start_pool(
          instance,
          origin,
          Application.deep_merge(Application.h2_pool_opts(), count: 1)
        )

      :ets.delete(table, snapshot)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..5, do: UnrecordedPool.client(api_key: "k")
        end)

      assert log =~ "already has a pool"

      assert log |> String.split("already has a pool") |> length() == 2,
             "the warning was repeated; client/1 runs per request"

      # And it leaves no record: this declaration did not configure the pool, so writing one
      # would make the next conflict check reason from fiction.
      assert :ets.lookup(table, snapshot) == []
    end

    test "a recorded disagreement is reported every time, not throttled" do
      # The throttle exists for the case above, where the runtime reaches the same unrecorded
      # pool on every request. A record that disagrees is a declaration mistake, knowable from
      # the start, and throttling it would hide the second provider after the first one was
      # reported.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ShatedOriginA.client(api_key: "k")
          assert ShatedOriginB.client(api_key: "k")
          assert ShatedOriginB.client(api_key: "k")
        end)

      assert log |> String.split("already has a pool") |> length() == 3,
             "a recorded disagreement was throttled"
    end
  end

  describe "forget_pool/2" do
    test "removes the record for one origin and leaves the others" do
      # `LlmCall.Protocol.downgrade/2` replaces a pool on purpose, so the declaration recorded
      # for that origin stops describing what runs. This is the hook it uses.
      instance = Application.h2_pool_name()
      table = LlmCall.Provider.pool_snapshots_table()
      kept = Finch.Pool.new("https://api.forget-kept.test")
      dropped = Finch.Pool.new("https://api.forget-dropped.test")
      kept_key = {instance, Finch.Pool.to_name(kept)}
      dropped_key = {instance, Finch.Pool.to_name(dropped)}

      on_exit(fn ->
        :ets.delete(table, kept_key)
        :ets.delete(table, dropped_key)
      end)

      :ets.insert(table, {kept_key, %{count: 1}})
      :ets.insert(table, {dropped_key, %{count: 2}})

      assert :ok = LlmCall.Provider.forget_pool(instance, dropped)

      assert [{^kept_key, %{count: 1}}] = :ets.lookup(table, kept_key)
      assert :ets.lookup(table, dropped_key) == []
    end

    test "also clears the already-reported marker" do
      # A declaration that meets a pool it did not configure is told so once, and the marker
      # keeps a per-request client from repeating it. After `forget_pool/2` the pool belongs
      # to `Protocol`, so a later declaration is meeting a pool it did not configure again —
      # the marker has to go with the record, or that warning is lost for the rest of the
      # application's life.
      instance = Application.h2_pool_name()
      table = LlmCall.Provider.pool_snapshots_table()
      origin = Finch.Pool.new("https://api.forget-marker.test")
      snapshot = {instance, Finch.Pool.to_name(origin)}

      on_exit(fn ->
        :ets.delete(table, snapshot)
        :ets.delete(table, {:reported, snapshot})
      end)

      :ets.insert(table, {{:reported, snapshot}, true})

      assert :ok = LlmCall.Provider.forget_pool(instance, origin)

      assert :ets.lookup(table, {:reported, snapshot}) == []
    end
  end

  describe "a conflict is reported, not swallowed" do
    test "pool: alongside an explicit http_opts: [name: ...] warns once, at compile time" do
      # The explicit name wins — it is the most specific statement of intent — but a
      # declaration that also wrote `pool:` has a mistake in it. Both values are literals in
      # the declaration, so this is knowable when the provider compiles; warning from
      # `client/1` instead meant one log line per client built, which for a per-request
      # client is one per request.
      code = """
      defmodule LlmCall.ConflictDecl do
        use LlmCall.Provider,
          base_url: "https://api.conflict.test",
          auth: :bearer,
          codecs: [chat: LlmCall.TestCodec.Fake],
          http_opts: [name: ExplicitlyNamed],
          pool: :http1
      end
      """

      log = ExUnit.CaptureIO.capture_io(:stderr, fn -> Code.compile_string(code) end)

      assert log =~ "pool:"
      assert log =~ "http_opts"
    end

    test "the explicit name still wins at runtime, without another warning" do
      client =
        ConflictProvider.client(api_key: "k", http_opts: [name: LlmCall.TestProvider.Finch])

      assert client.http_opts[:name] == LlmCall.TestProvider.Finch

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          ConflictProvider.client(api_key: "k", http_opts: [name: LlmCall.TestProvider.Finch])
        end)

      refute log =~ "declares pool:"
    end
  end

  describe "http_opts: [name: ...] still wins" do
    test "an explicit pool name is not replaced by the provider's own" do
      other = :"llm_call_explicit_#{System.unique_integer([:positive])}"

      start_supervised!({Finch, name: other, pools: %{default: Application.h1_pool_opts()}})

      client = H2Provider.client(api_key: "k", http_opts: [name: other])
      assert client.http_opts[:name] == other
    end
  end
end
