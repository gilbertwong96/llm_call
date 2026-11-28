defmodule LlmCall.ApplicationPoolConfigTest do
  # Not async: these tests read and write `config :llm_call, :pools`, which is
  # application-global.
  use ExUnit.Case, async: false

  setup do
    previous = Elixir.Application.get_env(:llm_call, :pools)
    on_exit(fn -> restore(previous) end)
    :ok
  end

  defp restore(nil), do: Elixir.Application.delete_env(:llm_call, :pools)
  defp restore(value), do: Elixir.Application.put_env(:llm_call, :pools, value)

  describe "the default pool's capacity is deployment configuration" do
    test "with nothing configured the child is exactly what it was before" do
      # The zero-configuration path must stay byte-identical: no `pools:` key, so Finch
      # applies its own default (size 50, count 1) and this library has no opinion.
      assert LlmCall.Application.default_children(LlmCall.UnconfiguredTestPool) == [
               {Finch, name: LlmCall.UnconfiguredTestPool}
             ]
    end

    test "a configured pool size reaches Finch" do
      Elixir.Application.put_env(:llm_call, :pools, %{default: [size: 200, count: 4]})

      assert LlmCall.Application.default_children(LlmCall.SizedTestPool) == [
               {Finch, name: LlmCall.SizedTestPool, pools: %{default: [size: 200, count: 4]}}
             ]
    end

    test "the configuration is read at boot, not at compile time" do
      # Pool sizing is a property of a deployment, so `config/runtime.exs` has to be able
      # to set it. `Application.compile_env/3` would bake in the compile-time value and
      # silently ignore the runtime one.
      Elixir.Application.put_env(:llm_call, :pools, %{default: [size: 7]})
      assert [{Finch, opts}] = LlmCall.Application.default_children(LlmCall.RuntimeTestPool)
      assert opts[:pools] == %{default: [size: 7]}

      Elixir.Application.put_env(:llm_call, :pools, %{default: [size: 9]})
      assert [{Finch, opts}] = LlmCall.Application.default_children(LlmCall.RuntimeTestPool)
      assert opts[:pools] == %{default: [size: 9]}
    end

    test "pools other than :default are passed through untouched" do
      # `protocols` and per-origin pool keys are Finch's vocabulary; this library must not
      # reduce them to a size number, because an HTTP/2 pool's capacity is `count`, not
      # `size`.
      pools = %{
        "https://api.openai.com" => [size: 80],
        default: [size: 4, protocols: [:http2]]
      }

      Elixir.Application.put_env(:llm_call, :pools, pools)

      assert [{Finch, opts}] = LlmCall.Application.default_children(LlmCall.ProtocolsTestPool)
      assert opts[:pools] == pools
    end

    test "a claimed name still wins over the configuration" do
      # A host that starts its own `LlmCall.Finch` before this application owns the name
      # and its settings, so this library starts nothing and the config has no effect.
      Elixir.Application.put_env(:llm_call, :pools, %{default: [size: 200]})
      {:ok, server} = Agent.start_link(fn -> :ok end, name: LlmCall.ClaimedPoolTestName)

      assert LlmCall.Application.default_children(LlmCall.ClaimedPoolTestName) == []
      Agent.stop(server)
    end

    test "a configuration that is not a map is a clear error, not a Finch crash" do
      for bad <- [[size: 200], 200, "big"] do
        Elixir.Application.put_env(:llm_call, :pools, bad)

        assert_raise ArgumentError, ~r/config :llm_call, :pools must be a map/, fn ->
          LlmCall.Application.default_children(LlmCall.MalformedTestPool)
        end
      end
    end

    test "an empty map is rejected, because it would start no pool at all" do
      # Finch accepts `pools: %{}` and then fails every request at lookup time. Failing at
      # boot with the reason is strictly better.
      Elixir.Application.put_env(:llm_call, :pools, %{})

      assert_raise ArgumentError, ~r/must be a map with at least one pool/, fn ->
        LlmCall.Application.default_children(LlmCall.EmptyTestPool)
      end
    end

    test "a value Finch would reject is rejected here, with Finch's own wording" do
      # `validate_pools!` used to check only that an entry is a keyword list, so a bad
      # *value* travelled on and blew up inside `Finch.start_link/1`. That raise is a
      # `NimbleOptions.ValidationError`, which is not an `ArgumentError`, so `start/2`'s
      # rescue did not catch it either: the operator got
      # `{:failed_to_start_child, LlmCall.Finch, ...}` with the reason three levels down.
      # `Finch.cast_pool_opts/1` runs Finch's own schema, so the message is Finch's and it
      # fails here, before the supervisor is involved.
      for {value, expected} <- [
            {[size: 0], ":size"},
            {[size: "big"], ":size"},
            {[count: -1], ":count"},
            {[protocol: [:http2]], ":protocol"},
            {[protocols: [:http3]], ":protocols"},
            {[nope: 1], "unknown options"}
          ] do
        Elixir.Application.put_env(:llm_call, :pools, %{default: value})

        error =
          assert_raise ArgumentError, fn ->
            LlmCall.Application.default_children(LlmCall.ValueValidationTestPool)
          end

        assert Exception.message(error) =~ expected,
               "expected #{inspect(value)} to name #{expected}, got: " <>
                 Exception.message(error)

        assert Exception.message(error) =~ "config :llm_call, :pools",
               "the message should name the key the operator has to change"
      end
    end

    test "a pool entry that is not a keyword list is a clear error" do
      Elixir.Application.put_env(:llm_call, :pools, %{default: %{size: 200}})

      assert_raise ArgumentError, ~r/:pools :default entry must be a keyword list/, fn ->
        LlmCall.Application.default_children(LlmCall.BadEntryTestPool)
      end
    end
  end
end
