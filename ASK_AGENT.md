# ask_agent: architecture

A CodeCompanion tool that lets one LLM agent delegate a subtask to another
LLM agent running in its own chat.

This document is written for a future session resuming work on it. It covers
what exists, why each piece is the way it is, and what the next requirement
(parallel / concurrent agent chains) will have to contend with.

---

## 1. Where the code lives

There are **two copies** of the plugin on this machine.

| Path | Role |
| --- | --- |
| `~/meta/dev/workspace/workshop/codecompanion.nvim` | Your fork. The source of truth. Git branch `fix-websearch`. |
| `%LOCALAPPDATA%\nvim-data\site\pack\core\opt\codecompanion.nvim` | The copy Neovim actually loads. A separate git clone pinned to the same commit. |

`init.lua` declares the plugin with `gh { src = 'jbsolomon/codecompanion.nvim', version = 'fix-websearch' }`, so
`vim.pack` resolves it into `nvim-data`. It is **not** a symlink to the working
tree.

**Consequence:** edits to the working tree do nothing until they are either
committed and pushed, or hand-copied into the `nvim-data` clone. The workflow is
`copy /Y` each changed file across.

**Always restart Neovim** after syncing. `package.loaded` caches modules.

### Files touched

In the fork:

- `lua/codecompanion/interactions/chat/tools/builtin/ask_agent.lua` — new. The tool.
- `lua/codecompanion/interactions/chat/delegation.lua` — new. Per-chat delegation
  depth.
- `lua/codecompanion/interactions/chat/tools/init.lua` — modified. Stamps
  `_chat_bufnr` onto the resolved tool's opts.
- `lua/codecompanion/interactions/chat/tool_registry.lua` — modified. Expands schema enum markers.
- `lua/codecompanion/config.lua` — modified. Registers `ask_agent`, adds `notify_level`.
- `lua/codecompanion/init.lua` — modified. Reads `notify_level` for the log handler.
- `tests/interactions/chat/tools/builtin/test_ask_agent.lua` — new. 13 tests.

Unrelated pre-existing dirt in the working tree, **not** part of this work:
`lua/codecompanion/utils/buffers.lua`,
`lua/codecompanion/interactions/chat/tools/builtin/edit_file/target.lua`,
`lua/codecompanion/utils/buffer_trace.lua` (untracked, but `init.lua` requires
it, so it must be synced too or Neovim fails to load).

In your config (`~/AppData/Local/nvim/my_llm.lua`): the `ask_agent` entry under
`interactions.chat.tools`, pointing at `http-strata.cpp` with a 600s timeout.

---

## 2. How a delegation runs

```
parent LLM emits ask_agent tool call
  -> orchestrator pops the tool, asks for approval (cmd_string builds the label)
  -> ask_agent.cmds[1] runs
       validates args, resolves the adapter
       records the child's depth in the delegation table
       Chat.new { hidden = true, tools = granted, approval_mode = "ask" }
       child:add_message(user task)
       child:submit { auto_submit = true }
  -> control returns to the orchestrator; the tool is still "running"
       (output_cb has not fired)

child chat runs autonomously
  -> child LLM emits a tool call
  -> orchestrator fires CodeCompanionToolApprovalRequested
  -> ask_agent's autocmd sees the child's bufnr and opens it in a new tab
  -> user answers g1/g2/g3/g4 in the child's buffer

child finishes
  -> Chat:done -> Chat:finish -> dispatch("on_completed")
  -> ask_agent reads the answer and the tool-call history from child.messages
  -> finish() closes the child buffer, stops the watchdog, clears the depth
  -> cb({ status = "success", data = ... })
  -> orchestrator:success -> output.success -> chat:add_tool_output
  -> parent LLM sees the answer on its next turn
```

---

## 3. The non-obvious mechanisms

Each one is load bearing. Do not "simplify" them without understanding why.

### 3.1 The child is created hidden and shown on demand

`Chat.new` with `hidden = false` calls `Chat.open`, which calls
`Chat.close_last_chat({ keep_window = true })` and **reuses the last chat's
window**. That would steal the parent's window and leave the parent in an empty
buffer.

Opening a window synchronously inside the parent's tool execution also
deadlocks.

So: `hidden = true` at creation. An autocmd on
`CodeCompanionToolApprovalRequested` opens the child in a **new tab** the
moment it needs approval. `tabnew` cannot displace the parent's layout, unlike
`shared.ui.open`, which splits relative to the current window.

`opts.focus` (default `false`) controls whether `nvim_set_current_win` is
called afterwards. With the default, the user must switch tabs to answer.

### 3.2 The answer comes from `child.messages`, not the buffer

The delegate's answer is the **last LLM message with no tool calls**. Reading
it from `add_buf_message` picks up the approval prompt text and tool chrome,
because those are also buffer writes.

`read_answer(chat_obj)` scans `chat_obj.messages` backwards for that shape.

### 3.3 `Chat:done` can return early, so `on_completed` is not enough

`Chat:done` bails out when `self.status` is empty:

```lua
if not self.status or self.status == "" then
  self._turn_in_progress = false
  return self:reset()
end
```

A cancelled request leaves exactly that state. `Chat:finish` never runs, so
`on_completed` never fires, and the tool would hang until the watchdog.

`on_cancelled` is therefore a **second settlement path**, not a nicety. Both
paths call `finish()`, which is idempotent via the `settled` flag.

### 3.4 What the parent is shown, and who decides

By default the parent gets the delegate's answer and nothing else. The answer
is the payload of the delegation; the delegate's tool calls and their arguments
are a question about a chat the parent does not own.

Arguments are the leak. A `run_command` argument is the whole command line, so
a token in it reaches the parent. Paths also disclose the user's home directory
and repo layout.

So the trail is opt-in, per tool call, through the `audit` argument. The user's
decision is taken once, at the approval gate: `cmd_string` prefixes the label
with `audit requested,` when the argument is present, so approving the call is
what grants the audit and rejecting the call rejects it with the delegation.
There is deliberately **no second prompt**. A prompt after the fact would ask
the user to judge a question they had already answered, and it would arrive
while the delegate's buffer was already closed.

`opts.allow_audit = false` removes the capability. `audit = true` is then
ignored and the answer comes back alone.

**The trail is a record, not a summary.** Every call, in the order made, with
its arguments intact. A summary of an audit is not an audit: the parent cannot
tell one command from nineteen hidden ones, so it has to guess, and the guess
is where errors come from.

`MAX_OUTPUT = 25000` bounds the whole payload. The answer is assembled first
and is never cut by the trail. If the trail exceeds what is left, it is cut at
a **line boundary** so no call is half-present, and the omission is counted
rather than silent. Cutting the tail instead, as `finish()` does for an
unbounded payload, would eat the answer.

### 3.5 The delegate is told how to submit its answer

Only the delegate's **last** LLM message with no tool calls is read. Everything
before it is discarded, whether it was a plan, a progress note or a question to
itself.

Without saying so, the delegate writes its working notes as though they were
the deliverable, and the last of them is what arrives. A delegate asked to
report on remaining tasks returned a fragment of its final turn — a sentence
about two flags and a status column — because it had been working across
thirty-two tool calls and several intermediate messages, and nothing told it
that only the last one counts.

`build_message` therefore carries a "How to submit your answer" section. It
states that the last message is the only one read, that it must stand alone,
and that a report asked for is the report. This is a prompt, not a mechanism:
`read_answer` cannot tell a working note from a deliverable, so the delegate
has to.

### 3.6 The watchdog measures the model, not the user

`vim.fn.timer_start` runs on wall-clock time. If the delegate is sitting on an
approval prompt, the elapsed time is the *user's* keypress time, not the
model's.

The watchdog therefore checks the child's buffer for `"Approval Required"` and
**re-arms the timer** when it finds one, rather than settling. When no prompt is
pending it fails the tool.

Checking once at fire time is not enough. A prompt answered one second before
the deadline still leaves the delegate working, and a one-shot check would fail
it. The implementation tracks a `deadline` and re-arms for whatever time
remains, so the timeout is a real budget rather than a single sample.

### 3.7 Depth is per-chat state, not a config mutation

`ask_agent` must not recurse forever. The child gets `ask_agent` back, but at
`depth + 1`.

Depth lives in `codecompanion.interactions.chat.delegation`, a table keyed by
chat buffer:

```lua
delegation.set(child.bufnr, depth + 1, parent_bufnr) -- after Chat.new
local depth = delegation.depth(self.opts._chat_bufnr) -- at execution time
```

It cannot live in the shared config. `tool_registry:add_single_tool` stores only
the tool's *schema* in `self.schemas`; the executable tool is re-resolved from
`config.interactions.chat.tools` inside `_resolve_and_prepare_tool` at execution
time. The parent's `finish()` runs when the delegate answers, which is *after*
the child has already resolved and run `ask_agent`. A config mutation made by
the parent would not be visible to the child.

`_chat_bufnr` is stamped onto the resolved tool's opts in
`Tools:_resolve_and_prepare_tool`, because that is the object that actually
executes. Nothing in the shared config is mutated, so nesting and concurrency
are both safe and there is nothing to restore.

`delegation.set` must happen **after** `Chat.new`, since the child's buffer id
is allocated inside it. That is safe: the tool reads the depth when it executes,
which is strictly later.

`MAX_DEPTH = 3`.

### 3.8 Schema enums are expanded at registration, not at call time

The schema is captured once per chat (`add_schema` stores
`resolved_tool.schema`) and JSON-encoded on every request. So a static enum
cannot know the chat's tool set.

`tool_registry.lua` expands two private markers before storing the schema:

- `items.tools_enum = true` on an array property → `enum` = the chat's tools.
- `agents_enum = true` on a string property → `enum` = `opts.agents`.

Both markers are **deleted** after expansion, because an unknown keyword in the
JSON schema can make strict OpenAI-compatible endpoints 400.

`add_single_tool` passes `tool_config.opts` through to `add_schema` because the
resolved module carries no opts. Without that, `agents_enum` has nothing to
read.

**The enum steers the model; the runtime check enforces it.** Models ignore
enums under pressure, so `ask_agent` re-validates both the agent name and the
tool names and returns a listing error. Both layers are required — but only when
`agents` is configured. See §4.

### 3.9 `format_summary` truncates and escapes

`tool_calls.format_summary` collapses whitespace, truncates the detail to 100
characters, and runs `escape_formatting` over the whole string.

Consequences, both deliberate:

- `cmd_string` uses **no backticks** — they would render as literal `` \` ``.
- `cmd_string` returns only the **first line** of the task. The full task is
  available via `gv`.

The 100-char limit is shared by every tool and was not changed.

### 3.10 `output.success` is what reaches the chat

`output_cb` advances the orchestrator. It does **not** write to the chat.
`output.success` is the only place that calls `chat:add_tool_output`. An empty
`success` handler silently swallows the answer.

---

## 4. Configuration

```lua
interactions.chat.tools.ask_agent = {
  opts = {
    agents = nil,        -- list of adapter names the LLM may delegate to
    adapter = nil,       -- default delegate when the LLM doesn't choose
    require_approval_before = true,
    timeout = 300,       -- seconds
    focus = false,       -- take focus when the delegate's window opens
    approval_mode = nil, -- the delegate's approval mode; defaults to "ask"
    allow_audit = true,  -- whether a delegation may ask for the audit trail
  },
}
```

There is no depth key in user config. Depth lives in the delegation table,
keyed by chat buffer — see §3.7.

`agents` is the list offered in the schema. When set, it is **also** enforced
at runtime, and an omitted agent choice resolves to `agents[1]`. When nil, the
adapter property is unconstrained and falls back to `adapter`, then the chat's
adapter.

When `agents` is nil nothing constrains the adapter: both the schema enum and
the runtime check are driven off the same list, so an invented adapter name is
caught only by `adapters.resolve` failing.

`approval_mode` is a live footgun. It is read from the **shared** tool config,
so setting it to `"auto"` makes every delegate auto-approve its own tool calls,
and the system prompt's "each call is shown to the user" becomes false. Worse,
`ask_agent` sets no `require_cmd_approval`, so in `auto` mode
`Approvals:is_approved` returns `true` and the delegate's calls skip the gate
entirely.

`"default"`, `""` and `nil` all mean "no preference". `"default"` is not a
registered adapter; models reach for it, so it is treated as absent rather
than rejected.

### 4.1 The audit trail and what it discloses

The output has two parts, and only the first is on by default:

```
<the delegate's answer>

Audit trail of the agent's 2 calls:
- read_file {"filepath": "/tmp/secret.txt"}
- run_command {"cmd": "curl -H \"Authorization: Bearer sk-...\" ..."}
```

Every call is present, in the order made, with its arguments whole. The trail
appears **after** the answer, never before. It exists only when the parent
passed `audit = true` on the tool call, and only when the user let that call
through. See §3.4.

The one call left out is `submit_answer`. Its argument is the answer itself,
which is already the first part of the output, so listing it would send the
answer twice and take half the 25K budget before any other call was read. The
count in the header is the number of calls rendered.

---

## 5. Tests

```
nvim --headless --noplugin -u ./scripts/minimal_init.lua ^
  -c "lua MiniTest.run_file('tests/interactions/chat/tools/builtin/test_ask_agent.lua')"
```

Run from the fork's root. **13 cases, 0 failures.**

The orchestrator test rebuilds `tools` against `chat.bufnr` and refreshes it.
`tests.helpers.setup_chat_buffer` builds `Tools.new({ bufnr = 1 })` while the
chat it returns gets buffer `2`, and `Approvals` keys its state by buffer, so
the approval lookup must be given the chat's own buffer.

The audit tests inject a tool call into the delegate's history by wrapping
`Chat:done`. The mock adapter answers in one turn, so there is no other point
at which a call could be added before `on_completed` reads the history.

### What is not covered

- The tab-opening path (needs a real window event loop).
- Whether pressing `g2` in the child resumes the child. **Verified by hand,
  never headless.** This is the weakest point in the test suite.
- The audit trail's line-boundary cut. No test builds a trail long enough to
  exceed `MAX_OUTPUT`, so the omission count is untested.
- That the delegate obeys the "How to submit your answer" instruction. It is a
  prompt, not a mechanism, and only a live adapter can show whether it works.
- Depth propagation across a real two-level chain. The delegation table is
  tested directly, but no test drives a grandchild.

---

## 6. Verified against the live adapter

`http-strata.cpp` answering a trivial task end to end returns `PONG` with
`status = "success"`. `child:close()` is deferred past the builder's scheduled
fold callback, which still holds the buffer.

---

## 7. Known rough edges

- **Hand-copied runtime.** Commit and push, or `vim.pack` reverts everything.
  `buffer_trace.lua` must be synced alongside `init.lua` or Neovim fails to load.
- **`test_init.lua` has 10 failures** in its `cli()` group. Pre-existing;
  confirmed by `git stash`. Not caused by this work. A full `MiniTest.run()`
  also exceeds a 300s wall clock, so run individual files rather than the suite.
- **The audit trail can be large.** Every call carries its arguments intact, so
  a delegate that ran eighty shell commands produces eighty full command lines.
  `MAX_OUTPUT` bounds the payload and the trail is cut at a line boundary, but
  the cut means the parent sees fewer calls, not shorter ones.
- **The tools enum is global, not per-chat.** It lists every configured tool,
  not just the ones this chat has loaded. Using `in_use` would be accurate but
  `add_schema` runs before `in_use[tool] = true`, and tools are added one at a
  time, so the list would be incomplete and order-dependent.
- **`delegation.set` has no `BufWipeout` cleanup,** so entries accumulate for
  the life of the Neovim session. One small entry per delegate: a leak, not a
  bug.

---

## 8. The next requirement: parallel / concurrent agent chains

The design is **fundamentally sequential** today. One tool call, one child, one
`settled` flag, one watchdog. Everything below is what will break or need
rethinking.

### 8.1 The orchestrator runs one tool at a time

`Orchestrator:setup_next_tool` pops from a queue and calls `execute_tool`. A
tool's `output_cb` fires `go_to_next_tool`, which pops the next. So multiple
`ask_agent` calls in one LLM response **do** get queued — but each blocks the
next until its `output_cb` fires.

That means three parallel delegations currently run **serially**, each waiting
for a human. This is the core problem to solve.

Options, in order of invasiveness:

1. **Fan-out inside one tool call.** Add a `tasks` array argument; one
   `ask_agent` call spawns N children and calls `output_cb` once, when all
   settle. Keeps the orchestrator untouched. Loses per-task approval labelling
   and makes the label meaningless.
2. **Let the tool return without settling.** Call `output_cb` immediately with
   a "started" status, and deliver the real answer later via
   `chat:add_tool_output` keyed on the tool call id. The orchestrator moves on;
   the answer arrives out of band. This is the most honest model of concurrency.

   The plumbing is closer than it looks. `Runner:run_tool` already supports
   returning `nil` and calling `output_handler` later, and
   `Orchestrator:success` / `Orchestrator:error` do not depend on
   `setup_next_tool`. The actual blocker is `Orchestrator:finalize_tool`, which
   sets `self.tool = nil` — so a late answer would arrive with no tool to
   attribute it to. Fix that, not the orchestrator's structure.
3. **Change the orchestrator** to allow a tool to stay in flight across
   `setup_next_tool`. Most correct, largest blast radius.

### 8.2 The watchdog is per-call but the timer namespace is global

`vim.fn.timer_start` returns an id; `finish()` stops it. With N children there
are N timers and N `finish` closures. The `settled` flag is already per-call
(a local), so that part survives — but the approval-group name
`"CodeCompanionAskAgentApproval:" .. child.bufnr` is per-buffer and would need
to stay so.

### 8.3 Window management does not scale to N tabs

Each child opens its own tab. Three concurrent delegates means three tabs, and
with `focus = false` the user has no indication which one is waiting.

Consider: one shared tab with N buffers, or a notification per pending approval
rather than a tab each. `config.interactions.chat.tools.opts.notify_on_approval`
already exists and fires `utils.notify("Tool approval required")` — but it does
not say *which* chat.

### 8.4 Approval collisions

Two children can request approval at the same moment. The approval prompt is
written into `chat.bufnr` and the keymaps are buffer-local, so they do not
collide — but the user sees two prompts in two tabs and must know which to
answer. Ordering is undefined.

### 8.5 Result aggregation

`build_audit` and `read_answer` are per-child. With N children the parent
needs N trails plus N answers, and `MAX_OUTPUT` is applied per payload in
`finish()`. Aggregating N capped payloads can still exceed what the parent's
context wants.

`MAX_OUTPUT` bounds one delegation, so N delegations cost N times it. With the
trail carrying every call's arguments whole, that is a large multiple: a
delegate that ran eighty shell commands produces eighty full command lines,
and three such children produce two hundred and forty.

Decide the aggregation shape before writing the concurrency: per-child blocks
labelled by agent name is the obvious one, but it multiplies the output size.

### 8.6 Depth semantics change

`MAX_DEPTH = 3` bounds a *chain*. With parallelism the interesting quantity is
total work, not chain length: a depth-3 tree with 3 children each is 39 agents.
Consider a budget on total concurrent children rather than depth alone.

---

## 9. Suggested order of attack

1. Decide the fan-out model (§8.1). Option 1 is smallest; option 2 is most
   correct. If option 2, start by making `finalize_tool` not clear `self.tool`.
2. Then window management (§8.3) and aggregation (§8.5), which are UX rather
   than correctness.