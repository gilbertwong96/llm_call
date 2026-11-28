defmodule LlmCall.ApplicationPoolConfigTest do
  # Not async: these read and write `config :llm_call, :pools`, which is application-global.
  use ExUnit.Case, async: false

  alias LlmCall.Application

  setup do
    previous = Elixir.Application.get_env(:llm_call, :pools)
    on_exit(fn -> restore(previous) end)
    :ok
  end

  defp restore(nil), do: Elixir.Application.delete_env(:llm_call, :pools)
  defp restore(value), do: Elixir.Application.put_env(:llm_call, :pools, value)

  # A name that is free, so `default_children/1` reads the configuration instead of
  # short-circuiting on a taken pool.
  defp probe_name, do: :"llm_call_pool_probe_#{System.unique_integer([:positive])}"

  # The suite's pools are already running, so `default_children/1` yields to them.
  # `resolved_pool_opts/1` is the same resolution without starting anything.
  defp h1_opts, do: Application.resolved_pool_opts(LlmCall.Finch.HTTP1)
  defp h2_opts, do: Application.resolved_pool_opts(LlmCall.Finch.HTTP2)

  describe "with nothing configured" do
    test "the HTTP/2 pool is the library's own shape" do
      assert h2_opts() == Application.h2_pool_opts()
      assert Application.h2_pool_opts()[:protocols] == [:http2]

      assert Application.h2_pool_opts()[:http2][:ping_interval] ==
               Application.default_ping_interval()
    end

    test "the HTTP/1 pool is the library's own shape" do
      assert Application.h1_pool_opts()[:protocols] == [:http1]
      assert Application.h1_pool_opts()[:size] == Application.default_pool_size()
    end
  end

  describe "config :llm_call, :pools" do
    test "overrides one pool by name and leaves the other alone" do
      # The configuration is merged onto the library's shape, so a host that only wants a
      # higher HTTP/1 ceiling says just that.
      Elixir.Application.put_env(:llm_call, :pools, %{LlmCall.Finch.HTTP1 => [size: 200]})

      assert h1_opts()[:size] == 200
      # Everything else from the base survives.
      assert h1_opts()[:protocols] == [:http1]
      assert h1_opts()[:count] == Application.default_pool_count()
    end

    test "a nested http2: section is merged, not replaced" do
      # A flat keyword merge would drop `ping_interval` when the host sets only
      # `max_connection_age`, which is the one thing a nested map has to get right.
      Elixir.Application.put_env(:llm_call, :pools, %{
        LlmCall.Finch.HTTP2 => [http2: [max_connection_age: 60_000]]
      })

      http2 = h2_opts()[:http2]
      assert http2[:max_connection_age] == 60_000
      assert http2[:ping_interval] == Application.default_ping_interval()
    end

    test "an explicit ping_interval wins, including opting out" do
      for value <- [5_000, :infinity] do
        Elixir.Application.put_env(:llm_call, :pools, %{
          LlmCall.Finch.HTTP2 => [http2: [ping_interval: value]]
        })

        assert h2_opts()[:http2][:ping_interval] == value
      end
    end

    test "it is read at boot, not at compile time" do
      Elixir.Application.put_env(:llm_call, :pools, %{LlmCall.Finch.HTTP1 => [size: 7]})
      assert h1_opts()[:size] == 7

      Elixir.Application.put_env(:llm_call, :pools, %{LlmCall.Finch.HTTP1 => [size: 9]})
      assert h1_opts()[:size] == 9
    end
  end

  describe "what it rejects" do
    test "a value that is not a map" do
      for bad <- [[size: 200], 200, "big"] do
        Elixir.Application.put_env(:llm_call, :pools, bad)

        assert_raise ArgumentError, ~r/must be a map with at least one pool/, fn ->
          Application.default_children(probe_name())
        end
      end
    end

    test "an empty map" do
      Elixir.Application.put_env(:llm_call, :pools, %{})

      assert_raise ArgumentError, ~r/must be a map with at least one pool/, fn ->
        Application.default_children(probe_name())
      end
    end

    test "a key that is not one of the library's pools" do
      # A mistyped name would otherwise start a pool nobody calls, and the intended one
      # would silently keep the default.
      Elixir.Application.put_env(:llm_call, :pools, %{default: [size: 200]})

      error =
        assert_raise ArgumentError, fn -> Application.default_children(probe_name()) end

      assert Exception.message(error) =~ "must key on"
      assert Exception.message(error) =~ "LlmCall.Finch.HTTP1"
    end

    test "an entry that is not a keyword list" do
      Elixir.Application.put_env(:llm_call, :pools, %{LlmCall.Finch.HTTP1 => %{size: 200}})

      assert_raise ArgumentError, ~r/must be a keyword list/, fn ->
        Application.default_children(probe_name())
      end
    end

    test "a value Finch would reject, with Finch's own wording" do
      for {value, expected} <- [
            {[size: 0], ":size"},
            {[size: "big"], ":size"},
            {[count: -1], ":count"},
            {[protocols: [:http3]], ":protocols"},
            {[nope: 1], "unknown options"}
          ] do
        Elixir.Application.put_env(:llm_call, :pools, %{LlmCall.Finch.HTTP1 => value})

        error =
          assert_raise ArgumentError, fn -> Application.default_children(probe_name()) end

        assert Exception.message(error) =~ expected,
               "expected #{inspect(value)} to name #{expected}, got: " <>
                 Exception.message(error)

        assert Exception.message(error) =~ "config :llm_call, :pools"
      end
    end
  end

  describe "a name that is already registered" do
    test "wins over the configuration, because the host owns it" do
      Elixir.Application.put_env(:llm_call, :pools, %{LlmCall.Finch.HTTP1 => [size: 200]})
      {:ok, server} = Agent.start_link(fn -> :ok end, name: LlmCall.ClaimedPoolTestName)

      assert Application.default_children(LlmCall.ClaimedPoolTestName) == []
      Agent.stop(server)
    end
  end
end
