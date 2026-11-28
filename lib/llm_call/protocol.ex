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

  ## It interrupts requests in flight

  Correcting an origin means stopping its pool, and `Finch.stop_pool/2` terminates the
  connections under it. Any request open on that origin at that moment fails with
  `reason: :connection_process_went_down`, and a stream that was mid-body ends there.

  This is why the module is aimed at the failure it describes rather than at routine
  recovery: the origin is already failing every request, so nothing usable is lost. Calling
  it on a *healthy* origin — one that was simply misdescribed — kills real traffic. Call it
  where the mismatch is discovered, and not in a loop over a mixed set of origins.

  An origin already served by HTTP/1 is left alone: the call returns `:ok` without stopping
  anything, so a caller that corrects on every failed request does not restart a healthy
  pool each time.
  """

  alias LlmCall.HTTP

  @doc """
  Registers an HTTP/1 pool for `origin` under the Finch instance `pool`.

  `origin` is a URL or a `scheme://host[:port]` string; Finch resolves the request origin
  from the URL it is about to call, so the pool key has to match that exactly. Returns
  `:ok` when the origin ends up on an HTTP/1 pool, `{:error, {:unknown_pool, name}}` when
  the Finch instance is not running, `{:error, {:unknown_origin, origin}}` when `origin` is
  not an http(s) URL, or `{:error, {:wrong_pool, term()}}` when the correction did not take.

  Options are `LlmCall.Application.h1_pool_opts/0` unless overridden, so a corrected origin
  gets a real HTTP/1 ceiling rather than inheriting the HTTP/2 settings, where `size` is
  ignored.

  An origin that is **already on HTTP/1 is left alone** and the call returns `:ok`, so
  correcting on every failed request converges. Passing options is the exception: a pool's
  configuration cannot be read back from Finch, so a request for a specific one always
  replaces the pool — and therefore interrupts whatever is running on it (see the
  moduledoc).
  """
  @spec downgrade(atom(), String.t() | URI.t(), keyword()) ::
          :ok
          | {:error, {:unknown_pool, atom()}}
          | {:error, {:unknown_origin, String.t() | URI.t()}}
          | {:error, {:wrong_pool, term()}}
  def downgrade(pool, origin, opts \\ [])

  def downgrade(pool, origin, opts) when is_atom(pool) do
    with :ok <- ensure_running(pool),
         {:ok, finch_pool} <- finch_pool(origin) do
      correct(pool, finch_pool, opts)
    end
  end

  # An origin that is already on HTTP/1 keeps its pool, so a caller that corrects on every
  # failed request converges instead of stopping a healthy pool each time. Only when the
  # caller named no options: a pool's configuration cannot be read back from Finch without
  # `start_pool_metrics?`, so "same options" is not knowable here — but "the caller asked for
  # a specific configuration" is, and that request always applies.
  defp correct(pool, finch_pool, opts) do
    if opts == [] and already_http1?(pool, finch_pool) do
      :ok
    else
      pool_opts = Keyword.merge(LlmCall.Application.h1_pool_opts(), opts)

      with :ok <- replace(pool, finch_pool, pool_opts) do
        # The pool's shape is now this module's decision, not the provider declaration's, so
        # the recorded declaration no longer describes what is running. Left in place it
        # would make a later conflict warning blame the wrong declaration.
        LlmCall.Provider.forget_pool(pool, finch_pool)
      end
    end
  end

  # The `@spec` promises a return value, so a scheme Finch refuses has to be reported rather
  # than raised out of `Finch.start_pool/3` with a message about a URL the caller may not
  # have written.
  defp finch_pool(origin) do
    {:ok, Finch.Pool.new(origin_uri(origin))}
  rescue
    ArgumentError ->
      {:error, {:unknown_origin, origin}}
  end

  defp already_http1?(pool, finch_pool) do
    match?({_name, Finch.HTTP1.Pool}, Finch.Pool.Manager.get_pool_mod(pool, finch_pool))
  end

  # `Finch.start_pool/3` and `Finch.stop_pool/2` are not atomic with each other: an origin
  # whose HTTP/2 pool was started a moment earlier can land its entry *after* the stop, which
  # leaves the HTTP/2 pool in place and makes the HTTP/1 start a no-op. A second pass sees the
  # settled state and corrects it. Measured: 3 of 40 fresh origins hit the window once; none
  # needed a third attempt. The bound is a safety net, not the expected path — worst case it
  # spends `attempts × (await_absent + await_registered)` sleeping, so it stays small.
  @attempts 4

  defp replace(pool, finch_pool, pool_opts, attempts \\ @attempts)

  defp replace(pool, finch_pool, pool_opts, attempts) do
    stop_if_present(pool, finch_pool)
    # Wait for the removal to be visible. `stop_pool/2` returns as soon as `Supervisor.stop/1`
    # does, and a pool that was mid-start can still register itself afterwards — which would
    # land on top of the HTTP/1 pool started below and silently become the winner.
    :ok = await_absent(pool, finch_pool, 100)
    :ok = Finch.start_pool(pool, finch_pool, pool_opts)

    case await_registered(pool, finch_pool, 20) do
      {_name, Finch.HTTP1.Pool} ->
        :ok

      # Anything else — a different pool module, or `:not_found` when the entry never became
      # visible — means the same thing: the origin is not on the pool it was just given.
      # Both are worth another pass, and out of attempts both are reported rather than
      # claimed as done. This used to be four clauses, two of them unreachable because a
      # bare `other when attempts > 1` sat above the `:not_found` ones and swallowed them,
      # so an origin left unconfigured returned `:ok`.
      _other when attempts > 1 ->
        replace(pool, finch_pool, pool_opts, attempts - 1)

      other ->
        {:error, {:wrong_pool, other}}
    end
  end

  defp await_absent(pool, finch_pool, 0) do
    _ = pool
    _ = finch_pool
    :ok
  end

  defp await_absent(pool, finch_pool, attempts) do
    case Finch.Pool.Manager.get_pool_mod(pool, finch_pool) do
      :not_found ->
        :ok

      _present ->
        Process.sleep(2)
        await_absent(pool, finch_pool, attempts - 1)
    end
  end

  defp await_registered(_pool, _finch_pool, 0), do: :not_found

  defp await_registered(pool, finch_pool, attempts) do
    case Finch.Pool.Manager.get_pool_mod(pool, finch_pool) do
      :not_found ->
        Process.sleep(5)
        await_registered(pool, finch_pool, attempts - 1)

      registered ->
        registered
    end
  end

  # `Finch.stop_pool/2` reports `{:error, :not_found}` for an origin with no pool, so asking
  # first only adds a race: `start_pool/3` returns before the entry is visible, and a lookup
  # in between says "absent" while the pool is on its way.
  defp stop_if_present(pool, finch_pool) do
    case Finch.stop_pool(pool, finch_pool) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  catch
    # `Finch.stop_pool/2` reads a supervisor pid and then calls `Supervisor.stop/1` on it, so
    # a pool whose supervisor is already terminating makes that call exit. Nothing is left to
    # stop in that case — the entry is going away anyway — and letting the exit propagate would
    # turn a correct downgrade into a crash.
    :exit, _reason -> :ok
  end

  @doc """
  The origin of a client's `base_url` — scheme, host and port, without the path.

  This is the key Finch resolves a request against, so it is what `downgrade/2` needs.
  `base_url` is the endpoint (`https://api.example.test/v1`), and the vendor prefix is not
  part of pool identity.
  """
  @spec origin_of(LlmCall.Client.t()) :: String.t()
  def origin_of(%LlmCall.Client{base_url: base_url}) do
    case URI.parse(base_url) do
      %URI{scheme: scheme, host: host} = uri
      when is_binary(scheme) and is_binary(host) and scheme != "" and host != "" ->
        URI.to_string(%URI{
          scheme: scheme,
          host: host,
          port: if(default_port?(scheme, uri.port), do: nil, else: uri.port),
          userinfo: uri.userinfo
        })

      _other ->
        raise ArgumentError,
              "cannot find an origin in #{inspect(base_url)}: it needs a scheme and a host"
    end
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
