local fmt = string.format

---@class CodeCompanion.Tool.SubmitAnswer: CodeCompanion.Tools.Tool
return {
  name = "submit_answer",
  kind = "other",

  system_prompt = [[Submit your answer with submit_answer. Call it exactly once, when the work is complete, with the whole answer in the `answer` argument. Only what you submit reaches the caller: anything you write outside the tool is discarded. So do not call it until the answer is finished, and do not write the answer out again in a later message.]],

  schema = {
    type = "function",
    ["function"] = {
      name = "submit_answer",
      description = "Deliver the finished answer to the caller and end the turn.",
      parameters = {
        type = "object",
        properties = {
          answer = {
            type = "string",
            description = "The complete answer. It must stand on its own, with no reference to earlier turns or to work still to do.",
          },
        },
        required = { "answer" },
      },
    },
  },

  cmds = {
    ---@param tools CodeCompanion.Tools
    ---@param args { answer: string }
    ---@param opts { output_cb: fun(msg: { status: "success"|"error", data: string }) }
    ---@return nil
    function(tools, args, opts)
      local answer = vim.trim(tostring((args or {}).answer or ""))

      if answer == "" then
        return opts.output_cb({ status = "error", data = "submit_answer was called with an empty answer" })
      end

      -- The caller reads the answer off the chat. Returning it instead would
      -- send the whole report back to the model, doubling the cost. The key
      -- separates concurrent delegations sharing one chat.
      local answer_key = tools.chat.submitted_answer_key or "default"
      tools.chat.submitted_answers = tools.chat.submitted_answers or {}
      tools.chat.submitted_answers[answer_key] = answer

      opts.output_cb({ status = "success", data = "Answer submitted." })
    end,
  },

  output = {
    ---@param self CodeCompanion.Tool.SubmitAnswer
    ---@return string
    cmd_string = function(self)
      local answer_length = #(self.args and self.args.answer or "")
      return fmt("submit answer (%d characters)", answer_length)
    end,

    ---@param self CodeCompanion.Tool.SubmitAnswer
    ---@param stdout table The data returned from the command
    ---@param meta { tools: CodeCompanion.Tools, cmd: table }
    success = function(self, stdout, meta)
      meta.tools.chat:add_tool_output(self, { content = vim.iter(stdout or {}):flatten():join("\n") })
    end,

    ---@param self CodeCompanion.Tool.SubmitAnswer
    ---@param stderr table The error output from the command
    ---@param meta { tools: CodeCompanion.Tools, cmd: table }
    error = function(self, stderr, meta)
      meta.tools.chat:add_tool_output(self, { content = vim.iter(stderr or {}):flatten():join("\n") })
    end,
  },
}
