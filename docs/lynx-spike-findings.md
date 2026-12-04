# Why the framing invariants are properties, not Lean proofs

Date: 2026-12-04
Status: decision record. The experiment itself lives on the `lynx-spike` branch.

## What was tried

[`lynx`](https://hex.pm/packages/lynx) 0.2.0 translates a compiled Erlang/Elixir
program into Lean and checks theorems about it. It integrates cleanly here — the
dependency, a `lean-toolchain` file and `use Lynx.Case` in a laws module — and the
one law worth having was written for it: that a body split into arbitrary chunks
frames the same way as the same body delivered whole, for `LlmCall.SSE`.

That law cannot be verified today. The branch is `lynx-spike`; this file records
what stopped it, so the attempt is not repeated from scratch.

## Blocker 1: whole-module translation reaches the standard library

Even a law that only calls `LlmCall.SSE.new/0` fails, because translating the
module reaches code the law never executes:

```
(CompileError) re.erl:106: unsupported built-in function :erlang.nif_error/1
(CompileError) lib/macro.ex:2624: unsupported built-in function :erlang.atom_to_list/1
```

`cutoff &LlmCall.SSE.codec_input/2` removes the path through `re` (that function
decodes JSON), and `Macro` is then reached through generated struct and exception
code, where `cutoff` has nothing to name.

## Blocker 2: termination inference fails inside Elixir's own `String`

`LlmCall.Excerpt.of/1` is the cleanest target in the library: it trims, truncates at
200 characters and prefixes `": "`, and its moduledoc gives the bound as the reason
it exists. Translation succeeds, and Lean then refuses Elixir's unicode module:

```
fail to show termination for Elixir.String.Break.«do_trim_trailing_s/1»
  Cannot use parameter _0: failed to eliminate recursive application
```

`termination_suffix &Mod.fun/1, ~LEAN"partial_fixpoint"` exists for this, and moves
the burden to an admissibility proof for every successful return — Lean work on a
standard-library function, not on this library.

## Blocker 3: scope

Lynx cannot prove anything that touches the network or ports, so the transport layer
is out of reach by design. What remains is the pure middle: framing, the stream
assembler, the codecs' encode/decode mapping, and the validation functions.

## What was done instead

The same property, checked by sampling: eleven properties over three modules.

- `test/llm_call/sse_property_test.exs` — arbitrary chunks of arbitrary bytes; every
  single-byte cut of a well-formed stream; a complete stream leaving nothing for
  `flush/1`.
- `test/llm_call/event_stream_property_test.exs` — the same for Bedrock's binary
  framing, where the cut can fall inside a length field, a CRC, a header name length
  or a header value.
- `test/llm_call/stream_assembler_property_test.exs` — argument fragments assembled
  identically however split, `finish/1` inventing nothing on a second call, and
  `max_argument_bytes` honoured on both paths.

Two of these earned their place immediately: the SSE property found the shape that
exercises `cr_pending?/2` (a CRLF *between* two data lines of one event), and the
assembler property found that a `:tool_call_stop` event carrying its own `arguments`
bypassed `max_argument_bytes` entirely — fixed in `ee69874`.

## When to revisit

Lynx becomes usable here when it translates `re` and `Macro` (or offers module-level
cutoffs) and infers termination through `String.Break`. At that point
`test/laws/sse_test.exs` on the `lynx-spike` branch is the starting point; the
property tests state the same claim, so a proof that disagrees with them is a
counterexample to investigate rather than a formality.

Revisit only if the properties stop being enough. A proof is worth its cost when a
property cannot cover the input space — for example a claim about every byte
sequence rather than every generated one — and not merely because a proof exists.
