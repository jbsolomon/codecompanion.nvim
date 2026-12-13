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
                return { status = "success", output = { role = "assistant", content = "Delegate answer" } }
              end,
            },
            tools = {
              format_tool_calls = function(self, tools)
                return tools
              end,
              output_response = function(self, tool_call, output)
                return {
                  role = "tool",
                  tools = { call_id = tool_call.id },
                  content = output,
                  opts = { visible = false },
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
                  opts.on_chunk("Delegate answer")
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

        local real_new = chat_module.new
        chat_module.new = function(opts)
          local instance = real_new(opts)
          if instance and opts and opts.title and opts.title:find("Delegated task") then
            local real_done = instance.done
            instance.done = function(self, ...)
              if not _G.injected and _G.inject_calls then
                _G.injected = true
                _G.inject_calls(self)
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

T["the tool schema requires a task"] = function()
  local schema = child.lua_get([[
    require("codecompanion.interactions.chat.tools.builtin.ask_agent").schema["function"]
  ]])

  h.eq("ask_agent", schema.name)
  h.expect_tbl_contains("task", schema.parameters.required)
  h.expect_truthy(schema.parameters.properties.adapter)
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
