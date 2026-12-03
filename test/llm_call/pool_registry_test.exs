defmodule LlmCall.PoolRegistryTest do
  # Not async: the integration tests at the bottom start Finch pools.
  use ExUnit.Case, async: false

  alias LlmCall.PoolRegistry

  @same %{count: 3, protocols: [:http2]}
  @other %{count: 99, protocols: [:http2]}

  describe "decide/2 covers every state without a running pool" do
    # The six states, enumerated. This is the point of the split: the rule was previously
    # spread over three private functions in two modules, and each fix to it interacted with
    # the last. Nothing here needs Finch.
    test "no pool, no record: this declaration starts it, nothing to report" do
      assert {:start, :quiet} = PoolRegistry.decide(%{pool?: false, record: nil}, @same)
    end

    test "no pool, stale record: this declaration starts it, and the record was a lie" do
      # The record described a pool that is gone — a crash, a supervisor restart. Saying so is
      # the only signal that whatever came before is not what runs now.
      assert {:start, :report} = PoolRegistry.decide(%{pool?: false, record: @other}, @same)
    end

    test "pool, same record: silence" do
      # The common case: `client/1` runs per request and nothing changed.
      assert :silent = PoolRegistry.decide(%{pool?: true, record: @same}, @same)
    end

    test "pool, other record: reported every time" do
      # A declaration mistake, knowable from the start. Throttling it would hide the second
      # provider behind the first one's report.
      assert {:warn, :always} = PoolRegistry.decide(%{pool?: true, record: @other}, @same)
    end

    test "pool, no record: reported once" do
      # A host supervising its own pool, or one `Protocol.downgrade/2` replaced and forgot.
      # A per-request client meets this on every call, hence :once rather than :always.
      assert {:warn, :once} = PoolRegistry.decide(%{pool?: true, record: nil}, @same)
    end

    test "a stale record is replaced even when it matches the declaration" do
      # The state, not the value, decides: a record for a pool that is not there says nothing
      # about what runs, so matching options do not make it trustworthy.
      assert {:start, :report} = PoolRegistry.decide(%{pool?: false, record: @same}, @same)
    end
  end

  describe "register/3 against a real instance" do
    setup do
      name = :"llm_call_registry_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        Finch.start_link(name: name, pools: %{default: LlmCall.Application.h2_pool_opts()})

      on_exit(fn ->
        try do
          if Process.alive?(pid), do: Supervisor.stop(pid)
        catch
          :exit, _reason -> :ok
        end
      end)

      %{instance: name}
    end

    test "the first registration starts the pool and records it", %{instance: instance} do
      origin = Finch.Pool.new("https://registry-first.test")

      assert :ok = PoolRegistry.register(instance, origin, @same)

      assert {_name, Finch.HTTP2.Pool} = Finch.Pool.Manager.get_pool_mod(instance, origin)
      assert %{pool?: true, record: @same} = observed(instance, origin)
    end

    test "a stale record is replaced, not trusted", %{instance: instance} do
      origin = Finch.Pool.new("https://registry-stale.test")
      :ok = PoolRegistry.register(instance, origin, @other)

      # The pool disappears the way a crash removes it.
      :ok = Finch.stop_pool(instance, origin)
      assert :ok = await_absent(instance, origin)

      assert :ok = PoolRegistry.register(instance, origin, @same)

      assert %{pool?: true, record: @same} = observed(instance, origin)
    end

    test "nested sections reach Finch as keyword lists", %{instance: instance} do
      # The record is a map for comparison, but Finch wants keywords at every level — a
      # `http2: %{ping_interval: ...}` inside a map is rejected. Caught by a real start.
      origin = Finch.Pool.new("https://registry-nested.test")
      declared = %{count: 1, protocols: [:http2], http2: %{ping_interval: 15_000}}

      assert :ok = PoolRegistry.register(instance, origin, declared)
      assert {_name, Finch.HTTP2.Pool} = Finch.Pool.Manager.get_pool_mod(instance, origin)
    end

    test "an origin another process configured is reported once, then silent",
         %{instance: instance} do
      origin = Finch.Pool.new("https://registry-unrecorded.test")
      :ok = Finch.start_pool(instance, origin, LlmCall.Application.h2_pool_opts())

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..4, do: PoolRegistry.register(instance, origin, @same)
        end)

      assert log |> String.split("already has a pool") |> length() == 2

      # And nothing is recorded: this declaration did not configure the pool, so writing one
      # would make the next decision reason from fiction.
      assert %{pool?: true, record: nil} = observed(instance, origin)
    end

    test "forget/2 drops both the record and the report marker", %{instance: instance} do
      origin = Finch.Pool.new("https://registry-forget.test")
      :ok = PoolRegistry.register(instance, origin, @same)

      # Report the unrecorded state once, then forget again.
      :ok = PoolRegistry.forget(instance, origin)

      log =
        ExUnit.CaptureLog.capture_log(fn -> PoolRegistry.register(instance, origin, @same) end)

      assert log =~ "already has a pool"

      :ok = PoolRegistry.forget(instance, origin)
      # The marker went with the record, so the next meeting is news again.
      again =
        ExUnit.CaptureLog.capture_log(fn -> PoolRegistry.register(instance, origin, @same) end)

      assert again =~ "already has a pool"
    end
  end

  defp observed(instance, origin) do
    %{
      pool?: PoolRegistry.pool_present?(instance, origin),
      record: :ets.lookup(PoolRegistry.table(), {instance, Finch.Pool.to_name(origin)})
    }
    |> case do
      %{pool?: pool?, record: [{_key, record}]} -> %{pool?: pool?, record: record}
      %{pool?: pool?, record: []} -> %{pool?: pool?, record: nil}
    end
  end

  defp await_absent(_instance, _origin, attempts \\ 50)
  defp await_absent(_instance, _origin, 0), do: {:error, :still_present}

  defp await_absent(instance, origin, attempts) do
    case Finch.Pool.Manager.get_pool_mod(instance, origin) do
      :not_found -> :ok
      _present -> Process.sleep(10) && await_absent(instance, origin, attempts - 1)
    end
  end
end
