# Interface Contract — london-nvim-server ⇄ Bandleader Client

Authoritative wire protocol for the Neovim ("bandleader") client. Everything the client
needs to send and handle is here: transport, envelopes, every message type, every payload,
streaming order, actions, and the buffer-header format the client authors.

Source of truth: `schema/Messages.kt`, `schema/Payloads.kt`, `schema/AgentProfile.kt`,
`ccw/ContextHeaderParser.kt`, `Application.kt`, `routing/MessageRouter.kt`,
`webhook/handlers/*`.

---

## 1. Transport

| Property | Value |
|----------|-------|
| Protocol | Plain TCP |
| Default bind | `0.0.0.0:4096` (override `--hostname` / `--port`) |
| Framing | **Newline-delimited JSON** — exactly one JSON object per line, UTF-8, terminated by `\n` |
| Direction | Full-duplex; server may push frames at any time (streaming), not just in reply |
| Server version | `1.0.0` (in `SESSION_READY`) |

Rules:
- One message = one line. No embedded raw newlines in the JSON line (encode them inside string values as `\n`).
- The server reads with `readUTF8Line()`. Send valid JSON — **malformed lines are silently dropped** (logged server-side, no reply). The client gets no error for bad JSON, so validate before sending.
- The server serializes its writes (mutex) and flushes per frame, so frames never interleave.

### Serialization conventions (kotlinx.serialization)
- `encodeDefaults = true`: the server emits **all** fields, including defaults — the client should not assume a field is absent just because it holds a default value.
- `ignoreUnknownKeys = true`: the client may include extra fields; the server ignores them. Likewise the client should ignore unknown fields/message types for forward compat.
- **Enums serialize as their exact constant name string** — e.g. `"Large"`, `"REPLACE_BUFFER"`, `"Starting"`. Case matters.

---

## 2. Envelopes

### ClientMessage (client → server)
| Field | Type | Required | Description | Example |
|-------|------|----------|-------------|---------|
| type | ClientMessageType (enum string) | yes | Message kind (see §4) | `"CHAT_REQUEST"` |
| sessionId | String | yes | Server-authoritative session id. Send `""` on the first `CONNECT`; adopt the id from `SESSION_READY` afterward. (Server routes by socket, so this field is informational — but send it.) | `"a41f-…"` |
| requestId | String | yes | Client-generated correlation id. Echoed on every reply / ack / error / streamed frame for this request. Use a fresh UUID per request. | `"req-7"` |
| payload | object | yes | Type-specific payload (see §4). Send `{}` when a type has no payload. | `{ "content": "…" }` |

### ServerMessage (server → client)
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| type | ServerMessageType (enum string) | yes | Message kind (see §5) |
| sessionId | String | yes | This session's id |
| requestId | String | yes | The `requestId` of the client message that triggered this (or the in-flight request for streamed frames) |
| actions | Action[] | yes | Client-side side effects (buffer edits / kv store). Usually `[]`; populated on `ACTION` and on the `CONTEXT_SYNC` `ACK`. See §6. |
| payload | object | yes | Type-specific payload (see §5). May be `{}` (e.g. on `ACTION`, where everything is in `actions`). |

---

## 3. Connection lifecycle

```
client                                   server
  │  TCP connect                            │
  │ ── CONNECT (ConnectPayload) ──────────▶ │  creates session (assigns sessionId)
  │ ◀──────────── SESSION_READY ─────────── │  {sessionId, serverVersion}
  │                                         │
  │ ── CONTEXT_SYNC (BufferPayload) ──────▶ │  upsert header context
  │ ◀──────── ACK (+STORE actions) ──────── │
  │ ◀──────── CONTEXT_UPDATE (if changed) ─ │
  │                                         │
  │ ── CHAT_REQUEST (BufferPayload) ──────▶ │  runs agent (async)
  │ ◀═ AGENT_STATUS / ALGO_STEP / LLM_CALL  │  ← stream (see §7)
  │ ◀═ LLM_TOKEN / TOOL_CALL / ACTION …     │
  │ ◀──────── LLM_COMPLETE ──────────────── │  terminal (or LLM_ERROR)
  │                                         │
  │ ── DISCONNECT / TCP close ────────────▶ │  session cancelled
```

`DISCONNECT` is handled at the socket level (no reply); simply closing the TCP connection also cancels the session and all in-flight agent work.

---

## 4. Client → Server messages

`ClientMessageType` enum: `CONNECT, DISCONNECT, CONTEXT_SYNC, CHAT_REQUEST, INLINE_REQUEST, AGENT_REGISTER, SPEC_APPROVE, SPEC_REJECT, ANSWER, CANCEL, PAUSE, RESUME, QUEUE_MESSAGE`.

| type | payload | Server response |
|------|---------|-----------------|
| `CONNECT` | ConnectPayload | `SESSION_READY` |
| `CONTEXT_SYNC` | BufferPayload | `ACK` (may carry STORE actions) + `CONTEXT_UPDATE` if goal/todo changed |
| `CHAT_REQUEST` | BufferPayload | Stream (§7) then `LLM_COMPLETE`, or `LLM_ERROR` |
| `INLINE_REQUEST` | InlineRequestPayload | `LLM_COMPLETE` (model `"small"`) or `LLM_ERROR` |
| `AGENT_REGISTER` | AgentRegisterPayload | `ACK` |
| `SPEC_APPROVE` | SpecApprovePayload | `ACK` |
| `SPEC_REJECT` | SpecRejectPayload | `ACK` |
| `ANSWER` | AnswerPayload | `ACK` (resolves a pending `QUESTION` / `DESTRUCTIVE_CONFIRM`) |
| `CANCEL` | (ignored, send `{}`) | `ACK` |
| `PAUSE` | (none, send `{}`) | `ACK` — parks the running agent at the next statement boundary |
| `RESUME` | (none, send `{}`) | `ACK` — unpauses |
| `QUEUE_MESSAGE` | QueueMessagePayload | `ACK` — queues a follow-up the agent drains via `drain_queue` |
| `DISCONNECT` | (none) | none |

Any handler that throws returns an **`ERROR`** frame (see §5) with the same `requestId`.

### ConnectPayload
| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| cwd | String? | no | null | Working directory; bounds all file/bash tools |
| neovimVersion | String? | no | null | Informational |
| agents | AgentProfile[] | no | `[]` | Agent profiles to register up front (see §8). `"default"` always exists server-side. |
| contextConfig | ContextConfig | no | defaults | See §8 |

### BufferPayload  (used by `CONTEXT_SYNC` and `CHAT_REQUEST`)
| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| content | String | **yes** | — | Full buffer text. Doubles as the chat prompt **and** the source of header context (§9). Missing `content` makes the message fail (→ `ERROR`). |
| name | String | no | `""` | Buffer name; becomes `activeBuffer` |
| bufnr | Int | no | 0 | Buffer number; targeted by buffer `Action`s |
| cursor | CursorPosition | no | `{line:0,col:0}` | Cursor position |

`CursorPosition`: `{ line: Int = 0, col: Int = 0 }`

### InlineRequestPayload  (inline/ghost-text completion)
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| prefix | String | yes | Text before the cursor |
| suffix | String | yes | Text after the cursor |
| language | String | yes | Filetype/language hint |
| cwd | String | yes | Working directory |

### AgentRegisterPayload
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| profile | AgentProfile | yes | Registered/replaced under `profile.name` (see §8) |

### Other client payloads
| Payload | Fields |
|---------|--------|
| QueueMessagePayload | `text: String` |
| SpecApprovePayload | `version: String` |
| SpecRejectPayload | `reason: String` |
| AnswerPayload | `questionId: String`, `answer: String` |

---

## 5. Server → Client messages

`ServerMessageType` enum: `SESSION_READY, LLM_TOKEN, LLM_COMPLETE, LLM_ERROR, AGENT_STATUS, TOOL_CALL, LLM_CALL, QUESTION, DESTRUCTIVE_CONFIRM, ALGO_STEP, CONTEXT_UPDATE, ACTION, BUDGET_ALERT, SELF_REVIEW, ERROR, ACK`.

| type | payload | When |
|------|---------|------|
| `SESSION_READY` | SessionReadyPayload | Reply to `CONNECT` |
| `ACK` | AckPayload | Reply to acked requests; `CONTEXT_SYNC` ack also carries STORE actions |
| `LLM_COMPLETE` | LlmCompletePayload | Terminal frame of `CHAT_REQUEST` / `INLINE_REQUEST` |
| `LLM_ERROR` | LlmErrorPayload | `CHAT_REQUEST` / `INLINE_REQUEST` failed |
| `ERROR` | LlmErrorPayload (`{error}`) | **Any** handler threw (parse-ok but processing failed) |
| `AGENT_STATUS` | AgentStatusPayload | Agent run lifecycle (Starting/Completed/Failed) |
| `ALGO_STEP` | AlgoStepPayload | Algorithm step stream (started/pre/post) |
| `LLM_CALL` | LlmCallPayload | LLM call boundary (pre/post) — debug/observability |
| `LLM_TOKEN` | LlmTokenPayload | Per-token stream during an LLM call |
| `TOOL_CALL` | ToolCallPayload | Tool dispatch boundary (pre/post) |
| `ACTION` | `{}` (everything in `actions`) | Agent-driven buffer write / kv store (`emit_buffer`, `store`) |
| `CONTEXT_UPDATE` | ContextUpdatePayload | Persistent goal/todo/facts/algorithm changed |
| `QUESTION` | QuestionPayload | Agent asks the human a free-form question |
| `DESTRUCTIVE_CONFIRM` | DestructiveConfirmPayload | Agent needs confirmation for a destructive op |
| `BUDGET_ALERT` | BudgetAlertPayload | Agent-specified context/time/llm_call budget breach |
| `SELF_REVIEW` | SelfReviewPayload | LLM-judge verdict over the run's trace |

### SessionReadyPayload
| Field | Type | Description |
|-------|------|-------------|
| sessionId | String | Authoritative session id — adopt it |
| serverVersion | String | e.g. `"1.0.0"` |

### AckPayload
| Field | Type | Description |
|-------|------|-------------|
| requestId | String | The acked request's id (also in the envelope) |

### LlmCompletePayload
| Field | Type | Description |
|-------|------|-------------|
| fullResponse | String | Final assistant text (CHAT) or completion text (INLINE). **Note:** buffer rendering is done via `ACTION` frames (`emit_buffer`); this field is the completion signal/text, it does not itself mutate the buffer. |
| model | String | Model label (`"large"`/`"small"`/model id) |
| usage | UsageInfo | `{ inputTokens: Int, outputTokens: Int, model: String }` |

### LlmErrorPayload  (also used by `ERROR`)
| Field | Type | Description |
|-------|------|-------------|
| error | String | Human-readable error message |

### AgentStatusPayload
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| status | AgentRunStatus | yes | `Starting` \| `Running` \| `ToolCalling` \| `Completed` \| `Failed` |
| message | String? | no | Present on `Failed` (the error message) |
| iteration | Int? | no | Loop iteration, when applicable |

### AlgoStepPayload
| Field | Type | Required | Description | Example |
|-------|------|----------|-------------|---------|
| phase | String | yes | `started` \| `pre` \| `post` | `"pre"` |
| op | String | yes | Opcode / control keyword; `"script"` on the `started` frame | `"llmcall"` |
| line | String | yes | The algorithm source line; **full script text** on the `started` frame | `"llmcall(model) -> reply"` |
| depth | Int | yes (default 0) | Indentation depth | `1` |
| iteration | Int? | no | Loop iteration counter | `3` |
| result | String? | no | Short result string — **post phase only** | `"has_tool_calls=true"` |

### LlmCallPayload
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| phase | String | yes | `"pre"` (call starting) \| `"post"` (usage reported) |
| model | String | yes | Model id |
| callType | String? | on `pre` | e.g. `"Agent"` |
| promptTokens | Int? | on `post` | Prompt tokens |
| completionTokens | Int? | on `post` | Completion tokens |

### LlmTokenPayload
| Field | Type | Description |
|-------|------|-------------|
| token | String | One streamed token (concatenate in order to reconstruct the streaming reply) |

### ToolCallPayload
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| phase | String | yes | `"pre"` \| `"post"` |
| tool | String | yes | Tool id: `bash` \| `read_file` \| `write_file` \| `list_dir` \| `ask_user` |
| args | String? | on `pre` | Raw JSON arguments string |
| result | String? | on `post` | Tool result (may be truncated for the stream) |

### QuestionPayload  → reply with `ANSWER {questionId, answer}`
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| questionId | String | yes | Correlate the `ANSWER` |
| question | String | yes | Prompt to show the user |
| options | String[]? | no | Suggested choices; free-form answer allowed |

### DestructiveConfirmPayload  → reply with `ANSWER {questionId, answer}` (`"yes"`/`"no"`)
| Field | Type | Description |
|-------|------|-------------|
| questionId | String | Correlate the `ANSWER` |
| operation | String | e.g. `"overwrite"`, `"delete"` |
| path | String | Target path |

### ContextUpdatePayload
| Field | Type | Required | Description |
|-------|------|----------|-------------|
| goal | String? | no | Current persistent goal |
| todo | String? | no | Current persistent todo (raw markdown checklist text) |
| facts | String? | no | Current facts |
| algorithm | String? | no | Current algorithm name |
| changed | String[] | yes (default `[]`) | Which keys changed this update — render only these |

### BudgetAlertPayload  (`kind` selects which fields are set)
| Field | Type | Set when | Description |
|-------|------|----------|-------------|
| kind | String | always | `"context"` \| `"time"` \| `"llm_call"` |
| model | String? | time/llm_call | Model id |
| pct | Double? | context | Context usage fraction (0..1) |
| threshold | Double? | context | Configured threshold fraction |
| elapsedMs | Long? | time | Elapsed run time |
| durationMs | Long? | llm_call | This call's duration |
| budgetMs | Long? | time/llm_call | Configured budget |

### SelfReviewPayload
| Field | Type | Description |
|-------|------|-------------|
| passed | Boolean | Did the run satisfy its goal (judge verdict) |
| reasoning | String | One-line rationale |
| model | String | Judge model id |

---

## 6. Actions (`ServerMessage.actions[]`)

Client-side side effects. Carried on `ACTION` frames (agent `emit_buffer`/`store`) and on the
`CONTEXT_SYNC` `ACK` (STORE templates). Apply each in array order.

### Action
| Field | Type | Default | Used by |
|-------|------|---------|---------|
| type | ActionType | — | all |
| bufnr | Int | 0 | buffer ops — target buffer |
| content | String | `""` | REPLACE_BUFFER, APPEND_BUFFER, INSERT_AT |
| line | Int | 0 | INSERT_AT, MOVE_CURSOR |
| col | Int | 0 | MOVE_CURSOR |
| key | String | `""` | STORE |
| value | String | `""` | STORE |

### ActionType
| Value | Meaning | Reads |
|-------|---------|-------|
| `REPLACE_BUFFER` | Replace whole buffer with `content` | bufnr, content |
| `APPEND_BUFFER` | Append `content` to buffer | bufnr, content |
| `INSERT_AT` | Insert `content` at `line` | bufnr, content, line |
| `MOVE_CURSOR` | Move cursor to `line`,`col` | bufnr, line, col |
| `STORE` | Persist `value` under `key` in the client's kv store | key, value |

> The default and bundled agent algorithms emit assistant output via `APPEND_BUFFER`
> (or `REPLACE_BUFFER` for doc/diagram agents). `LLM_COMPLETE` no longer carries buffer
> actions — treat `ACTION` frames as the buffer-mutation channel.

---

## 7. CHAT_REQUEST streaming order

For one `CHAT_REQUEST` (all frames share its `requestId`), expect roughly:

1. `AGENT_STATUS` `Starting`
2. `ALGO_STEP` `started` (full script text in `line`)
3. Per executed statement: `ALGO_STEP` `pre` → (effects) → `ALGO_STEP` `post`
   - On an `llmcall`: `LLM_CALL pre` → `LLM_TOKEN`* → `LLM_CALL post`
   - On `dispatch_tools`/`tool`: `TOOL_CALL pre` → `TOOL_CALL post` (per tool call)
   - On `emit_buffer`/`store`: `ACTION` frame
   - On a budget breach: `BUDGET_ALERT`; on `self_review`: `SELF_REVIEW`
4. `CONTEXT_UPDATE` whenever goal/todo/facts/algorithm change (e.g. a ```` ```todo ```` block in the reply)
5. `AGENT_STATUS` `Completed` (or `Failed`)
6. **`LLM_COMPLETE`** — terminal

On failure: **`LLM_ERROR`** (agent/LLM error) instead of `LLM_COMPLETE`, or **`ERROR`** if the
request handler itself threw. Frame *interleaving* is possible; rely on `type` + `phase` +
`requestId`, not strict positional order. A minimal client can ignore all debug streams
(`ALGO_STEP`, `LLM_CALL`, `TOOL_CALL`, `LLM_TOKEN`, `AGENT_STATUS`, `BUDGET_ALERT`,
`SELF_REVIEW`) and act only on `ACTION` + `LLM_COMPLETE`/`LLM_ERROR`/`QUESTION`/
`DESTRUCTIVE_CONFIRM`/`CONTEXT_UPDATE`.

---

## 8. Config objects

### AgentProfile
| Field | Type | Required | Default | Description |
|-------|------|----------|---------|-------------|
| name | String | yes | — | Profile key (`"default"` always exists) |
| systemPrompt | String | no | `"You are a helpful coding assistant."` | Base system prompt |
| tools | ToolName[] | no | all | `Bash, ReadFile, WriteFile, ListDir, AskUser` |
| model | ModelSize | no | `Large` | `Large` \| `Small` |
| maxIterations | Int | no | 20 | Global `while`-loop cap; exceeding throws |
| requireDestructiveApproval | Boolean | no | true | Gate destructive ops behind `DESTRUCTIVE_CONFIRM` |
| algorithm | String | no | `"default"` | Script name loaded from `<AGENT_SCRIPT_DIR>/<name>.agent`, else bundled, else built-in |

> Removed (do **not** send): `injectContext`. Context injection is now controlled by the
> algorithm script (the `inject` primitive), not a profile flag.

### ContextConfig
| Field | Type | Default | Description |
|-------|------|---------|-------------|
| injectActiveBuffer | Boolean | true | (reserved) inject the active buffer |
| injectAllSyncedFiles | Boolean | false | (reserved) inject all synced files |
| maxInjectedFiles | Int | 5 | (reserved) cap on injected files |

> Removed (do **not** send): `injectTaskList`.

### Enums (serialize as the exact name string)
- `ModelSize`: `Large`, `Small`
- `ToolName`: `Bash`, `ReadFile`, `WriteFile`, `ListDir`, `AskUser`
- `AgentRunStatus`: `Starting`, `Running`, `ToolCalling`, `Completed`, `Failed`
- `ActionType`: `REPLACE_BUFFER`, `APPEND_BUFFER`, `INSERT_AT`, `MOVE_CURSOR`, `STORE`

---

## 9. Buffer header (CCW) format — authored by the client

`BufferPayload.content` carries persistent session context in `--- … ---` frontmatter, parsed
on every `CONTEXT_SYNC` and `CHAT_REQUEST`. **Upsert semantics:** a present non-blank key
replaces the stored value; an absent or blank key leaves the stored value untouched (never wipes).

Canonical flat-sibling layout:
```
--- header ---
algorithm: planner        # or `agent:` (alias). Overrides profile.algorithm for the run.
goal: ship the failover feature
todo:
  [ ] write tests
  [x] wire backup
facts: uses Ollama as backup
---

--- user ---
<the prompt / conversation body>
```
- A bare `---` toggles the header section on/off; `--- name ---` opens a named section (`user`, etc.).
- `algorithm` (or `agent`) selects the agent script; it overrides the profile's `algorithm`.
- `goal` / `facts` are inline values (text after the colon).
- `todo` is the **raw checklist block** — its indented child lines, carried verbatim.
- When persistent `goal`/`todo` change as a result of the request, the server replies with `CONTEXT_UPDATE` (`changed` lists the keys). The agent may also rewrite `todo` by emitting a fenced ```` ```todo ```` block in its reply.

### Multi-repo "sessions" → STORE templates
On `CONTEXT_SYNC`, the parser also scans the body for session tags and seeds client kv entries.
A `repos:` header maps names→paths; body nodes tagged `{{sessionId:description}}` produce a
STORE action per tag (`key = "session/<sessionId>"`, `value =` a starter buffer template) returned
on the `ACK`. The client persists each under its `key`. Tag syntax: `{{id}}` or `{{id:description}}`.

---

## 10. Errors — summary

| Situation | Client sees |
|-----------|-------------|
| Malformed JSON line | *nothing* (dropped + server log) — validate before sending |
| Agent/LLM failure during CHAT/INLINE | `LLM_ERROR { error }` |
| Any other handler threw | `ERROR { error }` (same `requestId`) |
| TCP closed | Session + in-flight work cancelled server-side |

Every `ERROR`/`LLM_ERROR` echoes the originating `requestId`, so a client can fail the matching
in-flight request.
</content>
</invoke>
