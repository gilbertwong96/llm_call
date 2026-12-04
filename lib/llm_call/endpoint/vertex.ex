defmodule LlmCall.Endpoint.Vertex do
  @moduledoc """
  Vertex's endpoint shape for the Gemini codecs.

  Google AI Studio serves `POST /v1beta/models/{model}:generateContent` on one host.
  Vertex serves the same body under
  `POST /v1/projects/{project}/locations/{location}/publishers/google/models/{model}:generateContent`,
  on a host that carries the location:

  | `location` | host |
  | --- | --- |
  | `us-central1`, `europe-west4` | `{location}-aiplatform.googleapis.com` |
  | `global` | `aiplatform.googleapis.com` — no `global-` prefix |
  | `us`, `eu` | `aiplatform.{location}.rep.googleapis.com` |

  `client_options/1` returns the host and the rewrite together, so the two cannot drift
  apart, and its `base_url` overrides the declaration's — which `use LlmCall.Provider`
  still requires, so a Vertex provider names its default location there:

      defmodule MyApp.Vertex do
        use LlmCall.Provider,
          base_url: "https://us-central1-aiplatform.googleapis.com",
          auth: {:header, "authorization"},
          codecs: [chat: LlmCall.Dialect.Gemini.GenerateContent]
      end

      MyApp.Vertex.client(
        Vertex.client_options(
          project: System.fetch_env!("GOOGLE_CLOUD_PROJECT"),
          location: "us-central1"
        ) ++ [api_key: "Bearer " <> access_token]
      )

  `auth` is a declaration key, and `{:header, name}` puts the value in as it stands, so
  `api_key:` carries the whole header value — Vertex's OAuth2 token needs its `Bearer `
  prefix. A `{module, function}` auth returns the header list and is the shape for a
  token that expires.

  The `paths:` half is a function, which `LlmCall.Provider` only accepts through
  `client/1`: a declaration value must be a literal. It rewrites the prefix the three
  Gemini codecs share — chat's `:generateContent` and `:streamGenerateContent`, Imagen's
  `:predict` and `:batchEmbedContents` — so one rule covers all three families. Anything
  else raises rather than being sent to a host that does not serve it.
  """

  @location_pattern ~r/\A[a-z0-9][a-z0-9-]*\z/
  @gemini_prefix "/v1beta/models/"

  @doc """
  The host that serves `location`.

  `global` maps to `aiplatform.googleapis.com` — the `{location}-` form would produce
  `global-aiplatform.googleapis.com`, which does not resolve — and `us`/`eu` to their
  multi-region hosts.
  """
  @spec base_url(String.t()) :: String.t()
  def base_url(location) do
    case location!(location) do
      "global" -> "https://aiplatform.googleapis.com"
      multi when multi in ["us", "eu"] -> "https://aiplatform.#{multi}.rep.googleapis.com"
      region -> "https://#{region}-aiplatform.googleapis.com"
    end
  end

  @doc """
  A `paths:` function that rewrites a Gemini path onto `project` and `location`.

  The model id and the method ride along, so the same function serves a streaming and a
  non-streaming call. A path the Gemini codecs do not produce raises `ArgumentError`.
  """
  @spec path(keyword()) :: (String.t() -> String.t())
  def path(opts) when is_list(opts) do
    project = project!(fetch!(opts, :project))
    location = location!(fetch!(opts, :location))
    prefix = "/v1/projects/#{project}/locations/#{location}/publishers/google/models/"

    fn
      @gemini_prefix <> rest ->
        prefix <> rest

      other ->
        raise ArgumentError,
              "#{inspect(other)} is not a Gemini path: LlmCall.Endpoint.Vertex rewrites " <>
                "the #{inspect(@gemini_prefix)} paths the Gemini codecs produce, and a " <>
                "client carrying other codecs would send this one to a host that does " <>
                "not serve it"
    end
  end

  @doc """
  The client options that point a Gemini provider at Vertex: `base_url:` and `paths:`.

      Gemini.client(Vertex.client_options(project: "p", location: "us-central1") ++ other)
  """
  @spec client_options(keyword()) :: keyword()
  def client_options(opts) when is_list(opts) do
    [base_url: base_url(fetch!(opts, :location)), paths: path(opts)]
  end

  defp fetch!(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "LlmCall.Endpoint.Vertex requires #{inspect(key)}"
    end
  end

  defp project!(project) when is_binary(project) and project != "" do
    if String.contains?(project, "/") do
      raise ArgumentError,
            "LlmCall.Endpoint.Vertex :project is one path segment, got: #{inspect(project)}"
    end

    project
  end

  defp project!(project) do
    raise ArgumentError,
          "LlmCall.Endpoint.Vertex :project must be a non-empty string, " <>
            "got: #{inspect(project)}"
  end

  defp location!(location) when is_binary(location) do
    if Regex.match?(@location_pattern, location) do
      location
    else
      raise ArgumentError,
            "LlmCall.Endpoint.Vertex :location must be a host label such as " <>
              "\"us-central1\", \"global\" or \"us\", got: #{inspect(location)}"
    end
  end

  defp location!(location) do
    raise ArgumentError,
          "LlmCall.Endpoint.Vertex :location must be a host label such as " <>
            "\"us-central1\", \"global\" or \"us\", got: #{inspect(location)}"
  end
end
