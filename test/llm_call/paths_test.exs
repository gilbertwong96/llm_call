defmodule LlmCall.PathsTest do
  use ExUnit.Case, async: false

  alias LlmCall.Client

  defmodule Declaring do
    @moduledoc false

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :none,
      paths: %{"/fake" => "/declared"},
      codecs: [chat: LlmCall.TestCodec.Fake],
      http_opts: [name: LlmCall.TestProvider.Finch]
  end

  test "a declared paths map reaches the client" do
    assert %Client{paths: %{"/fake" => "/declared"}} = Declaring.client()
  end

  test "a client paths option merges over the declaration on the same key" do
    client = Declaring.client(paths: %{"/fake" => "/mine", "/other" => "/x"})

    assert client.paths == %{"/fake" => "/mine", "/other" => "/x"}
  end

  test "paths defaults to an empty map" do
    assert LlmCall.TestProvider.client(api_key: "k").paths == %{}
  end

  test "a malformed paths option is rejected at build time" do
    for paths <- [
          :bad,
          ["/fake"],
          %{fake: "/x"},
          %{"/fake" => :nope},
          %{"/fake" => "no-slash"},
          %{"/fake" => "/x?y=1"},
          %{"/fake" => "/x#frag"},
          %{"/fake" => ""}
        ] do
      assert_raise ArgumentError, ~r/:paths/, fn -> Declaring.client(paths: paths) end
    end
  end

  test "a malformed paths declaration is rejected at use time" do
    assert_raise ArgumentError, ~r/:paths/, fn ->
      Code.compile_string("""
      defmodule LlmCall.TestCodec.BadPaths do
        @moduledoc false
        use LlmCall.Provider,
          base_url: "https://x.test",
          auth: :none,
          paths: %{"/fake" => "no-slash"},
          codecs: [chat: LlmCall.TestCodec.Fake]
      end
      """)
    end
  end
end
