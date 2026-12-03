# Lynx spike: what the tool can and cannot verify here

Date: 2026-12-03
Branch: `lynx-spike` (not merged)

`lynx` 0.2.0 ("formally verify Erlang/Elixir programs through embedded LEAN
proofs", by José Valim) was evaluated against this library. It integrates
cleanly; it cannot currently reach the modules where bugs would hide.

## Integration (works)

```elixir
# mix.exs
{:lynx, "~> 0.2", only: :test}
```

```
# lean-toolchain
leanprover/lean4:v4.36.0
```

`elan`/`lake`/`lean` must be installed; Lean 4.36.0 is what Lynx 0.2.0 needs.
`MIX_ENV=test mix test test/laws/sse_test.exs` runs a laws group and emits the
generated Lean theorem, writing translated sources to `tmp/<Module>/<group>/`.

A control law over functions defined inside the law module itself translates and
produces a theorem, so the pipeline is sound on this project.

## Blocker 1: whole-module translation drags the standard library in

A law that only calls `LlmCall.SSE.new/0` still fails, because translating the
module reaches code the law never executes:

```
(CompileError) re.erl:106: unsupported built-in function :erlang.nif_error/1
(CompileError) lib/macro.ex:2624: unsupported built-in function :erlang.atom_to_list/1
```

`cutoff &LlmCall.SSE.codec_input/2` removes the `re` path (that function decodes
JSON), but `Macro` is then reached through the struct/exception machinery. There
is no per-function `cutoff` for generated code such as `__struct__/0` or
`defexception`.

Reproduce:

```
mix test test/laws/sse_test.exs
```

## Blocker 2: termination inference fails inside Elixir's own `String`

The cleanest target in this library is `LlmCall.Excerpt.of/1` — it trims,
truncates at 200 characters, and prefixes `": "`, and its moduledoc states the
bound as the reason it exists. Translation succeeds, and Lean then refuses to
accept Elixir's unicode module:

```
fail to show termination for Elixir.String.Break.«do_trim_trailing_s/1»
  Cannot use parameter _0: failed to eliminate recursive application
```

Lynx offers `termination_suffix &Mod.fun/1, ~LEAN"partial_fixpoint"` for exactly
this, which moves the burden to an admissibility proof for every successful
return. That is Lean work on a standard-library function, not on this library.

## Blocker 3: scope

Even with both blockers solved, Lynx cannot prove anything that touches the
network or ports, so the transport layer — HTTP, SSE over sockets, WebSocket
frames, the SigV4 signer's interaction with `:crypto` — is out of reach by
design. What remains is the pure middle: framing (`LlmCall.SSE`,
`LlmCall.EventStream`), `LlmCall.StreamAssembler`, the codecs' encode/decode
mapping, and the validation functions.

## What a law would be worth here

The highest-value property for this codebase is the one `test/laws/sse_test.exs`
states: **a body split into arbitrary chunks frames the same way as the same body
delivered whole**. `LlmCall.SSE` carries `buffer` and `cr_pending?` across calls
only to make that hold, and it is the bug class that shows up as a rare
production failure when a provider flushes mid-event. It is blocked by Blocker 1.

Second is **`LlmCall.Excerpt.of/1` is bounded**: blocked by Blocker 2.

## Verdict

Do not merge this spike. Two reasons:

1. No law in it verifies yet, so the branch proves nothing about the library.
2. Keeping `{:lynx, "~> 0.2", only: :test}` in `mix.exs` requires every
   contributor and CI runner to install Elan plus a Lean toolchain, and `mix ci`
   would run Lean on every test invocation, for zero verification value today.

Revisit when Lynx translates `re`/`Macro` (or offers module-level cutoffs) and
infers termination through `String.Break`. The laws in
`test/laws/sse_test.exs` are written and ready for that day.

## Side finding, unrelated to Lynx

Reading `excerpt.ex` for this spike: `@limit 200` is applied with
`String.length/1` and `String.slice/3`, both grapheme-based, so the bound is 200
_graphemes_, not bytes. A payload of 200 four-byte emoji yields an ~800-byte
message. That is consistent with the moduledoc ("trimmed and truncated so a large
body does not become an error message of the same size") but not with a reader
assuming bytes.
