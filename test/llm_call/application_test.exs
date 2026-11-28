defmodule LlmCall.ApplicationTest do
  use ExUnit.Case, async: true

  alias LlmCall.Application

  test "both pools are already started, so nothing is started twice" do
    assert Application.default_children() == []
    assert Process.whereis(LlmCall.Finch.HTTP1) != nil
    assert Process.whereis(LlmCall.Finch.HTTP2) != nil
  end

  test "an unclaimed name gets a Finch child with the HTTP/2 default pool" do
    assert {Finch, opts} = Application.default_children(LlmCall.UnclaimedTestPool)
    assert opts[:name] == LlmCall.UnclaimedTestPool
    assert opts[:pools][:default] == Application.h2_pool_opts()
  end

  test "a claimed name is left alone" do
    {:ok, server} =
      Agent.start_link(fn -> :ok end, name: LlmCall.ClaimedTestPool)

    assert Application.default_children(LlmCall.ClaimedTestPool) == []
    Agent.stop(server)
  end

  test "a pool name that is not an atom is a clear error" do
    assert_raise ArgumentError, ~r/must be an atom/, fn ->
      Application.default_children({:via, Registry, {LlmCall.Registry, :pool}})
    end

    assert_raise ArgumentError, ~r/must be an atom/, fn ->
      Application.default_children(nil)
    end
  end
end
