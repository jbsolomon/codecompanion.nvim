local adapter_utils = require("codecompanion.adapters.utils")
local config = require("codecompanion.config")
local log = require("codecompanion.utils.log")

local fmt = string.format

local CONSTANTS = {
  -- A chain of agents delegating to each other must not run forever
  MAX_DEPTH = 3,
  -- How much thinking the delegate does. These are the canonical levels; each
  -- adapter's schema key and level values are looked up in REASONING_SETTINGS
  REASONING_LEVELS = { "off", "low", "medium", "high", "xhigh" },
  -- How each adapter spells the canonical levels. Every level names the schema
  -- key it is written to and the value that key holds, because a level does not
  -- always sit on the effort key: DeepSeek and Kimi carry "off" on "thinking.type"
  -- because their effort key has no value for it.
  -- An adapter absent from this table speaks the OpenAI spelling, which
  -- DEFAULT_REASONING_VALUES holds.
  REASONING_SETTINGS = {
    openai_legacy = {
      levels = {
        off = { key = "reasoning_effort", value = "minimal" },
        low = { key = "reasoning_effort", value = "low" },
        medium = { key = "reasoning_effort", value = "medium" },
        -- No xhigh here; the schema's ceiling is high
        high = { key = "reasoning_effort", value = "high" },
        xhigh = { key = "reasoning_effort", value = "high" },
      },
    },
    gemini = {
      levels = {
        off = { key = "thinking_level", value = "none" },
        low = { key = "thinking_level", value = "low" },
        medium = { key = "thinking_level", value = "medium" },
        high = { key = "thinking_level", value = "high" },
        xhigh = { key = "thinking_level", value = "high" },
      },
    },
    -- DeepSeek V4 carries only high and max on the effort key
    deepseek = {
      levels = {
        off = { key = "thinking.type", value = "disabled" },
        low = { key = "reasoning_effort", value = "high" },
        medium = { key = "reasoning_effort", value = "high" },
        high = { key = "reasoning_effort", value = "high" },
        xhigh = { key = "reasoning_effort", value = "max" },
      },
    },
    -- Kimi K2.7 carries only max on the effort key
    kimi = {
      levels = {
        off = { key = "thinking.type", value = "disabled" },
        low = { key = "reasoning_effort", value = "max" },
        medium = { key = "reasoning_effort", value = "max" },
        high = { key = "reasoning_effort", value = "max" },
        xhigh = { key = "reasoning_effort", value = "max" },
      },
    },
  },
  -- What to send for an adapter with no entry above. OpenAI is the one adapter
  -- whose schema already speaks the canonical levels, so its values are the
  -- fallback; the key they land on is whichever effort key the schema defines.
  DEFAULT_REASONING_VALUES = {
    off = "none",
    low = "low",
    medium = "medium",
    high = "high",
    xhigh = "xhigh",
  },
  -- Keys tried in turn to find where that value goes
  DEFAULT_REASONING_KEYS = { "reasoning.effort", "reasoning_effort" },
  -- The whole payload: the answer first, then the audit trail when one was
  -- requested. The answer is never cut by the trail, so the trail is what
  -- gives way, and it gives way at a call boundary.
  MAX_OUTPUT = 25000,
  -- Seconds to wait for a delegate before giving up
  DEFAULT_TIMEOUT = 300,
}

---Build the task message the delegate receives
---@param args { task: string, context?: string, tools?: string[] }
---@return string
local function build_message(args)
  local message =
    "You have been invoked to complete a single subtask by another agent. Work autonomously and don't ask questions."
  message = message .. fmt("\n\n## Task\n%s", args.task)
  if args.context and args.context ~= "" then
    message = message .. fmt("\n\n## Context\n%s", args.context)
  end
  if args.tools and #args.tools > 0 then
    message = message
      .. fmt(
        "\n\n## Tools granted to you\n%s\nEach of your tool calls is shown to the user for approval, so state plainly what each is for. Call each tool with the arguments its own schema requires, and no others: an argument the schema does not define is silently ignored, so a wrong or invented one fails without telling you.",
        table.concat(args.tools, ", ")
      )
  else
    message = message .. "\n\n## Tools granted to you\nNone. You have no tools; answer from the task and context alone."
  end

  -- The caller is given one message and nothing else, so the delegate has to
  -- know that its working notes are discarded. Without this it writes them as
  -- though they were the deliverable, and the last of them is what arrives.
  message = message
    .. "\n\n## How to submit your answer\n"
    .. "You are given several turns. Everything you write outside the submit_answer tool is discarded, whether it was a plan, a progress note or a question to yourself.\n"
    .. 'So: work in as many turns as you need, then call submit_answer once with the complete answer in its `answer` argument. It must not refer to earlier turns, to a previous message, or to work you intend to do next. No preamble, no "I will now", no trailing offer to continue. If the task asked for a report, the `answer` argument is the report.'

  return message
end

---The agents the LLM may delegate to. Taken from the tool's configured `agents`
---list so the model is never offered an adapter the user didn't approve.
---@param tool_opts table
---@return string[]|nil
local function configured_agents(tool_opts)
  local agents = tool_opts and tool_opts.agents
  if type(agents) ~= "table" or #agents == 0 then
    return nil
  end
  local names = {}
  for _, name in ipairs(agents) do
    if type(name) == "string" and name ~= "" then
      table.insert(names, name)
    end
  end
  return #names > 0 and names or nil
end

---The reasoning setting for an adapter: the schema key and value a canonical
---level is written as. An adapter with no entry of its own gets the OpenAI
---values, placed on whichever effort key its schema actually defines.
---@param adapter CodeCompanion.HTTPAdapter
---@param opts { level: string }
---@return { key: string, value: string }|nil
local function reasoning_setting(adapter, opts)
  local settings = CONSTANTS.REASONING_SETTINGS[adapter.name or ""]
  if settings then
    return settings.levels[opts.level]
  end

  for _, key in ipairs(CONSTANTS.DEFAULT_REASONING_KEYS) do
    if type(adapter.schema[key]) == "table" then
      return { key = key, value = CONSTANTS.DEFAULT_REASONING_VALUES[opts.level] }
    end
  end

  return nil
end

---Build the settings for the delegate's chat, asking for a reasoning level the
---adapter's schema can actually carry. Adapters that define no such key keep
---their default, and a level the schema cannot carry is dropped rather than sent.
---@param opts { adapter: CodeCompanion.HTTPAdapter, level?: string }
---@return table
local function build_delegate_settings(opts)
  local settings = {}

  if not opts.level then
    return settings
  end

  local level_setting = reasoning_setting(opts.adapter, { level = opts.level })

  if not level_setting then
    log:warn("[ask_agent] The `%s` agent has no reasoning setting for `%s`", opts.adapter.name, opts.level)
    return settings
  end

  local key = level_setting.key
  local value = level_setting.value

  local schema = opts.adapter.schema[key]
  local choices = schema.choices
  if type(choices) == "function" then
    choices = choices(opts.adapter, { async = false })
  end

  if type(choices) == "table" and #choices > 0 and not vim.tbl_contains(choices, value) then
    log:warn("[ask_agent] The `%s` agent does not support a reasoning level of `%s`", opts.adapter.name, opts.level)
    return settings
  end

  settings[key] = value

  return settings
end

---Does the user's config permit audit at all?
---@param tool_opts table
---@return boolean
local function audit_permitted(tool_opts)
  return not (tool_opts and tool_opts.allow_audit == false)
end

---The label the user approves. It must say that audit was requested, because
---approving the call is what grants it. Kept short: format_summary truncates
---the detail at 100 characters and escapes markdown, so no backticks and no
---prose. The full task stays available through `gv`.
---@param tool table The resolved tool, carrying `args` and `opts`
---@return string
local function cmd_string_label(tool)
  local call_args = tool.args or {}
  local call_opts = tool.opts or {}

  -- The audit request comes first: it is the part of the call the user is
  -- being asked to permit, and the label is truncated at 100 characters.
  local summary
  if call_args.audit == true then
    summary = "audit requested, "
  else
    summary = ""
  end

  local adapter = call_args.adapter or call_opts.adapter
  if not adapter or adapter == "" or adapter == "default" then
    adapter = config.interactions.chat.adapter or "default"
  end
  summary = summary .. fmt("sub-agent %s", tostring(adapter))

  local first_line = vim.trim(tostring(call_args.task or ""):match("^[^\n]*") or "")
  if first_line ~= "" then
    summary = summary .. ": " .. first_line
  end

  return summary
end

---@class CodeCompanion.Tool.AskAgent: CodeCompanion.Tools.Tool
return {
  name = "ask_agent",
  kind = "execute",

  system_prompt = [[Delegate a self-contained subtask to another LLM agent with ask_agent. The agent runs in its own chat, visible to the user in a split, and returns only its final answer. The task must make sense without this conversation - include every file path, snippet and constraint it needs.

You decide what the agent may do: pass the tool names it needs in the `tools` argument. The user sees every tool call the agent makes and approves each one, so grant the narrowest set that lets the work finish. An agent with no tools can only reason over the task and context you give it. Wait for the answer, then continue. Don't delegate work that is trivial or depends on state you haven't passed along.

The answer you get back is the agent's answer. Report it to the user.

Set `audit = true` to also receive a record of every call the agent made, in order, each with its arguments whole, placed after the answer. The record is the least controlled part of the output: a delegate that ran a shell command can put a secret in it. The user decides, per call, whether you see it. When they withhold it the answer says so. Don't request audit for a subtask whose answer already tells you what you need.

Set `reasoning` to change how much the agent thinks. `off` for a task that needs no thinking, `low` for a mechanical task such as a lookup, `high` or above for work that needs weighing options. Omit to leave the agent's own default in place.]],

  schema = {
    type = "function",
    ["function"] = {
      name = "ask_agent",
      description = "Invoke another LLM agent to complete a subtask and return its answer. The agent runs in a separate, user-approval-gated chat.",
      parameters = {
        type = "object",
        properties = {
          task = {
            type = "string",
            description = "The self-contained task for the agent, written so it makes sense without this conversation.",
          },
          context = {
            type = "string",
            description = "Optional supporting context for the agent, such as a code excerpt or constraints.",
          },
          tools = {
            type = "array",
            items = { type = "string", tools_enum = true },
            description = "The tools the agent is allowed to use, by name. Each call it makes is approved by the user. Omit for a reasoning-only agent.",
          },
          adapter = {
            type = "string",
            agents_enum = true,
            description = "The agent to delegate to, by name. Pick from the listed agents. Omit to use the default agent.",
          },
          label = {
            type = "string",
            description = "A short name for this subtask, shown to the user and used to tell one delegated answer from another. Give one whenever you run more than one agent.",
          },
          audit = {
            type = "boolean",
            description = "Ask the user for permission to see a record of the calls the agent made, after its answer. The record carries the argument targets, so it may contain secrets. Omit for the answer alone.",
          },
          reasoning = {
            type = "string",
            enum = CONSTANTS.REASONING_LEVELS,
            description = "How much the agent thinks before it answers. Omit to use the agent's own default.",
          },
        },
        required = { "task" },
      },
    },
  },

  cmds = {
    ---@param self CodeCompanion.Tool.AskAgent
    ---@param args table The arguments from the LLM's tool call
    ---@param opts { input: any, output_cb: fun(msg: { status: "success"|"error", data: string }) }
    ---@return nil
    function(self, args, opts)
      local api = vim.api
      local cb = vim.schedule_wrap(opts.output_cb)

      if not args or not args.task or vim.trim(args.task) == "" then
        return cb({ status = "error", data = "No task provided for the ask_agent tool" })
      end

      -- opts flows from the tool's config through _resolve_and_prepare_tool,
      -- so anything set under `opts` in the config lands here
      local tool_opts = self.opts or {}

      -- The depth is read from the delegation table, keyed by the chat this
      -- tool is running in. It cannot come from opts: opts is assembled from
      -- the shared config at execution time, and the parent's config mutation
      -- is undone before the child resolves the tool. See delegation.lua.
      local delegation = require("codecompanion.interactions.chat.delegation")
      local depth = delegation.depth(self.opts and self.opts._chat_bufnr or 0)
      if depth >= CONSTANTS.MAX_DEPTH then
        return cb({
          status = "error",
          data = fmt("Delegation depth limit of %d reached; answer the subtask yourself", CONSTANTS.MAX_DEPTH),
        })
      end

      -- "default" is what an LLM reaches for when it doesn't know the adapter
      -- names, and it isn't a registered one. Treat it as "no preference" and
      -- fall through to the tool's configured adapter, then the chat's.
      local adapter_name = args.adapter
      if not adapter_name or adapter_name == "" or adapter_name == "default" then
        adapter_name = tool_opts.adapter or config.interactions.chat.adapter
      end

      -- Enforce the configured agent list here as well as in the schema. The
      -- enum steers the model; this is what actually stops it.
      local allowed = configured_agents(tool_opts)
      if allowed then
        local known = {}
        for _, name in ipairs(allowed) do
          known[name] = true
        end
        if adapter_name and not known[adapter_name] then
          return cb({
            status = "error",
            data = fmt(
              "`%s` is not an available agent. Available agents: %s",
              tostring(adapter_name),
              table.concat(allowed, ", ")
            ),
          })
        end
        -- No choice was made, so take the first configured agent
        if not adapter_name or adapter_name == "" or adapter_name == "default" then
          adapter_name = allowed[1]
        end
      end

      if not adapter_name then
        return cb({
          status = "error",
          data = "No adapter specified: set opts.adapter on the ask_agent tool, or pass the adapter argument",
        })
      end

      local ok, resolved = pcall(require("codecompanion.adapters").resolve, adapter_name)
      if not ok or not resolved then
        local names = allowed or vim.tbl_keys((config.adapters or {}).http or {})
        table.sort(names)
        return cb({
          status = "error",
          data = fmt(
            "Couldn't resolve the agent `%s`. Available agents: %s",
            tostring(adapter_name),
            table.concat(names, ", ")
          ),
        })
      end

      -- Concurrent delegations would otherwise overwrite each other's answers.
      -- The label names the subtask to a reader; the call id makes the key unique
      -- when two calls carry the same label.
      local answer_key = vim.trim(tostring(args.label or ""))
      if answer_key == "" then
        answer_key = adapter_utils.pairing_id(self.function_call or {}) or fmt("call-%d", depth)
      end

      local settled = false
      local child
      local watchdog
      local approval_group

      -- The audit is one parameter of the tool call, so it needs no second
      -- prompt. The user approves the call knowing the audit is in it, or
      -- rejects the call.
      local wants_audit = args.audit == true and audit_permitted(tool_opts)

      ---@param status "success"|"error"
      ---@param content string
      local function finish(status, content)
        if settled then
          return
        end
        settled = true
        if watchdog then
          pcall(vim.fn.timer_stop, watchdog)
        end
        if approval_group then
          pcall(api.nvim_del_augroup_by_name, "CodeCompanionAskAgentApproval:" .. child.bufnr)
        end
        if child and api.nvim_buf_is_valid(child.bufnr) then
          -- Defer: the child's builder has a vim.schedule'd fold callback that
          -- still holds the buffer, and closing it now makes that parse fail
          vim.schedule(function()
            if api.nvim_buf_is_valid(child.bufnr) then
              pcall(function()
                child:close()
              end)
            end
          end)
        end
        if status == "success" then
          if #content > CONSTANTS.MAX_OUTPUT then
            content = content:sub(1, CONSTANTS.MAX_OUTPUT) .. "\n[output truncated]"
          end
          content = fmt("Answer from the `%s` agent:\n\n%s", adapter_name, content)
        end
        cb({ status = status, data = content })
      end

      -- The parent agent decides what the child may do. Reject unknown names
      -- rather than dropping them: a silently dropped tool leaves the model
      -- believing the child can do something it can't. ask_agent itself is
      -- excluded so the child can't delegate the question straight back.
      local requested = (type(args.tools) == "table" and args.tools) or tool_opts.tools or {}
      local granted = {}
      local unknown = {}
      for _, name in ipairs(requested) do
        if name == "ask_agent" then
          table.insert(granted, name)
        elseif config.interactions.chat.tools[name] then
          table.insert(granted, name)
        else
          table.insert(unknown, tostring(name))
        end
      end

      if #unknown > 0 then
        local available = {}
        for name, tool_cfg in pairs(config.interactions.chat.tools or {}) do
          if name ~= "opts" and name ~= "groups" and type(tool_cfg) == "table" then
            table.insert(available, name)
          end
        end
        table.sort(available)
        return cb({
          status = "error",
          data = fmt(
            "Unknown tool%s: %s. Available tools: %s",
            #unknown > 1 and "s" or "",
            table.concat(unknown, ", "),
            table.concat(available, ", ")
          ),
        })
      end

      -- The delegate's answer is whatever it handed to the submit_answer tool.
      -- Nothing else in its history counts: reading the last LLM message meant
      -- reporting a progress note whenever the delegate was cut short.
      local function read_answer(chat_obj)
        return chat_obj.submitted_answers and chat_obj.submitted_answers[answer_key]
      end

      ---The delegate's final message, which is its conclusion when it made tool
      ---calls and its best guess when it did not. Anything written before the
      ---last tool call is work in progress, so it is skipped.
      ---@param chat_obj CodeCompanion.Chat
      ---@return string|nil
      local function get_final_message(chat_obj)
        local last_tool_call_at = 0
        for index, message in ipairs(chat_obj.messages) do
          if message.tools and message.tools.calls then
            last_tool_call_at = index
          end
        end

        for index = #chat_obj.messages, last_tool_call_at + 1, -1 do
          local message = chat_obj.messages[index]
          if message.role == config.constants.LLM_ROLE and not (message.tools and message.tools.calls) then
            local content = vim.trim(message.content or "")
            if content ~= "" then
              return content
            end
          end
        end
      end

      -- Collect what the delegate did. The trail is rendered from this list,
      -- and submit_answer is dropped there rather than here, because
      -- describe_missing_answer needs to know the call was made.
      --
      -- Each call becomes one entry, deduplicated by call id so a streamed call
      -- arriving across several messages counts once. The arguments are kept:
      -- "read_file" alone doesn't say which file was read.
      local function read_tool_calls(chat_obj)
        local seen = {}
        local calls = {}
        for _, msg in ipairs(chat_obj.messages) do
          for _, call in ipairs((msg.tools and msg.tools.calls) or {}) do
            local id = call.id or call.call_id
            if not (id and seen[id]) then
              if id then
                seen[id] = true
              end
              local fn = call["function"] or {}
              table.insert(calls, { name = fn.name or call.name or "unknown", arguments = fn.arguments })
            end
          end
        end
        return calls
      end

      ---Say why the delegate handed back nothing, so the cause is read off the
      ---evidence rather than guessed at
      ---@param chat_obj CodeCompanion.Chat
      ---@return string
      local function describe_missing_answer(chat_obj)
        local stored_keys = vim.tbl_keys(chat_obj.submitted_answers or {})
        local called_submit_answer = false
        for _, call in ipairs(read_tool_calls(chat_obj)) do
          if call.name == "submit_answer" then
            called_submit_answer = true
          end
        end

        return fmt(
          "The `%s` agent returned no output.\n- answer key: %s\n- answers stored: %s\n- called submit_answer: %s\n- tool calls made: %d",
          adapter_name,
          answer_key,
          #stored_keys > 0 and table.concat(stored_keys, ", ") or "none",
          tostring(called_submit_answer),
          #read_tool_calls(chat_obj)
        )
      end

      -- Render the audit trail: every call, in the order made, with its
      -- arguments intact. A summary of an audit is not an audit: the caller
      -- cannot tell one command from nineteen hidden ones, and has to guess.
      -- So nothing is dropped except at a call boundary, and the drop is
      -- counted rather than silent.
      --
      -- submit_answer is left out. Its argument is the whole answer, which is
      -- already at the front of the payload; counted too, it appears twice and
      -- takes half the 25K budget with it. A delegate whose only call was
      -- submit_answer therefore has an empty trail, and a delegate that made no
      -- calls at all must not read as having audited its own answer.
      ---@param calls { name: string, arguments: string|nil }[]
      ---@return string
      local function build_audit(calls)
        local lines = {}
        for _, call in ipairs(calls) do
          if call.name ~= "submit_answer" then
            local arguments = call.arguments
            if type(arguments) ~= "string" or arguments == "" then
              arguments = "{}"
            end
            table.insert(lines, fmt("- %s %s", call.name, arguments))
          end
        end

        if #lines == 0 then
          return "The agent made no tool calls."
        end

        return fmt("Audit trail of the agent's %d calls:\n%s", #lines, table.concat(lines, "\n"))
      end

      -- Hand the answer to the parent, with the audit trail behind it when the
      -- parent asked for one. The answer is always first and always whole, so
      -- the trail is what gives way when the budget runs out, and it gives way
      -- at a call boundary with the omission counted rather than silent.
      ---@param answer string
      ---@param calls { name: string, arguments: string|nil }[]
      local function deliver(answer, calls)
        if not wants_audit then
          return finish("success", answer)
        end

        local trail = build_audit(calls)
        local budget = CONSTANTS.MAX_OUTPUT - #answer - 64
        if budget > 0 and #trail > budget then
          -- Cut at a line boundary so no call is half-present
          local kept = {}
          local used = 0
          for _, line in ipairs(vim.split(trail, "\n", { plain = true })) do
            if used + #line + 1 > budget then
              break
            end
            used = used + #line + 1
            table.insert(kept, line)
          end
          local dropped = #calls - #kept + 1
          trail = table.concat(kept, "\n")
            .. fmt("\n- ... %d calls omitted: the trail exceeded its share of the output budget", dropped)
        end

        return finish("success", fmt("%s\n\n%s", answer, trail))
      end

      -- Register the child's depth before the chat is built. Chat.new creates
      -- the buffer and loads the tools, and a delegate that delegates again
      -- reads its depth back from this table. The key is the child's buffer,
      -- which does not exist yet, so the parent's own depth is used to derive
      -- the child's and stored under a placeholder that is rebound below.
      local parent_bufnr = self.opts and self.opts._chat_bufnr or 0
      local child_depth = depth + 1

      child = require("codecompanion.interactions.chat").new({
        adapter = resolved,
        settings = build_delegate_settings({ adapter = resolved, level = args.reasoning }),
        -- Inherit the caller's buffer context so the delegate sees the same
        -- editor state the parent was working against
        buffer_context = (self.opts and self.opts.buffer_context)
          or require("codecompanion.utils.context").get(api.nvim_get_current_buf()),
        tools = granted,
        mcp_servers = "none",
        -- The delegate reports through submit_answer, so it is always offered
        -- regardless of what the parent granted it
        forced_tools = { "submit_answer" },
        submitted_answer_key = answer_key,
        -- Created hidden. Opening a window inside the parent's tool execution
        -- is what deadlocked things, so the child is shown on demand instead -
        -- see the ToolApprovalRequested hook below.
        hidden = true,
        -- Every tool call in the delegate is put to the user
        approval_mode = tool_opts.approval_mode or "ask",
        -- A newline in the task would reach the title, and the title is written
        -- as one buffer line
        title = fmt("Delegated task (depth %d): %s", depth + 1, vim.trim(args.task:gsub("%s+", " ")):sub(1, 48)),
        callbacks = {
          on_completed = function(chat_obj, meta)
            local final_message = get_final_message(chat_obj)

            if meta and meta.error then
              -- The work is not lost just because the last turn failed, so the
              -- conclusion is handed over with the failure named beside it
              if final_message then
                return deliver(
                  fmt(
                    "%s\n\n[The agent's last turn failed: %s. The text above is its final message, which was never checked for standing on its own]",
                    final_message,
                    meta.error
                  ),
                  read_tool_calls(chat_obj)
                )
              end
              return finish("error", fmt("The `%s` agent failed: %s", adapter_name, meta.error))
            end

            local answer = read_answer(chat_obj)
            if answer then
              return deliver(answer, read_tool_calls(chat_obj))
            end

            if final_message then
              return deliver(
                fmt("%s\n\n[Taken from the agent's final message: it did not call submit_answer]", final_message),
                read_tool_calls(chat_obj)
              )
            end

            return finish("error", describe_missing_answer(chat_obj))
          end,
          -- Chat:done returns early when the child's status is empty - which is
          -- what a cancelled request leaves behind - so on_completed never runs
          -- and the tool would hang. Settle it here instead.
          on_cancelled = function(chat_obj)
            local answer = read_answer(chat_obj)
            local calls = read_tool_calls(chat_obj)
            if answer then
              return deliver(answer, calls)
            end
            return finish(
              "error",
              fmt(
                "The `%s` agent was cancelled before it answered.%s",
                adapter_name,
                wants_audit and ("\n\n" .. build_audit(calls)) or ""
              )
            )
          end,
        },
      })

      if not child then
        return cb({ status = "error", data = fmt("Couldn't create a chat for the `%s` adapter", adapter_name) })
      end

      -- Now the child's buffer exists, so bind its depth to it. This happens
      -- after Chat.new because the buffer id is allocated inside it. The tool
      -- reads the depth when it executes, which is strictly later, so the
      -- ordering is safe.
      delegation.set(child.bufnr, child_depth, parent_bufnr)

      -- Show the delegate the moment it asks the user for anything. Deferring
      -- keeps the window work out of the orchestrator's call stack.
      --
      -- shared.ui.open splits relative to the current window, so calling it
      -- from the parent's context would displace the parent. Open the child in
      -- its own new tab instead: the parent's window and position are left
      -- exactly as they were, and the child gets the focus it needs for the
      -- approval prompt.
      local shown = false
      local function show()
        if shown then
          return
        end
        shown = true
        vim.schedule(function()
          if settled or not api.nvim_buf_is_valid(child.bufnr) then
            return
          end
          if child.ui:is_visible() then
            if tool_opts.focus ~= false then
              api.nvim_set_current_win(child.ui.winnr)
            end
            return
          end

          local ok, err = pcall(function()
            vim.cmd("tabnew")
            local winnr = api.nvim_get_current_win()
            api.nvim_win_set_buf(winnr, child.bufnr)
            api.nvim_set_option_value("filetype", "codecompanion", { buf = child.bufnr })

            child.ui.winnr = winnr

            -- Hand control to the delegate only when asked. The approval
            -- keymaps live on its buffers, so with focus off the user has to
            -- switch to the tab themselves to answer.
            if tool_opts.focus ~= false then
              api.nvim_set_current_win(winnr)
            end
          end)

          if not ok then
            log:debug("[ask_agent] Couldn't show the delegate: %s", err)
          end
        end)
      end

      -- The orchestrator fires ToolApprovalRequested just before it presents the
      -- choices in the chat buffer, which is the point at which the user must
      -- be able to see and answer them.
      local approval_group = api.nvim_create_augroup("CodeCompanionAskAgentApproval:" .. child.bufnr, { clear = true })
      api.nvim_create_autocmd("User", {
        group = approval_group,
        pattern = "CodeCompanionToolApprovalRequested",
        callback = function(event)
          if event.data and event.data.bufnr == child.bufnr then
            show()
          end
        end,
      })

      -- A hung adapter must not pin the parent chat forever. The timer is
      -- stopped by finish().
      --
      -- The clock measures the model, not the user. When the delegate is
      -- sitting on an approval prompt, the elapsed time is the user's
      -- keypress time, so the deadline is pushed forward rather than spent.
      -- Checking once at fire time would fail a delegate whose prompt had only
      -- just been answered.
      local timeout = (tool_opts.timeout or CONSTANTS.DEFAULT_TIMEOUT) * 1000
      local deadline = vim.uv.now() + timeout
      local function approval_pending()
        if not child or not api.nvim_buf_is_valid(child.bufnr) then
          return false
        end
        for _, line in ipairs(api.nvim_buf_get_lines(child.bufnr, 0, -1, false)) do
          if line:find("Approval Required") then
            return true
          end
        end
        return false
      end
      watchdog = vim.fn.timer_start(timeout, function()
        if settled then
          return
        end
        if approval_pending() then
          -- Re-arm rather than settle: the user still needs to answer
          deadline = vim.uv.now() + timeout
          watchdog = vim.fn.timer_start(timeout, watchdog)
          return
        end
        local remaining = deadline - vim.uv.now()
        if remaining > 0 then
          -- Re-arm for the time still owed, so a delegate that finished its
          -- prompt is not failed early
          watchdog = vim.fn.timer_start(remaining, watchdog)
          return
        end
        return finish(
          "error",
          fmt(
            "The `%s` agent did not respond within %d seconds",
            adapter_name,
            tool_opts.timeout or CONSTANTS.DEFAULT_TIMEOUT
          )
        )
      end)

      child:add_message({
        role = config.constants.USER_ROLE,
        content = build_message(vim.tbl_extend("force", {}, args, { tools = granted })),
      })

      child:submit({ auto_submit = true })
    end,
  },

  output = {
    ---What the user is approving. Kept short: format_summary truncates the
    ---whole detail at 100 characters and escapes markdown, so a long task
    ---would bury the part that matters. The full task stays in `gv`.
    ---@param self CodeCompanion.Tool.AskAgent
    ---@param meta { tools: CodeCompanion.Tools }
    ---@return string
    cmd_string = function(self, meta)
      return cmd_string_label(self)
    end,

    ---Emit the delegate's answer. The runner delivers it through output_cb,
    ---which advances the orchestrator, but the chat only learns of it here.
    ---@param self CodeCompanion.Tool.AskAgent
    ---@param stdout table The data returned from the tool
    ---@param meta { tools: CodeCompanion.Tools, cmd: table }
    success = function(self, stdout, meta)
      local content = vim.trim(vim.iter(stdout or {}):flatten():join("\n"))
      if content == "" then
        return meta.tools.chat:add_tool_output(self, {
          content = "The agent completed but returned no answer",
        })
      end
      return meta.tools.chat:add_tool_output(self, { content = content })
    end,

    ---@param self CodeCompanion.Tool.AskAgent
    ---@param stderr table The error output from the tool
    ---@param meta { tools: CodeCompanion.Tools, cmd: table }
    error = function(self, stderr, meta)
      meta.tools.chat:add_tool_output(self, {
        content = vim.iter(stderr or {}):flatten():join("\n"),
      })
    end,
  },
}
