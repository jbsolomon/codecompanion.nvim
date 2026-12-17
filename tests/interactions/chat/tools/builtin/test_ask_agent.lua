local h = require("tests.helpers")
local new_set = MiniTest.new_set

local child = MiniTest.new_child_neovim()
local T = new_set({
  hooks = {
    pre_case = function()
      h.child_start(child)
      child.lua([[
        h = require('tests.helpers')
        chat, tools = h.setup_chat_buffer()

        _G.original_http = package.loaded["codecompanion.http"]
        _G.original_adapters = package.loaded["codecompanion.adapters"]

        -- Build the delegate's adapter through the real factory, so it carries
        -- map_roles, format_response and the rest of the HTTP adapter surface.
        -- A hand-rolled table is missing methods the chat calls on submit.
        local Adapter = require("codecompanion.adapters.http")
        local delegate_adapter = Adapter.new({
          name = "test_adapter",
          type = "http",
          roles = { llm = "assistant", user = "user" },
          opts = { stream = true },
          features = { text = true },
          schema = { model = { default = "test-model" } },
          handlers = {
            response = {
              parse_chat = function(self, args)
                local raw = type(args.data) == "table" and args.data.body or args.data
                return {
                  status = "success",
                  output = { role = "assistant", content = _G.streamed_text or "Delegate answer" },
                }
              end,
            },
            tools = {
              format_tool_calls = function(self, tools)
                return tools
              end,
              -- Visible, as a real adapter's tool output is in `chat.messages`.
              -- The buffer hides it through opts; ask_agent reads the message
              -- table, and an invisible one would leave it unable to see that
              -- the delegate had already made a tool call.
              output_response = function(self, tool_call, output)
                return {
                  role = "tool",
                  tools = { call_id = tool_call.id },
                  content = output,
                }
              end,
            },
          },
        })

        -- One tool call in the delegate's history, so the audit trail has
        -- something to render
        local function with_tool_call(chat_obj)
          table.insert(chat_obj.messages, {
            role = "assistant",
            tools = {
              calls = {
                {
                  id = "call_1",
                  ["function"] = {
                    name = "read_file",
                    arguments = '{"filepath": "/tmp/secret.txt"}',
                  },
                },
              },
            },
          })
        end
        _G.with_tool_call = with_tool_call

        package.loaded["codecompanion.adapters"] = {
          resolved = function(adapter)
            return type(adapter) == "table" and adapter.name ~= nil or false
          end,
          make_safe = function(adapter)
            return adapter
          end,
          get_handler = function(adapter, name)
            return Adapter.get_handler(delegate_adapter, name)
          end,
          call_handler = function(adapter, name, args)
            return Adapter.call_handler(delegate_adapter, name, args)
          end,
          resolve = function()
            return delegate_adapter
          end,
        }

        -- The chat calls get_client(adapter).new{...}:send(payload, opts)
        package.loaded["codecompanion.http"] = {
          new = function()
            return {
              send = function(_, payload, opts)
                vim.schedule(function()
                  opts.on_chunk(_G.streamed_text or "Delegate answer")
                  opts.on_done(nil)
                end)
                return { id = "mock", cancel = function() end, status = function() return "success" end }
              end,
            }
          end,
        }

        -- The chat module caches its HTTP client in a file-local upvalue on
        -- first use, so swapping package.loaded alone leaves the delegate
        -- talking to the real client. Reload the module to reset that cache.
        package.loaded["codecompanion.interactions.chat"] = nil
        local chat_module = require("codecompanion.interactions.chat")

        local config = require("codecompanion.config")
        config.interactions.chat.tools.ask_agent = {
          path = "interactions.chat.tools.builtin.ask_agent",
          opts = { adapter = "test_adapter", require_approval_before = false },
        }
        config.adapters.test_adapter = {}
        _G.Chat = chat_module

        -- Give the finished delegate a tool call, so the audit trail has
        -- something to render. The mock finishes in one turn, so the call has
        -- to be injected before on_completed reads the history.
        _G.inject_calls = nil
        _G.injected = false

        -- The delegate answers through submit_answer, exactly as a real one
        -- does. The answer is stored on the chat under the key ask_agent gave it.
        _G.answer_delegate = function(chat_obj)
          local tool = require("codecompanion.interactions.chat.tools.builtin.submit_answer")
          local tools = require("codecompanion.interactions.chat.tools").new({ bufnr = chat_obj.bufnr })
          tools.chat = chat_obj
          tool.cmds[1](tools, { answer = "Delegate answer" }, { output_cb = function() end })
        end

        local real_new = chat_module.new
        chat_module.new = function(opts)
          if opts and opts.title and opts.title:find("Delegated task") then
            _G.delegate_settings = opts.settings
          end
          local instance = real_new(opts)
          if instance and opts and opts.title and opts.title:find("Delegated task") then
            local real_done = instance.done
            instance.done = function(self, ...)
              -- Keyed by chat, because a case may run two delegations at once
              if not self.injected then
                self.injected = true
                if _G.inject_calls then
                  _G.inject_calls(self)
                end
                if _G.answer_delegate then
                  _G.answer_delegate(self)
                end
              end
              return real_done(self, ...)
            end
          end
          return instance
        end
      ]])
    end,
    post_case = function()
      child.lua([[
        package.loaded["codecompanion.http"] = _G.original_http
        package.loaded["codecompanion.adapters"] = _G.original_adapters
        h.teardown_chat_buffer()
      ]])
    end,
    post_once = child.stop,
  },
})

T["returns the delegate's answer to the parent, with no audit trail"] = function()
  child.lua([[
    _G.result = nil
    _G.inject_calls = function(chat_obj) _G.with_tool_call(chat_obj) end
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  local result = child.lua_get("_G.result")
  h.expect_truthy(result)
  h.eq("success", result.status)
  h.expect_contains("Delegate answer", result.data)
  -- The delegate made a call, but without `audit` the parent must not see it
  h.expect_not_contains("read_file", result.data)
  h.expect_not_contains("/tmp/secret.txt", result.data)
end

T["returns the audit trail after the answer when audit is requested"] = function()
  child.lua([[
    _G.result = nil
    _G.inject_calls = function(chat_obj) _G.with_tool_call(chat_obj) end
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo", audit = true },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  local result = child.lua_get("_G.result")
  h.expect_truthy(result)
  h.eq("success", result.status)
  h.expect_contains("Delegate answer", result.data)
  h.expect_contains("read_file", result.data)
  h.expect_contains("/tmp/secret.txt", result.data)

  -- The answer comes first; the trail follows it
  local answer_at = result.data:find("Delegate answer", 1, true)
  local audit_at = result.data:find("Audit trail", 1, true)
  h.expect_truthy(answer_at)
  h.expect_truthy(audit_at)
  h.is_true(audit_at > answer_at)
end

T["the audit trail DOES NOT repeat the answer the delegate submitted"] = function()
  -- submit_answer's argument is the whole answer, and the answer is already at
  -- the front of the payload. Recorded in the trail as well, it is sent twice
  -- and eats half the 25K output budget before any of the real trail is read.
  child.lua([[
    _G.result = nil
    _G.answer = "SENTINEL " .. string.rep("x", 3000)
    _G.inject_calls = function(chat_obj)
      table.insert(chat_obj.messages, {
        role = "assistant",
        tools = {
          calls = {
            {
              id = "call_1",
              ["function"] = {
                name = "read_file",
                arguments = '{"filepath": "/tmp/secret.txt"}',
              },
            },
            {
              id = "call_2",
              ["function"] = {
                name = "submit_answer",
                arguments = vim.json.encode({ answer = _G.answer }),
              },
            },
          },
        },
      })
    end
    _G.answer_delegate = function(chat_obj)
      local tool = require("codecompanion.interactions.chat.tools.builtin.submit_answer")
      local tools = require("codecompanion.interactions.chat.tools").new({ bufnr = chat_obj.bufnr })
      tools.chat = chat_obj
      tool.cmds[1](tools, { answer = _G.answer }, { output_cb = function() end })
    end
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo", audit = true },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  local result = child.lua_get("_G.result")
  h.expect_truthy(result)
  h.eq("success", result.status)

  local sentinels = 0
  for _ in result.data:gmatch("SENTINEL") do
    sentinels = sentinels + 1
  end
  h.eq(1, sentinels)

  -- The other call is still audited, and the header counts the calls that were
  -- actually rendered rather than the calls that were made
  h.expect_contains("- read_file", result.data)
  h.expect_contains("Audit trail of the agent's 1 calls", result.data)
end

T["the approval label says audit was requested"] = function()
  local label = child.lua_get([[
    require("codecompanion.interactions.chat.tools.builtin.ask_agent").output.cmd_string({
      args = { task = "Summarise the repo", audit = true, adapter = "test_adapter" },
      opts = {},
    })
  ]])

  h.expect_contains("audit requested", label)
  h.expect_contains("test_adapter", label)
end

T["the approval label is unchanged when audit is not requested"] = function()
  local label = child.lua_get([[
    require("codecompanion.interactions.chat.tools.builtin.ask_agent").output.cmd_string({
      args = { task = "Summarise the repo", adapter = "test_adapter" },
      opts = {},
    })
  ]])

  h.expect_not_contains("audit", label)
  h.expect_contains("test_adapter", label)
end

T["allow_audit = false suppresses the audit trail"] = function()
  child.lua([[
    _G.result = nil
    _G.inject_calls = function(chat_obj) _G.with_tool_call(chat_obj) end
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter", allow_audit = false } },
      { task = "Summarise the repo", audit = true },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  local result = child.lua_get("_G.result")
  h.expect_truthy(result)
  h.eq("success", result.status)
  h.expect_contains("Delegate answer", result.data)
  h.expect_not_contains("read_file", result.data)
end

T["DOES NOT take a progress note that came BEFORE the last tool call"] = function()
  -- The bug this pins down: reading the delegate's history instead of its
  -- submitted answer meant a delegate stopped mid-work reported its last
  -- progress note as though it were the finished report. A note written before
  -- a tool call is work in progress, so the fallback must skip it.
  child.lua([[
    _G.result = nil
    _G.streamed_text = ""
    _G.inject_calls = function(chat_obj)
      table.insert(chat_obj.messages, {
        role = "assistant",
        content = "Checking whether any expert kernel covers that.",
      })
      _G.with_tool_call(chat_obj)
    end
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  local result = child.lua_get("_G.result")
  h.expect_truthy(result)
  h.eq("error", result.status)
  h.expect_not_contains("Checking whether any expert kernel covers that.", result.data)
  h.expect_contains("returned no output", result.data)
end

T["takes the final message of a delegate that never submitted"] = function()
  -- A delegate that did the work and stopped without calling submit_answer
  -- still has its conclusion in the history. Losing it costs the whole run.
  child.lua([[
    _G.result = nil
    _G.streamed_text = "Every expert kernel is type 30. None covers BF16."
    _G.inject_calls = function(chat_obj) _G.with_tool_call(chat_obj) end
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  local result = child.lua_get("_G.result")
  h.expect_truthy(result)
  h.eq("success", result.status)
  h.expect_contains("Every expert kernel is type 30.", result.data)
  h.expect_contains("it did not call submit_answer", result.data)
end

T["keys each delegate's answer by its label, so one cannot take another's"] = function()
  -- Two delegations running at once must each get their own answer back. A
  -- single shared answer slot would hand both of them the same text.
  child.lua([[
    _G.results = {}
    _G.injected = false
    _G.inject_calls = function() end
    _G.answer_delegate = function(chat_obj)
      local tool = require("codecompanion.interactions.chat.tools.builtin.submit_answer")
      local tools = require("codecompanion.interactions.chat.tools").new({ bufnr = chat_obj.bufnr })
      tools.chat = chat_obj
      tool.cmds[1](tools, { answer = "Answer for " .. chat_obj.submitted_answer_key }, {
        output_cb = function() end,
      })
    end

    local ask_agent = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    for _, label in ipairs({ "kernel-survey", "build-log" }) do
      ask_agent.cmds[1](
        { opts = { adapter = "test_adapter" } },
        { task = "do it", label = label },
        { output_cb = function(msg) table.insert(_G.results, msg) end }
      )
    end
    vim.wait(3000, function() return #_G.results == 2 end, 20)
  ]])

  local results = child.lua_get("_G.results")
  h.eq(2, #results)

  local answer_for_kernel, answer_for_build_log
  for _, result in ipairs(results) do
    if result.data:find("kernel%-survey", 1, false) then
      answer_for_kernel = result.data
    elseif result.data:find("build%-log", 1, false) then
      answer_for_build_log = result.data
    end
  end

  h.expect_truthy(answer_for_kernel)
  h.expect_truthy(answer_for_build_log)
  h.expect_contains("Answer for kernel-survey", answer_for_kernel)
  h.expect_not_contains("build-log", answer_for_kernel)
end

T["keys each delegate's answer by its tool call when no label is given"] = function()
  -- The label is for a reader. Without one, the call id is the only thing that
  -- separates two answers, so two unlabelled delegations must not collide.
  child.lua([[
    _G.results = {}
    _G.injected = false
    _G.inject_calls = function() end
    _G.answer_delegate = function(chat_obj)
      local tool = require("codecompanion.interactions.chat.tools.builtin.submit_answer")
      local tools = require("codecompanion.interactions.chat.tools").new({ bufnr = chat_obj.bufnr })
      tools.chat = chat_obj
      tool.cmds[1](tools, { answer = "Answer from " .. chat_obj.submitted_answer_key }, {
        output_cb = function() end,
      })
    end

    local ask_agent = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    local function make_call(id)
      return {
        ["function"] = { name = "ask_agent", arguments = '{"task": "do it"}' },
        id = id,
        type = "function",
      }
    end

    for _, id in ipairs({ "call-one", "call-two" }) do
      local tool = { opts = { adapter = "test_adapter" }, function_call = make_call(id) }
      ask_agent.cmds[1](tool, { task = "do it" }, {
        output_cb = function(msg) table.insert(_G.results, msg) end,
      })
    end
    vim.wait(3000, function() return #_G.results == 2 end, 20)
  ]])

  local results = child.lua_get("_G.results")
  h.eq(2, #results)

  local first_key, second_key
  for _, result in ipairs(results) do
    local key = result.data:match("Answer from ([^\n]+)$")
    if key == "call-one" then
      first_key = key
    elseif key == "call-two" then
      second_key = key
    end
  end

  h.expect_truthy(first_key)
  h.expect_truthy(second_key)
end

T["reports an error when no task is given"] = function()
  child.lua([[
    _G.err = nil
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1]({ opts = { adapter = "test_adapter" } }, { task = "" }, {
      output_cb = function(msg) _G.err = msg end,
    })
  ]])

  local err = child.lua_get("_G.err")
  h.expect_truthy(err)
  h.eq("error", err.status)
  h.expect_contains("No task", err.data)
end

T["reports an error when the adapter can't be resolved"] = function()
  child.lua([[
    _G.err = nil
    package.loaded["codecompanion.adapters"] = {
      resolve = function() error("nope") end,
    }
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1]({ opts = {} }, { task = "do it", adapter = "missing" }, {
      output_cb = function(msg) _G.err = msg end,
    })
  ]])

  local err = child.lua_get("_G.err")
  h.expect_truthy(err)
  h.eq("error", err.status)
  h.expect_contains("Couldn't resolve the agent", err.data)
end

T["rejects an agent outside the configured list"] = function()
  child.lua([[
    _G.err = nil
    package.loaded["codecompanion.adapters"] = {
      resolve = function(name) return { name = name, type = "http" } end,
    }
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { agents = { "allowed-agent" } } },
      { task = "do it", adapter = "outsider" },
      { output_cb = function(msg) _G.err = msg end }
    )
  ]])

  local err = child.lua_get("_G.err")
  h.expect_truthy(err)
  h.eq("error", err.status)
  h.expect_contains("not an available agent", err.data)
  h.expect_contains("allowed-agent", err.data)
end

T["stops at the delegation depth limit"] = function()
  child.lua([[
    _G.err = nil
    package.loaded["codecompanion.adapters"] = {
      resolve = function(name) return { name = name, type = "http" } end,
    }
    -- Depth is keyed by chat buffer in the delegation table, not carried in
    -- opts, because opts is rebuilt from the shared config at execution time
    local delegation = require("codecompanion.interactions.chat.delegation")
    delegation.set(4242, 3, 1)
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter", _chat_bufnr = 4242 } },
      { task = "do it" },
      { output_cb = function(msg) _G.err = msg end }
    )
    delegation.clear(4242)
  ]])

  local err = child.lua_get("_G.err")
  h.expect_truthy(err)
  h.eq("error", err.status)
  h.expect_contains("depth limit", err.data)
end

T["reads the delegation depth from the chat, not from opts"] = function()
  -- A stale `_delegation_depth` in opts must not be honoured: it is the value
  -- the old config-mutation mechanism left behind, and reading it would let a
  -- chain exceed MAX_DEPTH. Uses the pre_case adapter, which carries the
  -- schema Chat.new requires.
  child.lua([[
    _G.err = nil
    _G.status = nil
    local delegation = require("codecompanion.interactions.chat.delegation")
    delegation.set(4343, 0, 1)
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter", _chat_bufnr = 4343, _delegation_depth = 3 } },
      { task = "do it" },
      { output_cb = function(msg) _G.err = msg end }
    )
    vim.wait(3000, function() return _G.err ~= nil end, 20)
    _G.status = _G.err and _G.err.status
    delegation.clear(4343)
  ]])

  h.eq("success", child.lua_get("_G.status"))
end

T["writes the answer into the chat when run through the orchestrator"] = function()
  -- This is the path that was broken: output.success must emit the answer,
  -- because output_cb only advances the orchestrator and never touches the chat
  --
  -- The tools object is rebuilt against the chat's own buffer. tests.helpers
  -- hardcodes Tools.new({ bufnr = 1 }) while the chat gets buffer 2, and
  -- Approvals keys its state by buffer, so the real config's
  -- require_approval_before made setup_next_tool stop at the approval gate and
  -- the tool never ran at all.
  child.lua([[
    local tool_call = {
      ["function"] = {
        name = "ask_agent",
        arguments = '{"task": "Summarise the repo"}',
      },
      id = "test_call_id",
      type = "function",
    }
    tools = require("codecompanion.interactions.chat.tools").new({ bufnr = chat.bufnr })
    tools:refresh({ adapter = chat.adapter })

    tools:execute(chat, { tool_call })

    -- Poll for the tool message itself. ToolFinished is not a usable signal:
    -- it is fired by finalize_tool, and ChatToolOutput fires before the buffer
    -- write is observable, so neither marks the point the chat is done.
    _G.waited = vim.wait(5000, function()
      for _, msg in ipairs(chat.messages) do
        if msg.role == "tool" and (msg.content or ""):find("Delegate answer") then
          return true
        end
      end
      return false
    end, 20)
  ]])

  h.expect_truthy(child.lua_get("_G.waited"))

  local messages = child.lua_get("chat.messages")
  local tool_message = vim.tbl_filter(function(msg)
    return msg.role == "tool"
  end, messages)[1]

  h.expect_truthy(tool_message)
  h.expect_contains("Delegate answer", tool_message.content)
end

T["the agent loop stops a delegate that HAS submitted its answer"] = function()
  child.lua([[
    _G.answer_delegate(chat)

    local agent_loop = require("codecompanion.interactions.chat.agent_loop")
    _G.finished = false
    _G.sent_back = false
    local real_finish, real_submit = chat.finish, chat.submit
    chat.finish = function(self)
      _G.finished = true
    end
    chat.submit = function(self)
      _G.sent_back = true
    end

    agent_loop.after_tools({ chat = chat })
    vim.wait(500, function() return _G.finished or _G.sent_back end, 20)
    chat.finish, chat.submit = real_finish, real_submit
  ]])

  h.is_true(child.lua_get("_G.finished"))
  h.is_false(child.lua_get("_G.sent_back"))
end

T["the agent loop sends the output back to a delegate that has NOT submitted"] = function()
  child.lua([[
    local agent_loop = require("codecompanion.interactions.chat.agent_loop")
    _G.finished = false
    _G.sent_back = false
    local real_finish, real_submit = chat.finish, chat.submit
    chat.finish = function(self)
      _G.finished = true
    end
    chat.submit = function(self)
      _G.sent_back = true
    end

    agent_loop.after_tools({ chat = chat })
    vim.wait(500, function() return _G.finished or _G.sent_back end, 20)
    chat.finish, chat.submit = real_finish, real_submit
  ]])

  h.is_true(child.lua_get("_G.sent_back"))
  h.is_false(child.lua_get("_G.finished"))
end

T["the tool schema requires a task"] = function()
  local schema = child.lua_get([[
    require("codecompanion.interactions.chat.tools.builtin.ask_agent").schema["function"]
  ]])

  h.eq("ask_agent", schema.name)
  h.expect_tbl_contains("task", schema.parameters.required)
  h.expect_truthy(schema.parameters.properties.adapter)
end

T["passes a reasoning level the delegate's agent supports"] = function()
  child.lua([[
    local Adapter = require("codecompanion.adapters.http")
    package.loaded["codecompanion.adapters"].resolve = function()
      return Adapter.new({
        name = "test_adapter",
        type = "http",
        roles = { llm = "assistant", user = "user" },
        schema = {
          model = { default = "test-model" },
          ["reasoning.effort"] = { mapping = "parameters", choices = { "medium", "high" } },
        },
      })
    end

    _G.result = nil
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo", reasoning = "high" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  h.eq({ ["reasoning.effort"] = "high" }, child.lua_get("_G.delegate_settings"))
end

T["DOES NOT pass a reasoning level the delegate's agent does NOT support"] = function()
  -- "low" is absent from the test adapter's choices. Sending it would put a
  -- value the endpoint rejects in the request, so the delegate keeps its own
  -- default instead.
  child.lua([[
    _G.result = nil
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo", reasoning = "low" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  h.eq({}, child.lua_get("_G.delegate_settings"))
end

T["DOES NOT pass a reasoning level to an agent with no effort setting"] = function()
  child.lua([[
    local Adapter = require("codecompanion.adapters.http")
    package.loaded["codecompanion.adapters"].resolve = function()
      return Adapter.new({
        name = "test_adapter",
        type = "http",
        roles = { llm = "assistant", user = "user" },
        schema = { model = { default = "test-model" } },
      })
    end

    _G.result = nil
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "Summarise the repo", reasoning = "high" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  h.eq({}, child.lua_get("_G.delegate_settings"))
end

T["writes the reasoning level as the agent's own schema key and value"] = function()
  child.lua([[
    local Adapter = require("codecompanion.adapters.http")
    package.loaded["codecompanion.adapters"].resolve = function()
      return Adapter.new({
        name = "gemini",
        type = "http",
        roles = { llm = "assistant", user = "user" },
        schema = {
          model = { default = "test-model" },
          thinking_level = { mapping = "body.generation_config", choices = { "none", "low", "medium", "high" } },
        },
      })
    end

    _G.result = nil
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "gemini" } },
      { task = "Summarise the repo", reasoning = "low" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  h.eq({ thinking_level = "low" }, child.lua_get("_G.delegate_settings"))
end

T["DOES NOT send the canonical level where the agent spells it differently"] = function()
  child.lua([[
    local Adapter = require("codecompanion.adapters.http")
    package.loaded["codecompanion.adapters"].resolve = function()
      return Adapter.new({
        name = "openai_legacy",
        type = "http",
        roles = { llm = "assistant", user = "user" },
        schema = {
          model = { default = "test-model" },
          reasoning_effort = { mapping = "parameters", choices = { "minimal", "low", "medium", "high" } },
        },
      })
    end

    _G.result = nil
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "openai_legacy" } },
      { task = "Summarise the repo", reasoning = "off" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  h.eq({ reasoning_effort = "minimal" }, child.lua_get("_G.delegate_settings"))
end

T["turns thinking off on the key that carries it, for an agent whose effort key does not"] = function()
  child.lua([[
    local Adapter = require("codecompanion.adapters.http")
    package.loaded["codecompanion.adapters"].resolve = function()
      return Adapter.new({
        name = "deepseek",
        type = "http",
        roles = { llm = "assistant", user = "user" },
        schema = {
          model = { default = "test-model" },
          reasoning_effort = { mapping = "parameters", choices = { "high", "max" } },
          ["thinking.type"] = { mapping = "parameters", choices = { "enabled", "disabled" } },
        },
      })
    end

    _G.result = nil
    _G.answer_delegate = nil
    _G.injected = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "deepseek" } },
      { task = "Summarise the repo", reasoning = "off" },
      { output_cb = function(msg) _G.result = msg end }
    )
    vim.wait(2000, function() return _G.result ~= nil end, 20)
  ]])

  h.eq({ ["thinking.type"] = "disabled" }, child.lua_get("_G.delegate_settings"))
end

T["the parent's ask_agent config is restored after delegation"] = function()
  child.lua([[
    local config = require("codecompanion.config")
    local before = config.interactions.chat.tools.ask_agent

    _G.done = false
    local tool = require("codecompanion.interactions.chat.tools.builtin.ask_agent")
    tool.cmds[1](
      { opts = { adapter = "test_adapter" } },
      { task = "do it" },
      { output_cb = function() _G.done = true end }
    )

    vim.wait(2000, function() return _G.done end, 20)
    _G.restored = config.interactions.chat.tools.ask_agent == before
  ]])

  h.expect_truthy(child.lua_get("_G.restored"))
end

return T
