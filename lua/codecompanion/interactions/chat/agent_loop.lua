local M = {}

---The steps taken after an LLM's response is in the chat buffer
---@param chat CodeCompanion.Chat
---@param opts? { tool_calls?: table, error?: string }
---@return nil
function M.after_response(chat, opts)
  opts = opts or {}

  if opts.tool_calls then
    return chat.tools:execute(chat, opts.tool_calls)
  end

  chat:checkpoint()

  if chat._btw then
    return chat:submit({ auto_submit = true })
  end

  if require("codecompanion.interactions.chat.context_management").apply(chat) then
    return
  end

  chat:finish({ error = opts.error })
end

---Send the tools' output back to the LLM
---@param tools CodeCompanion.Tools
---@return nil
function M.after_tools(tools)
  vim.schedule(function()
    -- A delegated agent that has called submit_answer has already answered, so
    -- there is nothing left to send back. Going to the model would ask it to
    -- repeat the report, and finishing here is what tells ask_agent to collect it.
    if tools.chat.submitted_answers and next(tools.chat.submitted_answers) then
      return tools.chat:finish()
    end

    tools.chat:submit({
      auto_submit = true,
      callback = function()
        tools:reset({ auto_submit = true })
      end,
    })
  end)
end

return M
