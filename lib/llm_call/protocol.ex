defmodule LlmCall.Protocol do
  @moduledoc """
  Corrects an origin's pool when its host turns out not to speak HTTP/2.

  Clients are routed by scheme: `https://` gets the HTTP/2 pool (`LlmCall.Finch.HTTP2`) and
  `http://` gets the HTTP/1 one (`LlmCall.Finch.HTTP1`), which is curl's rule. A plaintext
  origin therefore never needs this module.

  What it cannot reach is a `https://` host whose ALPN offers only `http/1.1`. Finch fixes
  a pool's module when the pool starts, so there is no per-connection negotiation: the
  request fails with `reason: :pool_not_available`, and it fails **every** request, each
  after waiting the pool's `:pool_timeout`. That is too expensive to repeat, so the
  correction is made once and remembered.

  ## Why this is not a retry

  Nothing here re-sends a request. `downgrade/2` registers an HTTP/1 pool for one origin
  and returns; the caller decides whether to attempt the request again, and the second
  attempt resolves to the corrected pool through Finch's own per-origin lookup. A
  library-side retry would be a policy decision this library does not make (see
  `LlmCall.Error` on `retryable?`).

  ## What to do with the first failure

  The request that discovered the mismatch still failed, and it is
  `reason: :pool_not_available`, `retryable?: true`. The shape a caller wants:

      case LlmCall.complete(client, request) do
        {:error, %LlmCall.Error{reason: :pool_not_available}} ->
          :ok = LlmCall.Protocol.downgrade(client.http_opts[:name], LlmCall.Protocol.origin_of(client))
          # retry once; the origin now has an HTTP/1 pool

        other ->
          other
      end

  `origin_of/1` is what makes that possible: `base_url` carries the endpoint's path, and
  Finch keys a pool on scheme, host and port only.

  A plaintext `base_url` never needs this: `LlmCall.Application.pool_name_for/1` gives
  `http://` an HTTP/1 pool in the first place, because Mint's HTTP/2 over `http://` assumes
  prior knowledge and would send h2 frames to a server speaking HTTP/1 text.
  """

  require Logger

  alias LlmCall.HTTP

  @doc """
  Registers an HTTP/1 pool for `origin` under the Finch instance `pool`.

  `origin` is a URL or a `scheme://host[:port]` string; Finch resolves the request origin
  from the URL it is about to call, so the pool key has to match that exactly. Returns
  `:ok` when the pool is registered (including when it already was), or
  `{:error, {:unknown_pool, name}}` when the Finch instance is not running.

  Options are `LlmCall.Application.h1_pool_opts/0` unless overridden, so a corrected origin
  gets a real HTTP/1 ceiling rather than inheriting the HTTP/2 settings, where `size` is
  ignored.
  """
  @spec downgrade(atom(), String.t() | URI.t(), keyword()) ::
          :ok | {:error, {:unknown_pool, atom()}}
  def downgrade(pool, origin, opts \\ [])

  def downgrade(pool, origin, opts) when is_atom(pool) do
    with :ok <- ensure_running(pool) do
      origin = origin_uri(origin)
      report_replacement(pool, origin)
      pool_opts = Keyword.merge(LlmCall.Application.h1_pool_opts(), opts)
      Finch.start_pool(pool, Finch.Pool.new(origin), pool_opts)
    end
  end

  # `Finch.start_pool/3` replaces the configuration of an origin that already has a pool.
  # The contract here is idempotent, so repeating the call is expected — but a caller doing
  # it with different options is rewriting a pool that may already be serving requests, and
  # that is worth naming.
  defp report_replacement(pool, origin) do
    if Finch.Pool.Manager.get_pool_mod(pool, Finch.Pool.new(origin)) != :not_found do
      Logger.warning(
        "#{inspect(pool)} already has a pool for #{origin}; its configuration is being " <>
          "replaced. Call downgrade/2 once per origin, with the options you want to keep."
      )
    end

    :ok
  end

  @doc """
  The origin of a client's `base_url` — scheme, host and port, without the path.

  This is the key Finch resolves a request against, so it is what `downgrade/2` needs.
  `base_url` is the endpoint (`https://api.example.test/v1`), and the vendor prefix is not
  part of pool identity.
  """
  @spec origin_of(LlmCall.Client.t()) :: String.t()
  def origin_of(%LlmCall.Client{base_url: base_url}) do
    %URI{scheme: scheme, host: host, port: port, userinfo: userinfo} = URI.parse(base_url)

    URI.to_string(%URI{
      scheme: scheme,
      host: host,
      port: if(default_port?(scheme, port), do: nil, else: port),
      userinfo: userinfo
    })
  end

  # `:443` on https is the same origin as no port at all, and Finch stores it that way, so
  # printing it would produce a key that looks different but resolves the same.
  defp default_port?("https", 443), do: true
  defp default_port?("http", 80), do: true
  defp default_port?(_scheme, _port), do: false

  defp ensure_running(pool) do
    if HTTP.pool_alive?(pool), do: :ok, else: {:error, {:unknown_pool, pool}}
  end

  # Finch canonicalizes the key itself; passing the URL through is enough, and a URL with a
  # path is accepted since the path plays no part in pool identity.
  defp origin_uri(origin) when is_binary(origin), do: origin
  defp origin_uri(%URI{} = uri), do: URI.to_string(uri)
end
