defmodule LlmCall.ApplicationBootTest do
  # Not async: it stops and starts `:llm_call`, which is application-global.
  use ExUnit.Case, async: false

  # The failure path of `start/2`. `Application.ensure_all_started/1` reports a raise out
  # of `start/2` as `{:bad_return, ...}`, with the reason buried in a stacktrace — so the
  # message this library writes for a bad `config :llm_call, :pools` would reach nobody.
  # `start/2` converts the raise into an error tuple instead, and this is the test that
  # goes through the whole real path: the application is stopped, so `LlmCall.Finch` is
  # free and `default_children/0` actually reads the configuration.

  setup do
    previous = Elixir.Application.get_env(:llm_call, :pools)

    on_exit(fn ->
      case previous do
        nil -> Elixir.Application.delete_env(:llm_call, :pools)
        value -> Elixir.Application.put_env(:llm_call, :pools, value)
      end

      # Leave the suite's own application running whatever happened above.
      {:ok, _} = Elixir.Application.ensure_all_started(:llm_call)
    end)

    :ok
  end

  defp boot_with(pools) do
    # A failed boot leaves the application stopped *and* the bad configuration in place, so
    # the next attempt restarts it from a clean, running state first — otherwise the
    # restart below would fail on the previous iteration's configuration.
    Elixir.Application.delete_env(:llm_call, :pools)
    {:ok, _} = Elixir.Application.ensure_all_started(:llm_call)

    Elixir.Application.put_env(:llm_call, :pools, pools)
    :ok = Elixir.Application.stop(:llm_call)
    Elixir.Application.ensure_all_started(:llm_call)
  end

  # `ensure_all_started/1` reports a failed child as `{reason, {module, :start, args}}`,
  # which is the tuple `start/2` returned. A raise instead of a return would arrive as
  # `{:bad_return, ...}` here and the message would be lost.
  defp assert_boot_error(pools) do
    assert {:error,
            {:llm_call,
             {%ArgumentError{message: message}, {LlmCall.Application, :start, [:normal, []]}}}} =
             boot_with(pools),
           "expected an ArgumentError error tuple for #{inspect(pools)}"

    assert message =~ "config :llm_call, :pools"
    message
  end

  test "a bad :pools entry is an error tuple carrying the message, not a :bad_return" do
    message = assert_boot_error(%{LlmCall.Finch.HTTP1 => %{size: 200}})
    assert message =~ "must be a keyword list of Finch pool options"
  end

  test "a :pools value that is not a map is reported the same way" do
    # One shape per test, not a `for`: a failed boot leaves `:llm_call` stopped, and the
    # next `ensure_all_started/1` in the loop then reports a different tuple shape. The
    # other shapes are covered by `application_pool_config_test.exs`, which calls
    # `default_children/1` directly.
    message = assert_boot_error(size: 200)
    assert message =~ "must be a map with at least one pool"
  end

  test "a value Finch would reject is reported the same clean way" do
    # These are the shapes that used to skip the validator: it checked only that an entry
    # was a keyword list, so a bad value reached `Finch.start_link/1`, raised a
    # `NimbleOptions.ValidationError` (not an `ArgumentError`), and arrived as
    # `{:failed_to_start_child, LlmCall.Finch, ...}` with the reason three levels down.
    for {label, pools} <- [
          {"size: 0", %{LlmCall.Finch.HTTP1 => [size: 0]}},
          {"count: -1", %{LlmCall.Finch.HTTP1 => [count: -1]}},
          {"unknown key", %{LlmCall.Finch.HTTP1 => [nope: 1]}},
          {"bad protocols", %{LlmCall.Finch.HTTP1 => [protocols: [:http3]]}},
          {"unknown pool name", %{LlmCall.NotAPool => [size: 2]}},
          {"not a keyword list", %{LlmCall.Finch.HTTP1 => %{size: 2}}}
        ] do
      message = assert_boot_error(pools)
      assert message =~ "config :llm_call, :pools", "#{label}: message should name the key"
    end
  end

  test "a valid configuration starts the application" do
    assert {:ok, _} = boot_with(%{LlmCall.Finch.HTTP1 => [size: 4]})
    assert Process.whereis(LlmCall.Finch.HTTP1) != nil
    assert Process.whereis(LlmCall.Finch.HTTP2) != nil
    assert Process.whereis(LlmCall.Supervisor) != nil
  end
end
