defmodule LlmCall.Dialect.Gemini.Schema do
  @moduledoc """
  The OpenAPI subset Gemini accepts as a function's `parameters`.

  Both Gemini codecs share it. `generateContent` and `interactions` are two request
  dialects for one vendor's tools, so a schema one refuses is a schema the other would
  send and the endpoint would refuse with nothing naming the construct.

  `codec` is the protocol that asked, and it names the error, so a caller sees which
  codec refused the request rather than having to infer it.
  """

  alias LlmCall.Dialect.Helpers
  alias LlmCall.ToolSpec

  @unsupported ~w(additionalProperties $ref $defs prefixItems oneOf const allOf not)
  @map_keys ~w(items not contains propertyNames if then else additionalProperties
               unevaluatedProperties unevaluatedItems contentSchema)
  @list_keys ~w(anyOf allOf oneOf prefixItems)
  @map_of_maps_keys ~w(properties patternProperties dependentSchemas definitions $defs)

  @doc """
  Validates one tool's `parameters` against the subset.

  Only a `kind: :function` tool carries a schema, so only it is checked. A `nil` is the
  built-in case and the empty-schema case both, and stays valid; anything that is not a
  map is refused rather than sent, matching the same check in
  `LlmCall.Dialect.Helpers.validate_tool_spec/3`.
  """
  @spec validate_tool(ToolSpec.t(), module()) :: :ok | {:error, LlmCall.Error.t()}
  def validate_tool(%ToolSpec{kind: :function, parameters: parameters}, codec)
      when is_map(parameters) do
    validate(parameters, codec, "tool parameters")
  end

  def validate_tool(%ToolSpec{kind: :function, parameters: nil}, _codec), do: :ok

  def validate_tool(%ToolSpec{kind: :function}, codec),
    do: Helpers.error(codec, "tool parameters must be a map")

  def validate_tool(_spec, _codec), do: :ok

  @doc """
  Validates any schema position — a function's `parameters` or a `responseSchema`.

  `label` names the position in the error, so one message reads
  `tool parameters.properties.city: …` and another `responseSchema.type: …`.
  """
  @spec validate_schema(term(), module(), String.t()) :: :ok | {:error, LlmCall.Error.t()}
  def validate_schema(schema, codec, label), do: validate(schema, codec, label)

  defp validate(schema, codec, label) when is_map(schema) do
    with :ok <- validate_keys(schema, codec, label),
         :ok <- validate_type(schema, codec, label) do
      schema
      |> Map.to_list()
      |> Helpers.first_error(fn {key, value} -> validate_child(key, value, codec, label) end)
    end
  end

  defp validate(schema, codec, label) when is_list(schema) do
    Helpers.first_error(schema, &validate(&1, codec, label))
  end

  defp validate(_schema, _codec, _label), do: :ok

  defp validate_keys(schema, codec, label) do
    Enum.find_value(@unsupported, :ok, fn key ->
      if Map.has_key?(schema, key) do
        Helpers.error(codec, "#{label}: Gemini cannot express `#{key}`")
      end
    end)
  end

  defp validate_type(schema, codec, label) do
    case Map.fetch(schema, "type") do
      :error -> :ok
      {:ok, type} when is_binary(type) -> validate_type_name(type, codec, label)
      {:ok, type} -> unsupported_type(type, codec, label)
    end
  end

  defp validate_type_name(type, codec, label) do
    if type == String.upcase(type), do: :ok, else: unsupported_type(type, codec, label)
  end

  defp unsupported_type(type, codec, label) do
    Helpers.error(codec, "#{label}: Gemini `type` must be uppercase, got: #{inspect(type)}")
  end

  defp validate_child(key, value, codec, label) when key in @map_keys,
    do: validate(value, codec, "#{label}.#{key}")

  defp validate_child(key, value, codec, label) when key in @list_keys,
    do: validate(value, codec, "#{label}.#{key}")

  defp validate_child(key, value, codec, label)
       when key in @map_of_maps_keys and is_map(value) do
    value
    |> Map.to_list()
    |> Helpers.first_error(fn {name, schema} ->
      validate(schema, codec, "#{label}.#{key}.#{name}")
    end)
  end

  defp validate_child(_key, _value, _codec, _label), do: :ok
end
