defmodule LlmCall.Provider do
  @moduledoc """
  Declares a provider: where it lives, how it authenticates, and which codecs it
  serves.

      defmodule MyApp.OpenAI do
        use LlmCall.Provider,
          base_url: "https://api.openai.com",
          auth: :bearer,
          codecs: [
            chat: LlmCall.Dialect.OpenAI.Chat,
            images: LlmCall.Media.Dialect.OpenAI.Images
          ]
      end

      client = MyApp.OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))
      LlmCall.complete(client, request)

  A provider is a user module, not a catalog entry: the library ships no provider
  list. `auth` describes the *shape* of authentication, never the key; the key is
  always passed in.

  `base_url` is the endpoint. A vendor prefix in it (`https://api.z.ai/api/paas/v4`)
  is kept and joined in front of the codec path, so a base URL that already ends in
  `/v1` produces `/v1/v1/...` — the codec's own version segment is still there. When
  the endpoint is not `<base_url>/<codec path>`, `paths` replaces the codec path
  outright.

  `query` adds parameters to every request URL, which is how a vendor that keys
  on a URL parameter is configured — MiniMax's `GroupId`, Azure OpenAI's
  `api-version`:

      use LlmCall.Provider,
        base_url: "https://api.minimax.io",
        auth: :bearer,
        query: %{"GroupId" => "1234567890"},
        codecs: [video: LlmCall.Media.Dialect.MiniMax.Video]

  A query already present in `base_url` (`https://…/openai?api-version=1`) is folded
  into `query` when the client is built, so it reaches the provider as a parameter
  instead of being glued in front of the codec path; an explicit `query:` wins on
  the same key.

  Like every declaration value it must be a literal; pass a runtime value to
  `client/1` instead (`MyProvider.client(api_key: key, query: %{"GroupId" => id})`).
  A codec's own parameter wins over the client's on the same key, because it is a
  protocol fact (Gemini's `alt=sse`); everything else is merged in.

  `paths` replaces a codec's wire path, for a vendor whose endpoint is not
  `<base_url>/<codec path>` — GitHub Copilot serves
  `POST https://api.githubcopilot.com/chat/completions`, z.ai serves
  `POST https://api.z.ai/api/paas/v4/chat/completions`:

      use LlmCall.Provider,
        base_url: "https://api.githubcopilot.com",
        auth: :bearer,
        paths: %{"/v1/chat/completions" => "/chat/completions"},
        codecs: [chat: LlmCall.Dialect.OpenAI.Chat]

  The key is the path the codec would have sent, and a path the map does not name
  goes out unchanged — so one client can serve several families. A key that matches no
  codec path has no effect, and naming a path that a codec varies by request collapses
  the variants, which is what the function form below is for. The Responses WebSocket
  handshake is not affected. `client/1` takes the same option and wins on the same key.

  A path that carries a per-request value — Vertex's project and location, an Azure
  deployment name — cannot be named at all, so `client/1` also takes a 1-arity function.
  It receives the path the codec encoded and returns the one to send:

      Gemini.client(
        Vertex.client_options(project: project, location: "us-central1") ++
          [api_key: "Bearer " <> access_token]
      )

  `LlmCall.Endpoint.Vertex` is that preset: it returns the per-location host and the
  rewrite together, so the two cannot drift apart, and one rule covers all three Gemini
  codecs. `auth` stays a declaration key — Vertex's is `{:header, "authorization"}`, and
  because that shape puts the value in as it stands, `api_key:` carries the whole header
  value, `Bearer ` included. A function is not a literal, so it can only arrive through
  `client/1`; it replaces a declared map outright and runs for every request the client
  makes, whatever codec it names.

  Declaration values are literals: `use` receives its options before the module
  body runs, so `base_url: @url` or `base_url: Application.fetch_env!(...)` is a
  compile error. Read a dynamic value where it is known instead —
  `MyProvider.client(api_key: key, base_url: System.fetch_env!("OPENAI_URL"))` —
  or set `config :llm_call, ...`.

  ## Choosing the pool

  A provider says nothing about the protocol by default: the scheme of its `base_url`
  decides. `https://` is served by `LlmCall.Finch.HTTP2` (one connection, multiplexing) and
  `http://` by `LlmCall.Finch.HTTP1`, because HTTP/2 over plaintext is `h2c` and there is no
  ALPN to negotiate.

  `pool:` overrides that, and takes either a protocol or Finch's own pool options:

      pool: :http1
      pool: [count: 4, http2: [ping_interval: 10_000]]

  Declared options are the protocol's shape with yours merged on top, so
  `pool: [count: 4]` keeps the keep-alive PING.

  **Three things about declared options that the rest of this section does not apply to:**

    * They are registered as a **per-origin entry on the shared instance**, at the moment a
      client is built. They are not part of `config :llm_call, :pools`.
    * Therefore they **do not survive a restart of that Finch instance** — a supervisor
      restart, a redeploy, or `pool_max_idle_time` recycling. The entry goes back to the
      instance's `:default`, which for `https://` means HTTP/2. Building a new client
      restores them: the registration is re-checked against the instance, so a snapshot that
      outlived its pool is replaced rather than trusted. Keep the values in
      `config :llm_call, :pools` instead if they must survive a restart of the application.
    * An origin is global, so **two providers on one origin share one pool** and must
      declare the same options. The **first** declaration is the one in force —
      `Finch.start_pool/3` leaves an existing entry alone — so a later one that disagrees
      applies nothing and logs a warning saying so. `LlmCall.Protocol.downgrade/2` is the
      exception: it replaces a pool deliberately and drops the recorded declaration, so the
      next client build registers again.

  A caller can always name its own pool with `http_opts: [name: MyPool]`, which wins over
  `pool:`; a provider that also declares `pool:` is warned about when it compiles.

  ## Resolution

  `http_opts` and `timeout` may be declared here, and each resolves call option →
  provider → `config :llm_call, ...` → built-in default. A declaration that omits
  them leaves the value `nil`, so the application setting still applies.

  `http_opts` accepts `:name` (the Finch pool), `:pool_timeout`,
  `:request_timeout`, and `:pool_strategy`; anything else is an `ArgumentError`,
  because the client would drop it. The read timeout is `timeout:`, not
  `http_opts: [receive_timeout: ...]`. `:pool_strategy` follows Finch's own
  contract: `nil`, a module exporting `select/2`, `{module, state}`, a 1-arity
  function, or `{2-arity function, state}`. A strategy *module* is checked to
  export `select/2` here rather than failing at request time inside Finch.

  `timeout` is per chunk, not per call: it becomes Finch's `:receive_timeout`, so
  a slow trickle can outlast it. Pair it with `http_opts: [request_timeout: ...]`
  when you need a wall-clock cap.

  `query` resolves call option → provider → `%{}`; it deliberately has no
  application-wide default, since a URL parameter is vendor-specific.

  `json_library` resolves call option → provider → the compile-time application
  default (`Application.compile_env(:llm_call, :json_library, JSON)`). It is
  written into the client's `%LlmCall.Config{}`, so the codecs use the same
  implementation as the transport. A `config:` call option supplies the base
  config; a `json_library:` call option still wins over it, and the declaration's
  `json_library:` applies only when the caller passes neither.

  `capture_raw` is not a provider option; it comes from `%LlmCall.Config{}`,
  whose default is `Application.compile_env(:llm_call, :capture_raw, :none)`.
  Pass `config: LlmCall.Config.new(capture_raw: ...)` to override it per client.
  """

  alias LlmCall.{Client, Config}
  alias LlmCall.HTTP

  @default_timeout 60_000

  @client_option_keys [
    :api_key,
    :base_url,
    :headers,
    :query,
    :paths,
    :http_opts,
    :timeout,
    :json_library,
    :config,
    :credentials,
    :region
  ]

  @sigv4_auth_keys [:service, :region]
  @signer_owned_keys [:query, :credentials]

  @doc """
  Builds a `%LlmCall.Client{}` from a provider module's declaration and options.

  Options: `api_key:`, `base_url:`, `headers:`, `query:`, `paths:`, `http_opts:`,
  `timeout:`, `json_library:`, `config:`, `credentials:` for any signer, and — for a
  `{:sigv4, _}` provider — `region:`.

  `credentials:` is whatever a signer reads, as a map or a 0-arity function. For
  SigV4 it is a map with `:access_key_id` and `:secret_access_key`, and optionally
  `:session_token` and `:expiration`; any other key is ignored, including the `:region`
  that `AWSAuth.Credentials` carries, because the region comes from this option or the
  declaration, never from the credentials. No other auth shape checks the map, so a DPoP
  signer can carry a private key and a token in it. The 0-arity function form is called
  once per request and nothing is cached, in both cases, so a lookup that reaches out to
  STS belongs behind the caller's own memoisation and timeout.

  `region:` changes the **signing scope only**; it does not rewrite `base_url`, so a
  per-client region override needs a matching `base_url:` too. Signing for
  `us-west-2` and sending to a `us-east-1` endpoint is a request the service accepts
  the signature of and then routes to the wrong region.
  """
  @spec build(module(), keyword()) :: Client.t()
  def build(provider, opts \\ []) do
    validate_build_options!(opts)
    declaration = provider.__provider__()

    {base_url, url_query} =
      (opts[:base_url] || declaration.base_url)
      |> validate_base_url!()
      |> split_url_query()

    config =
      opts
      |> base_config(declaration)
      |> put_json(json_option(opts, declaration))

    http_opts =
      resolve(:http_opts, opts, declaration, [])
      |> validate_http_opts!()
      |> put_pool(base_url, provider, declaration)

    client = %Client{
      provider: provider,
      codecs: Map.new(declaration.codecs),
      base_url: base_url,
      headers: headers(declaration, opts),
      query: Map.merge(url_query, query(opts, declaration)),
      paths: paths(opts, declaration),
      http_opts: http_opts,
      timeout: resolve(:timeout, opts, declaration, @default_timeout) |> validate_timeout!(),
      config: config,
      signer: signer(declaration.auth, opts),
      credentials: credentials(declaration.auth, opts)
    }

    client
  end

  defp signer({:signer, module, opts}, client_opts) do
    reject_sigv4_option!(client_opts, :region)

    unless Code.ensure_loaded?(module) and function_exported?(module, :sign, 2) do
      raise ArgumentError,
            "auth: {:signer, module, opts} needs a module exporting sign/2, " <>
              "got: #{inspect(module)}"
    end

    %LlmCall.Auth.Signer.Declaration{module: module, opts: opts}
  end

  defp signer({:sigv4, opts}, client_opts) do
    region = Keyword.get(client_opts, :region) || Keyword.fetch!(opts, :region)
    validate_region!(region)

    %LlmCall.Auth.Signer.Declaration{
      module: LlmCall.Auth.SigV4,
      opts: [service: Keyword.fetch!(opts, :service), region: region]
    }
  end

  defp signer(_auth, client_opts) do
    reject_sigv4_option!(client_opts, :region)
    reject_sigv4_option!(client_opts, :credentials)
    nil
  end

  defp validate_region!(region) when is_binary(region) and region != "", do: :ok

  defp validate_region!(_region),
    do: raise(ArgumentError, "region must be a non-empty string")

  defp reject_sigv4_option!(client_opts, key) do
    if Keyword.has_key?(client_opts, key) do
      raise ArgumentError, "#{key} is only used by :sigv4 auth"
    end
  end

  defp credentials({:sigv4, _opts}, client_opts) do
    case Keyword.get(client_opts, :credentials) do
      nil ->
        raise ArgumentError, "credentials are required by :sigv4 auth"

      function when is_function(function, 0) ->
        function

      %{} = map ->
        validate_credentials!(map)

      _other ->
        raise ArgumentError, "credentials must be a map or a 0-arity function"
    end
  end

  defp credentials({:signer, _module, _opts}, client_opts) do
    # Any map: a signer's credential is whatever that signer reads, and only SigV4 has
    # a vocabulary this library can check.
    case Keyword.get(client_opts, :credentials) do
      nil ->
        nil

      function when is_function(function, 0) ->
        function

      %{} = map ->
        map

      _other ->
        raise ArgumentError, "credentials must be a map or a 0-arity function"
    end
  end

  defp credentials(_auth, _client_opts), do: nil

  defp validate_credentials!(credentials) do
    Enum.each([:access_key_id, :secret_access_key], fn key ->
      case Map.get(credentials, key) do
        value when is_binary(value) and value != "" ->
          :ok

        _value ->
          raise ArgumentError, "credentials require a non-empty #{inspect(key)}"
      end
    end)

    credentials
  end

  defp headers(declaration, opts) do
    caller = Keyword.get(opts, :headers, []) || []
    auth = auth_headers(declaration.auth, opts[:api_key])

    validate_headers!(caller, "client option :headers")
    validate_headers!(declaration.headers, "provider headers")
    validate_headers!(auth, "auth headers")

    HTTP.merge_headers([auth, declaration.headers, caller])
  end

  defp validate_build_options!(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "client options must be a keyword list"
    end

    # `--` removes one occurrence per element on the right, so a repeated key survives it
    # and would be reported as unknown; the repeat is the real problem, and the first
    # value is the one `Keyword.get/2` returns.
    case opts |> Keyword.keys() |> Enum.frequencies() |> Enum.filter(&(elem(&1, 1) > 1)) do
      [] ->
        :ok

      [{key, _count} | _rest] ->
        raise ArgumentError,
              "#{inspect(key)} is given twice; the first one wins, so use Keyword.put/3 " <>
                "to replace a value built elsewhere"
    end

    case Keyword.keys(opts) -- @client_option_keys do
      [] -> :ok
      [unknown | _] -> raise ArgumentError, "unknown option #{inspect(unknown)}"
    end
  end

  defp validate_headers!(headers, label) do
    unless HTTP.valid_headers?(headers) do
      raise ArgumentError, "#{label} must be a list of {name, value} string tuples"
    end
  end

  @http_option_keys [:name, :pool_timeout, :request_timeout, :pool_strategy]
  @http_timeout_keys [:pool_timeout, :request_timeout]

  # The provider's `pool:` decides which pool serves this client, unless the caller named
  # one (`http_opts: [name: ...]`), which always wins: it is the most specific statement of
  # intent, and a host that supervises its own pool must not have it replaced.
  # The explicit name wins — it is the most specific statement of intent, and a host that
  # supervises its own pool must not have it replaced. A declaration that also wrote `pool:`
  # is warned about when the provider compiles, not here: `client/1` runs per request and a
  # warning from it would be one line per request.
  defp put_pool(http_opts, base_url, _provider, declaration) do
    if Keyword.has_key?(http_opts, :name) do
      http_opts
    else
      Keyword.put(http_opts, :name, pool_name(base_url, declaration[:pool]))
    end
  end

  defp pool_name(base_url, nil), do: LlmCall.Application.pool_name_for(base_url)
  defp pool_name(_base_url, :http1), do: LlmCall.Application.h1_pool_name()
  defp pool_name(_base_url, :http2), do: LlmCall.Application.h2_pool_name()

  # Declared options become a per-origin entry on the instance the scheme already chose, not
  # a new Finch instance. That matters for three reasons: the entry keeps that instance's
  # supervision (a `Finch.start_link/1` here would link the pool to whoever built the
  # client, so a client built in a request handler would take its pool with it when the
  # request ended), building a client twice registers the same entry rather than leaking a
  # process, and a per-origin entry picks its own pool module, so `protocols` still follows
  # the scheme when the declaration does not name one.
  defp pool_name(base_url, opts) when is_list(opts) do
    instance = LlmCall.Application.pool_name_for(base_url)
    shape = LlmCall.Application.pool_opts_for(base_url)
    register_pool!(instance, base_url, LlmCall.Application.deep_merge(shape, opts))
    instance
  end

  defp register_pool!(instance, base_url, opts) do
    unless HTTP.pool_alive?(instance) do
      raise ArgumentError,
            "the pool #{inspect(instance)} is not running, so the provider's `pool:` " <>
              "options cannot be registered. Start `:llm_call`, or name a pool yourself " <>
              "with `http_opts: [name: MyPool]`."
    end

    LlmCall.PoolRegistry.register(instance, Finch.Pool.new(base_url), normalize(opts))
  end

  defp normalize(opts) do
    opts
    |> Map.new()
    |> Map.new(fn {key, value} -> {key, normalize_value(value)} end)
  end

  defp normalize_value(value), do: if(Keyword.keyword?(value), do: normalize(value), else: value)

  # `pool:` is either a protocol (`:http1` / `:http2`) or Finch's own pool options. Both are
  # checked at compile time where possible, so a typo is a compile error rather than a pool
  # that starts with the wrong shape.
  defp validate_pool_declaration!(nil), do: nil
  defp validate_pool_declaration!(protocol) when protocol in [:http1, :http2], do: protocol

  defp validate_pool_declaration!(opts) when is_list(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "provider option :pool must be :http1, :http2, or a keyword list of Finch pool " <>
              "options, got: #{inspect(opts)}"
    end

    case Finch.cast_pool_opts(opts) do
      {:ok, _validated} ->
        opts

      {:error, error} ->
        raise ArgumentError,
              "provider option :pool is not a valid pool configuration: " <>
                Exception.message(error)
    end
  end

  defp validate_pool_declaration!(other) do
    raise ArgumentError,
          "provider option :pool must be :http1, :http2, or a keyword list of Finch pool " <>
            "options, got: #{inspect(other)}"
  end

  defp validate_http_opts!(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "client option :http_opts must be a keyword list"
    end

    Enum.each(opts, &validate_http_opt!/1)
    opts
  end

  defp validate_http_opt!({:receive_timeout, _value}) do
    raise ArgumentError,
          "client option :http_opts does not accept :receive_timeout; " <>
            "the per-request read timeout is the :timeout option"
  end

  defp validate_http_opt!({key, _value}) when key not in @http_option_keys do
    raise ArgumentError,
          "client option :http_opts does not accept #{inspect(key)}; " <>
            "accepted: #{inspect(@http_option_keys)}"
  end

  defp validate_http_opt!({key, value}) when key in @http_timeout_keys do
    unless value == :infinity or (is_integer(value) and value > 0) do
      raise ArgumentError,
            "client option :http_opts #{inspect(key)} must be a positive integer or :infinity, " <>
              "got: #{inspect(value)}"
    end
  end

  defp validate_http_opt!({:name, value}) do
    unless is_atom(value) and not is_nil(value) do
      raise ArgumentError,
            "client option :http_opts :name must be a pool name atom, got: #{inspect(value)}"
    end
  end

  defp validate_http_opt!({:pool_strategy, nil}), do: :ok

  defp validate_http_opt!({:pool_strategy, fun}) when is_function(fun, 1), do: :ok

  defp validate_http_opt!({:pool_strategy, {fun, _state}}) when is_function(fun, 2), do: :ok

  defp validate_http_opt!({:pool_strategy, {module, _state}}) when is_atom(module) do
    require_strategy!(module, {module, nil})
  end

  defp validate_http_opt!({:pool_strategy, module}) when is_atom(module) do
    require_strategy!(module, module)
  end

  defp validate_http_opt!({:pool_strategy, value}) do
    raise ArgumentError,
          "client option :http_opts :pool_strategy must be a Finch pool strategy — nil, " <>
            "a module exporting select/2, {module, state}, a 1-arity function, or " <>
            "{2-arity function, state} — got: #{inspect(value)}"
  end

  defp validate_http_opt!(_entry), do: :ok

  # Finch calls `module.select(entries, state)`, so a strategy atom that is not
  # such a module fails at request time with UndefinedFunctionError. Catching it
  # while the client is built keeps the failure inside the ArgumentError contract.
  defp require_strategy!(module, reportable) do
    if Code.ensure_loaded?(module) and function_exported?(module, :select, 2) do
      :ok
    else
      raise ArgumentError,
            "client option :http_opts :pool_strategy module must export select/2, " <>
              "got: #{inspect(reportable)}"
    end
  end

  defp validate_timeout!(:infinity), do: :infinity

  defp validate_timeout!(timeout) when is_integer(timeout) and timeout > 0, do: timeout

  defp validate_timeout!(timeout) do
    raise ArgumentError,
          "client option :timeout must be a positive integer or :infinity, got: #{inspect(timeout)}"
  end

  defp validate_base_url!(url) when is_binary(url) and url != "" do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        url

      _other ->
        raise ArgumentError,
              "client option :base_url must be an http(s) URL with a host, got: #{inspect(url)}"
    end
  end

  defp validate_base_url!(url) do
    raise ArgumentError,
          "client option :base_url must be a non-empty string, got: #{inspect(url)}"
  end

  # A base URL is an origin plus a path. Its own query string is folded into the
  # client's parameters, so `https://…/openai?api-version=1` reaches the provider
  # as a query and not as a segment glued in front of the codec path.
  defp split_url_query(url) do
    uri = URI.parse(url)

    case uri.query do
      nil ->
        {URI.to_string(%{uri | fragment: nil}), %{}}

      query ->
        {URI.to_string(%{uri | query: nil, fragment: nil}), URI.decode_query(query)}
    end
  end

  # The warning is emitted from `use`, not from `client/1`: both values are literals in the
  # declaration, so the mistake is knowable at compile time, and a warning appended to every
  # `client/1` call would be one log line per request for a per-request client.
  defp warn_pool_conflict!(nil, _http_opts, _caller), do: :ok

  defp warn_pool_conflict!(pool, http_opts, caller) do
    if is_list(http_opts) and Keyword.has_key?(http_opts, :name) do
      module = caller.module || caller.file

      IO.warn(
        "#{inspect(module)} declares pool: #{inspect(pool)} but also names a pool in " <>
          "http_opts: [name: #{inspect(http_opts[:name])}]. The explicit name wins and " <>
          "pool: has no effect.",
        caller
      )
    end

    :ok
  end

  defp validate_json_library!(nil), do: nil
  defp validate_json_library!(module) when is_atom(module), do: module

  defp validate_json_library!(module) do
    raise ArgumentError, "client option :json_library must be a module, got: #{inspect(module)}"
  end

  defp query(opts, declaration) do
    validate_query!(opts[:query] || declaration[:query] || %{})
  end

  defp paths(opts, declaration) do
    declared = validate_paths!(declaration[:paths])
    given = validate_paths!(opts[:paths])

    if is_function(given, 1), do: given, else: Map.merge(declared, given)
  end

  defp validate_paths!(nil), do: %{}

  defp validate_paths!(fun) when is_function(fun, 1), do: fun

  defp validate_paths!(%{} = paths) do
    Map.new(paths, fn {codec_path, replacement} ->
      {codec_path!(codec_path), replacement_path!(replacement, codec_path)}
    end)
  end

  defp validate_paths!(other) do
    raise ArgumentError,
          "client option :paths takes a map of codec path to replacement path, or a " <>
            "1-arity function of the path; got: #{inspect(other)}"
  end

  defp codec_path!(path) when is_binary(path) and path != "" do
    if String.starts_with?(path, "/") do
      path
    else
      raise ArgumentError,
            "client option :paths key must be a codec path starting with \"/\", " <>
              "got: #{inspect(path)}"
    end
  end

  defp codec_path!(path) do
    raise ArgumentError,
          "client option :paths key must be a non-empty codec path string, " <>
            "got: #{inspect(path)}"
  end

  defp replacement_path!(path, codec_path) when is_binary(path) and path != "" do
    cond do
      not String.starts_with?(path, "/") ->
        raise ArgumentError,
              "client option :paths[#{inspect(codec_path)}] must start with \"/\", " <>
                "got: #{inspect(path)}"

      String.contains?(path, ["?", "#"]) ->
        raise ArgumentError,
              "client option :paths[#{inspect(codec_path)}] must not carry a query or " <>
                "fragment; use :query for parameters, got: #{inspect(path)}"

      true ->
        path
    end
  end

  defp replacement_path!(path, codec_path) do
    raise ArgumentError,
          "client option :paths[#{inspect(codec_path)}] must be a non-empty path " <>
            "string, got: #{inspect(path)}"
  end

  defp validate_query!(nil), do: %{}

  defp validate_query!(query) when is_map(query) or is_list(query) do
    query
    |> Enum.map(fn
      {key, value} when is_binary(key) or is_atom(key) ->
        {to_string(key), validate_query_value!(key, value)}

      {key, _value} ->
        raise ArgumentError,
              "client option :query key must be a string or atom, got: #{inspect(key)}"
    end)
    |> Map.new()
  end

  defp validate_query!(query) do
    raise ArgumentError,
          "client option :query must be a map or keyword list, got: #{inspect(query)}"
  end

  defp validate_query_value!(_key, value)
       when is_binary(value) or is_integer(value) or is_boolean(value),
       do: value

  defp validate_query_value!(key, value) do
    raise ArgumentError,
          "client option :query #{inspect(key)} must be a string, integer or boolean, " <>
            "got: #{inspect(value)}"
  end

  defp resolve(key, opts, declaration, default) do
    opts[key] || declaration[key] || app_env(key) || default
  end

  defp base_config(opts, _declaration) do
    case Keyword.get(opts, :config) do
      nil ->
        Config.new()

      %Config{} = config ->
        config

      other ->
        raise ArgumentError,
              "client option :config must be a %LlmCall.Config{}, got: #{inspect(other)}"
    end
  end

  defp json_option(opts, declaration) do
    call = opts[:json_library]
    json = if Keyword.has_key?(opts, :config), do: call, else: call || declaration[:json_library]
    validate_json_library!(json)
  end

  defp put_json(config, nil), do: config
  defp put_json(%Config{} = config, json), do: %{config | json: json}

  defp app_env(key), do: Application.get_env(:llm_call, key)

  defp auth_headers(:none, _key), do: []

  defp auth_headers(:bearer, key), do: [{"authorization", "Bearer #{require_key(key)}"}]
  defp auth_headers(:x_api_key, key), do: [{"x-api-key", require_key(key)}]
  defp auth_headers({:header, name}, key), do: [{name, require_key(key)}]
  defp auth_headers({:sigv4, _opts}, key), do: refuse_api_key!(key, ":sigv4 auth")
  defp auth_headers({:signer, _module, _opts}, key), do: refuse_api_key!(key, "a signer")

  defp auth_headers({module, function}, key) when is_atom(module) and is_atom(function) do
    apply(module, function, [require_key(key)])
  end

  defp require_key(nil) do
    raise ArgumentError, "api_key is required by this provider's auth"
  end

  defp require_key(key) when is_binary(key), do: key

  defp require_key(other) do
    raise ArgumentError, "api_key must be a string, got: #{inspect(other)}"
  end

  # An auth shape that reads no key would drop `api_key:` without a word, and the request
  # would go out with only the signer's credential — or with none at all, when the signer
  # reads none. `credentials:` is where a signer looks.
  defp refuse_api_key!(nil, _auth), do: []

  defp refuse_api_key!(_key, auth) do
    raise ArgumentError, "api_key is not read by #{auth}; pass credentials: instead"
  end

  defp required_literal!(opts, key, caller) do
    literal!(opts, key, caller, :missing)
  end

  defp literal!(opts, key, caller, default) do
    case Keyword.fetch(opts, key) do
      :error ->
        default

      {:ok, value} ->
        expanded = Macro.prewalk(value, &Macro.expand(&1, caller))

        unless Macro.quoted_literal?(expanded) do
          raise ArgumentError,
                "provider option #{inspect(key)} must be a literal value; " <>
                  "got: #{Macro.to_string(value)}"
        end

        # A map literal is still AST (`{:%{}, [], [...]}`) after expansion, so the
        # declaration needs the evaluated value rather than the quote.
        {evaluated, _binding} = Code.eval_quoted(expanded, [], caller)
        evaluated
    end
  end

  defp expand({module, function}, caller) when is_atom(function) do
    {expand(module, caller), function}
  end

  defp expand(module, caller), do: Macro.expand(module, caller)

  defp validate_auth!(:none), do: :ok
  defp validate_auth!(:bearer), do: :ok
  defp validate_auth!(:x_api_key), do: :ok

  defp validate_auth!({:header, name}) when is_binary(name) and name != "", do: :ok

  defp validate_auth!({:sigv4, opts}) when is_list(opts), do: validate_sigv4_auth!(opts)

  defp validate_auth!({:signer, module, opts}) when is_atom(module) and is_list(opts),
    do: validate_signer!(module, opts)

  defp validate_auth!({module, function}) when is_atom(module) and is_atom(function), do: :ok

  defp validate_auth!(auth) do
    raise ArgumentError,
          "provider option :auth must be :none, :bearer, :x_api_key, " <>
            "{:header, name}, {:sigv4, opts}, {:signer, module, opts}, " <>
            "or {module, function}, got: #{inspect(auth)}"
  end

  defp validate_signer!(_module, opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "signer options must be a keyword list, got: #{inspect(opts)}"
    end

    case Enum.find(@signer_owned_keys, &Keyword.has_key?(opts, &1)) do
      nil ->
        :ok

      key ->
        raise ArgumentError,
              "signer options may not set #{inspect(key)}; the transport owns it — " <>
                ":query on every request, and :credentials when the client carries any"
    end

    :ok
  end

  defp validate_sigv4_auth!(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "sigv4 auth options must be a keyword list, got: #{inspect(opts)}"
    end

    case Keyword.keys(opts) -- @sigv4_auth_keys do
      [] ->
        :ok

      [unknown | _rest] ->
        raise ArgumentError,
              "sigv4 auth does not accept #{inspect(unknown)}; " <>
                "accepted: #{inspect(@sigv4_auth_keys)}"
    end

    Enum.each(@sigv4_auth_keys, fn key ->
      case Keyword.get(opts, key) do
        value when is_binary(value) and value != "" ->
          :ok

        _value ->
          raise ArgumentError,
                "sigv4 auth requires #{inspect(key)} to be a non-empty string"
      end
    end)
  end

  defp validate_codec_names!(codecs) do
    Enum.each(codecs, fn
      {name, _module} when is_atom(name) ->
        :ok

      {name, _module} ->
        raise ArgumentError, "provider codec names must be atoms, got: #{inspect(name)}"
    end)
  end

  defmacro __using__(opts) do
    codecs =
      opts
      |> Keyword.fetch!(:codecs)
      |> Enum.map(fn {name, module} -> {name, expand(module, __CALLER__)} end)

    validate_codec_names!(codecs)

    if Enum.uniq_by(codecs, &elem(&1, 0)) != codecs do
      raise ArgumentError, "provider declares the same codec name twice: #{inspect(codecs)}"
    end

    base_url = required_literal!(opts, :base_url, __CALLER__)
    headers = literal!(opts, :headers, __CALLER__, []) || []
    pool = literal!(opts, :pool, __CALLER__, nil) |> validate_pool_declaration!()
    http_opts = literal!(opts, :http_opts, __CALLER__, nil)
    timeout = literal!(opts, :timeout, __CALLER__, nil)
    auth = literal!(opts, :auth, __CALLER__, :none)
    json_library = literal!(opts, :json_library, __CALLER__, nil)
    query = literal!(opts, :query, __CALLER__, nil) |> validate_query!()
    paths = literal!(opts, :paths, __CALLER__, nil) |> validate_paths!()

    unless is_binary(base_url) and base_url != "" do
      raise ArgumentError,
            "provider option :base_url must be a string (non-empty), got: #{inspect(base_url)}"
    end

    unless is_list(headers) and HTTP.valid_headers?(headers) do
      raise ArgumentError, "provider option :headers must be a list of string pairs"
    end

    unless is_nil(http_opts) or Keyword.keyword?(http_opts) do
      raise ArgumentError, "provider option :http_opts must be a keyword list"
    end

    unless is_nil(timeout) or (is_integer(timeout) and timeout > 0) or timeout == :infinity do
      raise ArgumentError,
            "provider option :timeout must be a positive integer or :infinity, got: #{inspect(timeout)}"
    end

    validate_auth!(auth)
    validate_json_library!(json_library)
    warn_pool_conflict!(pool, http_opts, __CALLER__)

    declaration = %{
      base_url: base_url,
      codecs: codecs,
      auth: auth,
      headers: headers,
      query: query,
      paths: paths,
      http_opts: http_opts,
      pool: pool,
      timeout: timeout,
      json_library: json_library
    }

    quote do
      @doc "The provider declaration: base URL, auth shape, codecs and defaults."
      @spec __provider__() :: map()
      def __provider__, do: unquote(Macro.escape(declaration))

      @doc "Builds a client for this provider. See `LlmCall.Provider.build/2`."
      @spec client(keyword()) :: LlmCall.Client.t()
      def client(opts \\ []), do: LlmCall.Provider.build(__MODULE__, opts)
    end
  end
end
