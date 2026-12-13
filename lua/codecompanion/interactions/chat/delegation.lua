---Carry per-chat state into tools that need to know which delegation they are
---part of.
---
---`ask_agent` puts its depth in the tool's `opts`, but `opts` is built from
---`config.interactions.chat.tools[name].opts` when the tool is *executed*, not
---when it is registered. A delegate's chat is created and submitted while the
---parent's tool is still running, so any config mutation the parent makes is
---over before the child resolves the tool. Writing depth into the shared config
---table therefore never reached the child at all.
---
---This module holds the replacement: a small table keyed by chat buffer. The
---parent registers the child's depth here at creation time, and the tool reads
---it back when it runs. Nothing is mutated in the shared config, so concurrent
---delegations cannot overwrite each other.

local M = {}

---@type table<integer, { depth: number, parent: integer|nil }>
local state = {}

---Record the delegation depth a chat's tools should report
---@param bufnr number The delegate's chat buffer
---@param depth number The depth to attribute to that chat
---@param parent number|nil The parent chat's buffer, for diagnostics
---@return nil
function M.set(bufnr, depth, parent)
  state[bufnr] = { depth = depth, parent = parent }
end

---The depth attributed to a chat buffer, or 0 for a top-level chat
---@param bufnr number
---@return number
function M.depth(bufnr)
  local entry = state[bufnr]
  return entry and entry.depth or 0
end

---Drop a chat's entry. Call when the chat's buffer is torn down.
---@param bufnr number
---@return nil
function M.clear(bufnr)
  state[bufnr] = nil
end

---Snapshot for tests and diagnostics
---@return table<integer, { depth: number, parent: integer|nil }>
function M.all()
  return state
end

return M
