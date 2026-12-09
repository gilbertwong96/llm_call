defmodule LlmCall.StreamDelta.Text do
  @moduledoc "Incremental text."

  @type t :: %__MODULE__{text: String.t()}

  defstruct [:text]
end

defmodule LlmCall.StreamDelta.ToolCall do
  @moduledoc """
  A tool-call fragment.

  `arguments` is the argument JSON as received; it may be a partial fragment
  until the call stops. `LlmCall.StreamAssembler` turns a fragment sequence into
  a complete `LlmCall.ToolCall`.
  """

  @type t :: %__MODULE__{
          id: String.t() | nil,
          name: String.t() | nil,
          arguments: String.t() | nil,
          index: non_neg_integer() | nil
        }

  defstruct [:id, :name, :arguments, :index]
end

defmodule LlmCall.StreamDelta.Thinking do
  @moduledoc """
  Incremental reasoning text, a reasoning signature, or both.

  A provider streams the text as it is generated and the signature at the end of the
  block, in an event whose `text` is `""`. Folding only `text` silently loses the
  signature, and the finished block then cannot be replayed: a provider rejects it,
  and this library reports a `:validation` error first. Take whichever field the
  event carries:

      def merge(%LlmCall.Content.Thinking{} = block, %__MODULE__{} = delta) do
        %{
          block
          | text: block.text <> delta.text,
            signature: delta.signature || block.signature,
            id: delta.id || block.id
        }
      end

  On the Responses wire the last delta of a reasoning item carries its `id` and the
  item's `encrypted_content` in `signature`, with an empty `text` when the stream
  already sent the text and the item's own text when it did not. An item the IR cannot
  model — one whose summary text is empty — arrives as `%LlmCall.StreamDelta.Raw{}` on
  a `:message_delta` when the stream sent no text for it, and folds into
  `%LlmCall.Content.Raw{type: "reasoning", data: delta.data}`; when text was streamed,
  that item completes with the terminal `:thinking_delta` instead, so the text the
  caller already folded stands.
  """

  @type t :: %__MODULE__{
          text: String.t(),
          signature: String.t() | nil,
          id: String.t() | nil
        }

  defstruct [:text, :signature, :id]
end

defmodule LlmCall.StreamDelta.MessageDelta do
  @moduledoc "A stop reason, usage, or both, arriving mid-stream."

  @type t :: %__MODULE__{
          stop_reason: LlmCall.stop_reason() | nil,
          usage: LlmCall.Usage.t() | nil
        }

  defstruct [:stop_reason, :usage]
end

defmodule LlmCall.StreamDelta.MessageStart do
  @moduledoc """
  The response identity a provider announced before its first delta.

  A `nil` field means *the provider did not announce it on the stream*, which is not the
  same as unknown: a caller that needs the model for the request it is about to send already
  has it. Bedrock keeps the request id in an HTTP header, not in the stream, so it reports
  neither.
  """

  @type t :: %__MODULE__{id: String.t() | nil, model: String.t() | nil}

  defstruct [:id, :model]
end

defmodule LlmCall.StreamDelta.Raw do
  @moduledoc "A provider payload the codec did not map to a canonical delta."

  @type t :: %__MODULE__{data: map()}

  defstruct [:data]
end
