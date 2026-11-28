defmodule LlmCall.Application do
  @moduledoc """
  Starts the default Finch pool.

  The pool is named `LlmCall.Finch` so the one-call path needs no setup. A caller
  that wants its own pool starts it in its own supervision tree and passes
  `http_opts: [name: MyPool]` to a provider or client; the default pool stays
  unused in that case.

  If something is already registered as `LlmCall.Finch` when this application
  starts, no second pool is started: start your own pool before `:llm_call` (add
  it to `:extra_applications` or an earlier dependency) to own the name and its
  concurrency settings.

  ## Sizing the pool

  Capacity is a property of a deployment, not of this library, so the default is
  Finch's own: `size: 50`, `count: 1`, `protocols: [:http1]`. An **HTTP/1 pool has
  no multiplexing**, so that is a hard ceiling of 50 concurrent requests per
  origin — and an LLM call holds a connection for seconds, not milliseconds. Set
  `config :llm_call, :pools` to change it:

      config :llm_call,
        pools: %{
          default: [size: 200, count: 4],
          "https://api.openai.com" => [size: 400]
        }

  The value is handed to `Finch.start_link/1` as `:pools` unchanged, so every key
  Finch documents is available: `:size`, `:count`, `:protocols`, `:conn_opts`,
  `:pool_max_idle_time`, and the `:http2` settings. Read it with
  `Application.get_env/2` rather than a compile-time read, so `config/runtime.exs`
  can set it.

  An HTTP/2 pool ignores `:size` and multiplies by `:count` instead, which is why
  this is a map rather than a number: a number would have to mean different
  things for the two protocols.

  Once every connection is checked out, a request waits `:pool_timeout` (Finch's
  default is 5 s) and then fails with `reason: :pool_timeout`. That is the signal
  to raise `:size`/`:count`, or to shed load upstream — not a provider problem, and
  the error is marked retryable because a new attempt can succeed.
  """

  use Application

  @pool LlmCall.Finch

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(default_children(), strategy: :one_for_one, name: LlmCall.Supervisor)
  rescue
    # `default_children/0` validates `config :llm_call, :pools` and raises on a bad shape.
    # A raise here is reported by `Application.ensure_all_started/1` as
    # `{:bad_return, ...}` with the reason buried in a stacktrace, so the message this
    # library wrote would reach nobody. Returning it keeps the message.
    # reach:disable-next-line bare_rescue -- the exception is returned, not swallowed
    error in ArgumentError -> {:error, error}
  end

  @doc false
  @spec default_children() :: [{Finch, keyword()}]
  def default_children, do: default_children(@pool)

  @doc """
  Returns the children to start, or none when `pool` is already registered.

  `http_opts: [name: pool]` is validated to be an atom, so this only ever sees
  one. Registration is checked here because a `Finch` child that finds the name
  taken returns `{:error, {:already_started, pid}}`, which would fail the whole
  application start rather than yield to the existing pool. The check is not
  atomic with Finch's own registration; a pool started in the same instant by
  another supervision tree is the one case this cannot order.
  """
  @spec default_children(atom()) :: [{Finch, keyword()}]
  def default_children(pool) when is_atom(pool) and not is_nil(pool) do
    if Process.whereis(pool), do: [], else: [{Finch, finch_opts(pool)}]
  end

  def default_children(pool) do
    raise ArgumentError, "a Finch pool name must be an atom, got: #{inspect(pool)}"
  end

  # `name:` alone when nothing is configured, so the zero-configuration path starts the
  # same child it always has and Finch applies its own default.
  defp finch_opts(pool) do
    case configured_pools() do
      nil -> [name: pool]
      pools -> [name: pool, pools: pools]
    end
  end

  defp configured_pools do
    case Application.get_env(:llm_call, :pools) do
      nil -> nil
      pools -> validate_pools!(pools)
    end
  end

  # Finch would accept `pools: %{}` and then fail every request at lookup; failing at
  # boot, naming the key, is strictly more useful than an empty stream of transport
  # errors later.
  defp validate_pools!(pools) do
    unless is_map(pools) and map_size(pools) > 0 do
      raise ArgumentError,
            "config :llm_call, :pools must be a map with at least one pool, " <>
              "for example %{default: [size: 200]}, got: #{inspect(pools)}"
    end

    Enum.each(pools, fn {key, opts} -> validate_pool!(key, opts) end)

    pools
  end

  # Finch validates its own schema, so this asks it rather than restating the rules here.
  # Both halves matter: a bad *destination* (`Finch.Pool.new/1`) raises `ArgumentError`, and
  # a bad *value* (`Finch.cast_pool_opts/1`) returns a `NimbleOptions.ValidationError`.
  # Neither is caught by `start/2` if it happens later, because by then the supervisor has
  # wrapped it in `{:failed_to_start_child, LlmCall.Finch, ...}` — so both are checked
  # before the child spec is built.
  defp validate_pool!(key, opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "config :llm_call, :pools #{inspect(key)} entry must be a keyword list of " <>
              "Finch pool options, got: #{inspect(opts)}"
    end

    validate_destination!(key)
    validate_pool_opts!(key, opts)
  end

  # `:default` is Finch's own destination and `Finch.Pool.new/1` rejects it, so it is the
  # one key that needs no cast.
  defp validate_destination!(:default), do: :ok

  # `Finch.Pool.new/1` raises `ArgumentError` for anything that is not a URL it can parse.
  # That message names `Finch.Pool.new/2`, which the operator never called — they wrote a
  # key in `config :llm_call, :pools` — so the key is named here and the original text kept.
  # `reraise` rather than `raise`: the stacktrace should still point at Finch's check.
  defp validate_destination!(key) do
    Finch.Pool.new(key)
  rescue
    # reach:disable-next-line bare_rescue -- re-raised, never swallowed
    error in ArgumentError ->
      reraise ArgumentError,
              [
                message:
                  "config :llm_call, :pools #{inspect(key)} is not a valid pool " <>
                    "destination: " <> Exception.message(error)
              ],
              __STACKTRACE__
  end

  defp validate_pool_opts!(key, opts) do
    case Finch.cast_pool_opts(opts) do
      {:ok, _validated} ->
        :ok

      {:error, error} ->
        raise ArgumentError,
              "config :llm_call, :pools #{inspect(key)} entry is invalid: " <>
                Exception.message(error)
    end
  end
end
