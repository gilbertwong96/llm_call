defmodule LlmCall.Application do
  @moduledoc """
  Starts the two Finch pools this library calls through.

  There are two, because a protocol is a property of the transport and a pool picks one:

    * `LlmCall.Finch.HTTP2` — one connection that multiplexes, plus keep-alive PINGs.
      Serves `https://`.
    * `LlmCall.Finch.HTTP1` — `size` connections with no multiplexing. Serves `http://`.

  A provider that says nothing is routed by its `base_url` scheme, which is what curl
  does: `https://` negotiates HTTP/2 through ALPN, and `http://` is HTTP/1.1. The split
  exists because HTTP/2 over plaintext is `h2c` — there is no ALPN, so Mint assumes prior
  knowledge and sends `PRI * HTTP/2.0` to a server that is speaking HTTP/1 text.

  A provider can override the choice with `pool:`:

      use LlmCall.Provider,
        base_url: "http://localhost:11434",
        auth: :none,
        codecs: [chat: LlmCall.Dialect.OpenAI.Chat],
        pool: :http1                      # or :http2

      pool: [size: 200, count: 4]         # Finch's own keys, on top of the defaults

  A host that wants its own pool starts it in its own supervision tree and passes
  `http_opts: [name: MyPool]` to a provider or client; these stay unused in that case.
  If either name is taken when this application starts, that pool is left alone.

  ## Overriding the defaults

  `config :llm_call, :pools` may override either pool by name, with Finch's own keys:

      config :llm_call,
        pools: %{
          LlmCall.Finch.HTTP1 => [size: 200],
          LlmCall.Finch.HTTP2 => [count: 2]
        }

  The library's own shape is the base and the configuration is merged onto it, so a host
  that only wants a higher HTTP/1 ceiling says just that. See `h1_pool_opts/0` and
  `h2_pool_opts/0` for what the base is.

  ## Why these numbers

  Capacity is a property of a deployment, not of a library, so neither pool is sized
  generously. What *is* a library's business is the shape: HTTP/2 ignores `:size` and
  only `:count` adds connections, while HTTP/1 has no multiplexing at all, so `size` is a
  hard ceiling.

  On the HTTP/2 pool the keep-alive PING is the one setting here that changes behaviour
  rather than capacity. A single long-lived connection that a NAT or load balancer drops
  without a RST leaves a corpse that the next request discovers; Finch sends the PING once
  the connection has been idle this long, and a write onto a dead socket moves the pool to
  `:disconnected` so it reconnects before a request lands.
  """

  use Application

  @h1_pool LlmCall.Finch.HTTP1
  @h2_pool LlmCall.Finch.HTTP2

  @default_ping_interval 30_000
  @default_pool_size 50
  @default_pool_count 1

  @impl true
  def start(_type, _args) do
    :ets.new(LlmCall.Provider.pool_snapshots_table(), [
      :named_table,
      :public,
      :set,
      read_concurrency: true
    ])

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
  def default_children do
    for {name, defaults} <- [{@h2_pool, h2_pool_opts()}, {@h1_pool, h1_pool_opts()}],
        Process.whereis(name) == nil do
      {Finch, [name: name, pools: %{default: configured(name, defaults)}]}
    end
  end

  @doc """
  Returns the children to start for one pool name, or none when it is registered.

  Registration is checked here because a `Finch` child that finds the name taken returns
  `{:error, {:already_started, pid}}`, which would fail the whole application start rather
  than yield to the existing pool. The check is not atomic with Finch's own registration;
  a pool started in the same instant by another supervision tree is the one case this
  cannot order.
  """
  @spec default_children(atom()) :: {Finch, keyword()} | []
  def default_children(pool) when is_atom(pool) and not is_nil(pool) do
    if Process.whereis(pool) do
      []
    else
      {Finch, [name: pool, pools: %{default: configured(pool, defaults_for(pool))}]}
    end
  end

  def default_children(pool) do
    raise ArgumentError, "a Finch pool name must be an atom, got: #{inspect(pool)}"
  end

  # A host-named pool gets the HTTP/2 shape, except for the library's own two names, which
  # keep the shape they are documented to have.
  defp defaults_for(@h1_pool), do: h1_pool_opts()
  defp defaults_for(_pool), do: h2_pool_opts()

  @doc """
  The keep-alive `ping_interval` this library sets on its HTTP/2 pool.

  Exposed so a host can compare against its own value instead of copying a number.
  """
  @spec default_ping_interval() :: pos_integer()
  def default_ping_interval, do: @default_ping_interval

  @doc "The HTTP/1 connection ceiling this library starts with."
  @spec default_pool_size() :: pos_integer()
  def default_pool_size, do: @default_pool_size

  @doc "The connection or shard count this library starts with."
  @spec default_pool_count() :: pos_integer()
  def default_pool_count, do: @default_pool_count

  @doc """
  The pool configuration this library gives an HTTP/2 origin.

  `size` is ignored on HTTP/2 — one connection multiplexes streams — so `count` is what
  adds connections. The keep-alive PING is what makes an idle connection's death visible.
  """
  @spec h2_pool_opts() :: keyword()
  def h2_pool_opts do
    [
      count: @default_pool_count,
      protocols: [:http2],
      http2: [ping_interval: @default_ping_interval]
    ]
  end

  @doc """
  The pool configuration this library gives an HTTP/1 origin.

  HTTP/1 has no multiplexing, so `size` is a hard ceiling on concurrent requests and
  `count` shards it.
  """
  @spec h1_pool_opts() :: keyword()
  def h1_pool_opts do
    [size: @default_pool_size, count: @default_pool_count, protocols: [:http1]]
  end

  @doc """
  The pool configuration for the origin of `base_url`.

  `https://` gets the HTTP/2 shape and everything else the HTTP/1 one. Only `https` counts
  as secure: `http://` has no ALPN, so HTTP/2 there is h2c prior knowledge.
  """
  @spec pool_opts_for(String.t() | URI.t()) :: keyword()
  def pool_opts_for(base_url), do: if(secure?(base_url), do: h2_pool_opts(), else: h1_pool_opts())

  @doc """
  The name of the pool an origin is served by when a provider declares none.
  """
  @spec pool_name_for(String.t() | URI.t()) :: atom()
  def pool_name_for(base_url), do: if(secure?(base_url), do: @h2_pool, else: @h1_pool)

  @doc "The name of the HTTP/2 pool this library starts."
  @spec h2_pool_name() :: atom()
  def h2_pool_name, do: @h2_pool

  @doc "The name of the HTTP/1 pool this library starts."
  @spec h1_pool_name() :: atom()
  def h1_pool_name, do: @h1_pool

  defp secure?(base_url) do
    uri = if is_binary(base_url), do: URI.parse(base_url), else: base_url
    match?(%URI{scheme: "https"}, uri)
  end

  @doc """
  The pool options a named pool gets after `config :llm_call, :pools` is applied.

  The library's shape is the base and the configuration is merged onto it, so this is what
  `default_children/0` hands Finch. Exposed because a host debugging its tuning wants to
  see the resolved value without reading a running pool's internals.
  """
  @spec resolved_pool_opts(atom()) :: keyword()
  def resolved_pool_opts(name), do: configured(name, defaults_for(name))

  # `config :llm_call, :pools` may override either pool by name, with Finch's own keys. The
  # library's shape is the base, so a host that only wants a bigger HTTP/1 ceiling writes
  # `%{LlmCall.Finch.HTTP1 => [size: 200]}` and keeps everything else.
  defp configured(name, defaults) do
    case Application.get_env(:llm_call, :pools) do
      nil -> defaults
      pools -> pools |> validate_pools!() |> Map.get(name) |> merge_pool(defaults)
    end
  end

  defp merge_pool(nil, defaults), do: defaults
  defp merge_pool(override, defaults), do: deep_merge(defaults, Map.new(override))

  @doc """
  Merges `override` onto `base`, recursing into nested sections.

  A plain `Keyword.merge/2` would replace `http2: [ping_interval: ...]` wholesale when a
  host sets only `http2: [max_connection_age: ...]`, losing the rest. Both inputs may be a
  keyword list or a map; the result is a keyword list, which is what `Finch.start_link/1`
  and `Finch.start_pool/3` take.

  Public because `LlmCall.Provider` merges a `pool:` declaration onto the same shape.
  """
  @spec deep_merge(keyword() | map(), keyword() | map()) :: keyword()
  def deep_merge(base, override) do
    Map.merge(Map.new(base), Map.new(override), fn _key, left, right ->
      if nested?(left) and nested?(right), do: deep_merge(left, right), else: right
    end)
    |> Map.to_list()
  end

  # `LlmCall.Config.deep_merge/2` cannot be reused here: it recurses on maps only, and
  # `http2: [ping_interval: ...]` arrives as a keyword list on both sides.
  defp nested?(value), do: (is_map(value) and not is_struct(value)) or Keyword.keyword?(value)

  # Finch would accept `pools: %{}` and then fail every request at lookup; failing at
  # boot, naming the key, is strictly more useful than an empty stream of transport
  # errors later.
  defp validate_pools!(pools) do
    unless is_map(pools) and map_size(pools) > 0 do
      raise ArgumentError,
            "config :llm_call, :pools must be a map with at least one pool, " <>
              "for example %{LlmCall.Finch.HTTP1 => [size: 200]}, got: #{inspect(pools)}"
    end

    Enum.each(pools, fn {key, opts} -> validate_pool!(key, opts) end)

    pools
  end

  # Finch validates its own schema, so this asks it rather than restating the rules here.
  # Both halves matter: a bad *destination* (`Finch.Pool.new/1`) raises `ArgumentError`, and
  # a bad *value* (`Finch.cast_pool_opts/1`) returns a `NimbleOptions.ValidationError`.
  # Neither is caught by `start/2` if it happens later, because by then the supervisor has
  # wrapped it in `{:failed_to_start_child, ...}` — so both are checked before the child
  # spec is built.
  defp validate_pool!(key, opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "config :llm_call, :pools #{inspect(key)} entry must be a keyword list of " <>
              "Finch pool options, got: #{inspect(opts)}"
    end

    validate_pool_key!(key)
    validate_pool_opts!(key, opts)
  end

  # The only destinations this key can name are the library's own pools, so a mistyped name
  # is caught here rather than starting a pool nobody calls.
  defp validate_pool_key!(key) when key in [@h1_pool, @h2_pool], do: :ok

  defp validate_pool_key!(key) do
    raise ArgumentError,
          "config :llm_call, :pools must key on #{inspect(@h1_pool)} or #{inspect(@h2_pool)}, " <>
            "got: #{inspect(key)}"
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
