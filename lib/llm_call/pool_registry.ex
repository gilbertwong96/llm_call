defmodule LlmCall.PoolRegistry do
  @moduledoc """
  Records which `pool:` options configured each origin, and reports when a declaration did
  not take effect.

  ## The rule

  A record exists only if this library configured the pool that is running now.

  `Finch.start_pool/3` returns `:ok` without touching an origin that already has a pool, so
  writing a record after calling it says nothing about which options are in force. Every
  function here keeps that distinction: the observation (`pool?`) and the record are read
  together, and a record is only written when this declaration is the one that started the
  pool.

  ## Why it is its own module

  The rule was spread across `LlmCall.Provider` (start, claim, warn) and `LlmCall.Protocol`
  (forget), and each addition to it interacted with the previous one: `LlmCall.Protocol.downgrade/2`
  forgetting a record reopened a window that the claim-first ordering had opened, and neither
  change was wrong on its own. `decide/2` is a pure function over the six states that can
  occur, so the answers are enumerable and testable without a running Finch instance.

  ## Not public

  `LlmCall.Provider` uses `register/3`; `LlmCall.Protocol` uses `forget/2`. Nothing else
  should touch the table.
  """

  alias LlmCall.HTTP

  require Logger

  @table __MODULE__.Table

  @typedoc """
  What is known about one origin, before deciding anything.

  `pool?` is whether Finch has an entry; `record` is what this library wrote, or `nil`.
  """
  @type observation :: %{pool?: boolean(), record: map() | nil}

  @typedoc """
  What to do about it.

    * `:silent` — nothing to do and nothing to say.
    * `{:start, :report}` — the pool is absent and this declaration may start it; say that it
      did not configure the pool only if a *different* declaration had claimed it.
    * `{:start, :quiet}` — as above, first claim, so nothing to report.
    * `{:warn, :once}` — the pool exists and was not configured here; say so once per origin.
    * `{:warn, :always}` — the pool exists and a different declaration configured it.
  """
  @type decision ::
          :silent
          | {:start, :report | :quiet}
          | {:warn, :once | :always}

  @doc """
  Registers `opts` for `origin` on `instance`, returning the decision it made.

  `opts` is the normalized declaration. `pool?` is passed in because Finch is the authority
  and a fake would let the two disagree.
  """
  @spec register(atom(), Finch.Pool.t(), map()) :: :ok
  def register(instance, %Finch.Pool{} = origin, opts) when is_atom(instance) do
    snapshot = snapshot(instance, origin)

    %{pool?: pool?(instance, origin), record: record(snapshot)}
    |> decide(opts)
    |> act(instance, origin, snapshot, opts)
  end

  @doc """
  The decision for one observation and one declaration. Pure.
  """
  @spec decide(observation(), map()) :: decision
  def decide(%{pool?: true, record: record}, declared) do
    cond do
      record == declared -> :silent
      # A record exists and disagrees: a declaration mistake, knowable from the start, and
      # throttling it would hide the second provider behind the first one's report.
      is_map(record) -> {:warn, :always}
      # The pool is there with nothing recorded: a host supervising its own, or a pool
      # `LlmCall.Protocol.downgrade/2` replaced and then forgot. This declaration did not
      # configure it, but a per-request client meets this on every call.
      true -> {:warn, :once}
    end
  end

  def decide(%{pool?: false, record: nil}, _declared), do: {:start, :quiet}

  def decide(%{pool?: false, record: _stale}, _declared), do: {:start, :report}

  defp act(:silent, _instance, _origin, _snapshot, _opts), do: :ok

  defp act({:warn, :always}, instance, origin, _snapshot, _opts) do
    warn(instance, origin)
  end

  defp act({:warn, :once}, instance, origin, snapshot, _opts) do
    report_once(instance, origin, snapshot)
  end

  defp act({:start, :report}, instance, origin, snapshot, opts) do
    replace(instance, origin, snapshot, opts)
  end

  defp act({:start, :quiet}, instance, origin, snapshot, opts) do
    replace(instance, origin, snapshot, opts)
  end

  # This declaration is the one that may configure the origin. The stale record — if any — is
  # removed conditionally so a value written by a concurrent rebuild survives, then the claim
  # decides which of the racers starts the pool.
  defp replace(instance, origin, snapshot, opts) do
    release_if_stale(snapshot)
    claim!(instance, origin, snapshot, opts)
  end

  defp claim!(instance, origin, snapshot, opts) do
    if claim(snapshot, opts) do
      start!(instance, origin, snapshot, opts)
    else
      # Another process claimed it first. It started the pool, so what it wrote is what runs;
      # this declaration is in effect only if it agrees.
      case record(snapshot) do
        ^opts -> :ok
        nil -> :ok
        _different -> warn(instance, origin)
      end
    end
  end

  defp start!(instance, origin, snapshot, opts) do
    :ok = Finch.start_pool(instance, origin, to_finch(opts))
    :ok
  rescue
    error ->
      # The claim has to go back, or every later declaration of this origin would see a record
      # for a pool that was never started and stay quiet about it.
      release(snapshot)
      reraise error, __STACKTRACE__
  end

  # The record is a map because it is compared for equality, and Finch wants keyword lists at
  # every level: a nested section such as `http2: [ping_interval: ...]` would arrive as a map
  # inside a map and Finch rejects it.
  defp to_finch(opts) do
    Enum.map(opts, fn {key, value} -> {key, to_finch_value(value)} end)
  end

  defp to_finch_value(value) when is_map(value), do: to_finch(value)
  defp to_finch_value(value), do: value

  @doc """
  Clears what is recorded for `origin`, because the pool that is running is no longer this
  library's declaration — `LlmCall.Protocol.downgrade/2` replaced it.
  """
  @spec forget(atom(), Finch.Pool.t()) :: :ok
  def forget(instance, %Finch.Pool{} = origin) when is_atom(instance) do
    snapshot = snapshot(instance, origin)
    release(snapshot)
    # The report marker goes too: a declaration meeting it again is meeting a pool it did not
    # configure, so it should say so once more.
    :ets.delete(table(), {:reported, snapshot})
    :ok
  rescue
    # reach:disable-next-line bare_rescue -- the table is absent before the application starts
    ArgumentError -> :ok
  end

  @doc "The ETS table, created by `LlmCall.Application.start/2`."
  @spec table() :: atom()
  def table, do: @table

  @doc """
  The record for `origin`, or `nil`. Used by tests to assert the rule without reaching into
  the table.
  """
  @spec recorded(atom(), Finch.Pool.t()) :: map() | nil
  def recorded(instance, %Finch.Pool{} = origin) when is_atom(instance) do
    record(snapshot(instance, origin))
  end

  @doc """
  Seeds a record without starting a pool, so a test can set up the state it wants to reason
  about. Not for library code: the only writers are `register/3` and `forget/2`.
  """
  @spec put_record(atom(), Finch.Pool.t(), map()) :: :ok
  def put_record(instance, %Finch.Pool{} = origin, declared) when is_atom(instance) do
    :ets.insert(table(), {snapshot(instance, origin), declared})
    :ok
  end

  defp snapshot(instance, origin), do: {instance, Finch.Pool.to_name(origin)}

  defp pool?(instance, %Finch.Pool{} = origin) do
    Finch.Pool.Manager.get_pool_mod(instance, origin) != :not_found
  rescue
    # reach:disable-next-line bare_rescue -- an unknown instance or a dead one has no pools
    _error -> false
  end

  defp record(snapshot) do
    case :ets.lookup(table(), snapshot) do
      [{^snapshot, declared}] -> declared
      [] -> nil
    end
  rescue
    # reach:disable-next-line bare_rescue -- the table is absent before the application starts
    ArgumentError -> nil
  end

  defp claim(snapshot, opts) do
    :ets.insert_new(table(), {snapshot, opts})
  rescue
    # reach:disable-next-line bare_rescue -- the table is absent before the application starts
    ArgumentError -> false
  end

  defp release(snapshot) do
    :ets.delete(table(), snapshot)
  rescue
    # reach:disable-next-line bare_rescue -- the table is absent before the application starts
    ArgumentError -> :ok
  end

  # Conditional: only the value this process read is removed, so a record another process wrote
  # after observing the same stale state is not erased. A blind delete would let this process
  # claim with its own options while the pool runs the other's.
  defp release_if_stale(snapshot) do
    case record(snapshot) do
      nil -> :ok
      current -> :ets.delete_object(table(), {snapshot, current})
    end
  rescue
    # reach:disable-next-line bare_rescue -- the table is absent before the application starts
    ArgumentError -> :ok
  end

  defp report_once(instance, origin, snapshot) do
    case record({:reported, snapshot}) do
      nil ->
        warn(instance, origin)
        :ets.insert(table(), {{:reported, snapshot}, true})
        :ok

      _already ->
        :ok
    end
  rescue
    # reach:disable-next-line bare_rescue -- the table is absent before the application starts
    ArgumentError -> :ok
  end

  defp warn(instance, origin) do
    Logger.warning(
      "#{instance} already has a pool for #{origin_url(origin)} that this declaration did " <>
        "not configure, so its `pool:` options do not apply. Two providers on one origin " <>
        "share a pool; give them the same options, or put the setting in " <>
        "`config :llm_call, :pools`."
    )
  end

  defp origin_url(%Finch.Pool{scheme: scheme, host: host, port: port}) do
    URI.to_string(%URI{scheme: to_string(scheme), host: host, port: port})
  end

  @doc false
  @spec pool_present?(atom(), Finch.Pool.t()) :: boolean()
  def pool_present?(instance, %Finch.Pool{} = origin) when is_atom(instance) do
    pool?(instance, origin)
  end

  @doc false
  @spec ensure_running(atom()) :: :ok | {:error, {:unknown_pool, atom()}}
  def ensure_running(instance) do
    if HTTP.pool_alive?(instance), do: :ok, else: {:error, {:unknown_pool, instance}}
  end
end
