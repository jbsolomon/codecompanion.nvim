-- Diagnostics for the intermittent `Invalid buffer id` defect. See DEFECT-report-invalid-buffer-id.md
local api = vim.api
local config = require("codecompanion.config")
local log = require("codecompanion.utils.log")

local AUGROUP = "codecompanion.buffer_trace"

---Spawns and wipes of interest, keyed by buffer number. Buffer numbers are reused, so each entry is
---replaced by the next event for that id, which is why it never needs pruning.
---@type table<integer, { kind: string, at: string, traceback: string }>
local traces = {}

---@class CodeCompanion.BufferTrace
local M = {}

local function tracing_enabled()
  return config.opts.trace_buffers == true
end

local function record(bufnr, kind)
  traces[bufnr] = { kind = kind, at = os.date("%H:%M:%S"), traceback = debug.traceback("", 3) }
end

---Capture what wiped or spawned a buffer. The wipe traceback is empty when Neovim reclaims the buffer
---itself (bufhidden, a closed float): no Lua caller is on the stack, and that absence is the diagnosis.
function M.setup()
  local group = api.nvim_create_augroup(AUGROUP, { clear = true })

  api.nvim_create_autocmd({ "BufWipeout", "BufAdd", "BufNewFile" }, {
    group = group,
    desc = "Record what spawned and wiped each buffer, to diagnose invalid buffer ids",
    callback = function(args)
      if tracing_enabled() then
        record(args.buf, args.event == "BufWipeout" and "wiped" or "spawned")
      end
    end,
  })
end

---A one-line identity for a buffer, read defensively because the buffer may already be gone
---@param bufnr number
---@return string
local function describe(bufnr)
  local ok, name = pcall(api.nvim_buf_get_name, bufnr)
  if not ok or name == nil or name == "" then
    name = "<unnamed>"
  end
  local filetype = select(2, pcall(api.nvim_get_option_value, "filetype", { buf = bufnr })) or "?"
  return ("%s [%s]"):format(name, filetype)
end

---Log why a captured buffer id is dead, attaching the failure site and any recorded spawn/wipe trace
---@param operation string The write-back the caller was performing
---@param bufnr number The buffer id that could not be used
---@param err string The error Neovim raised
---@return nil
function M.report(operation, bufnr, err)
  local lines = {
    ("`%s` could not use buffer %d: %s"):format(operation, bufnr, err),
    "  at failure: " .. describe(bufnr),
    "  failure traceback:" .. debug.traceback("", 2),
  }

  local entry = traces[bufnr]
  if entry then
    table.insert(lines, ("  buffer %s at %s"):format(entry.kind, entry.at))
    table.insert(lines, "  " .. entry.kind .. " traceback:" .. entry.traceback)
  elseif not tracing_enabled() then
    table.insert(lines, "  no spawn or wipe recorded; enable opts.trace_buffers to capture them")
  end

  log:error("%s", table.concat(lines, "\n"))
end

---Run a buffer operation against a captured id. On failure, report the dead buffer then re-raise so the
---caller's handling is unchanged. This records what happened the next time the defect fires; it does
---not prevent the failure.
---@param opts { operation: string, bufnr: number, run: fun(): any }
---@return any
function M.guard(opts)
  local ok, result = pcall(opts.run)
  if not ok then
    M.report(opts.operation, opts.bufnr, tostring(result))
    error(result, 0)
  end
  return result
end

return M
