defmodule LlmCall.DispatchOrderTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Client, Config, Error, Request}
  alias LlmCall.TestCodec.{Fake, FakeMedia}

  defp client(codecs) do
    %Client{
      provider: LlmCall.TestProvider,
      codecs: codecs,
      base_url: "https://api.example.test",
      headers: [],
      http_opts: [name: LlmCall.TestProvider.Finch],
      timeout: 5_000,
      config: Config.new()
    }
  end

  defp media_request,
    do: %LlmCall.Media.Request{modality: :image, model: "fake-1", prompt: "a cat"}

  test "complete/3 rejects streaming before it looks up the codec" do
    client = client(%{chat: Fake})

    assert {:error, %Error{kind: :validation, message: message}} =
             LlmCall.complete(client, %Request{stream: true}, codec: :nope)

    assert message =~ "stream"
  end

  test "generate/3 reports bad headers before a missing codec" do
    client = client(%{images: FakeMedia})

    assert {:error, %Error{message: message}} =
             LlmCall.generate(client, media_request(), headers: :bad)

    assert message =~ "headers"
  end

  test "complete/3 reports an undeclared codec before a bad request body" do
    client = client(%{chat: Fake})

    assert {:error, %Error{message: message}} =
             LlmCall.complete(client, %Request{model: nil}, codec: :nope)

    assert message =~ "does not declare"
  end
end
