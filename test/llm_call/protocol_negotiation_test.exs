defmodule LlmCall.ProtocolNegotiationTest do
  # Not async: it starts pools and reads application env.
  use ExUnit.Case, async: false

  alias LlmCall.Application

  test "the default HTTP/2 pool opts are what an LLM stream wants" do
    # h2 is the default because the providers this library targets answer over it, and it
    # is the only protocol where one connection multiplexes. `size` is ignored on h2, so
    # the setting that matters is `count`, plus a keep-alive PING for a connection that
    # sits idle between calls.
    opts = Application.h2_pool_opts()
    assert opts[:protocols] == [:http2]
    assert opts[:count] == 1
    assert opts[:http2][:ping_interval] == Application.default_ping_interval()
  end

  test "the fallback HTTP/1 pool opts reach a hard concurrency ceiling" do
    opts = Application.h1_pool_opts()
    assert opts[:protocols] == [:http1]
    # HTTP/1 has no multiplexing, so `size` is a real ceiling and `count` shards it.
    assert opts[:size] == Application.default_pool_size()
    assert opts[:count] == Application.default_pool_count()
    refute Keyword.has_key?(opts, :http2)
  end

  test "a plaintext base_url is never given an HTTP/2 pool" do
    # Mint's HTTP/2 over `http://` assumes prior knowledge (h2c) and sends frames to a
    # server that is most likely speaking HTTP/1 text. A misdiagnosed failure there costs
    # one pool_timeout per request, so the scheme decides, not a guess about the backend.
    assert Application.pool_opts_for("http://localhost:8000")[:protocols] == [:http1]
    assert Application.pool_opts_for("https://api.openai.com")[:protocols] == [:http2]
  end
end
