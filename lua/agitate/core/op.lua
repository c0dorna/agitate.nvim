local M = {}

local ok, agitate_error = pcall(require, 'agitate.error')
if not ok then
  local message = require('agitate.const.error').import
  vim.notify(message, vim.log.levels.ERROR)
  error(message, 0)
end

local operations = require('agitate.operations')
local scratch = require('agitate.ui.scratch')
local view = require('agitate.ui.operations')

local NAME = 'agitate://operations'
local NAMESPACE = vim.api.nvim_create_namespace('agitate_operations_view')

---How often the view redraws, in milliseconds.
---
---Only the drawing is on a clock. The records need nothing: `finished_at` is
---stored and the remaining time is worked out at render, so a countdown is
---correct whether or not anything redrew it. This exists so it appears to
---count down, and so the sweep moves.
local TICK = 1000

local timer = nil
local frame = 0

---The records the last render drew, by the line they were drawn on.
---
---Actions read the record from here rather than from a fresh `list()`, so a
---redraw landing between the keypress and the action cannot act on a
---different row than the one under the cursor.
local shown = {}

---@return boolean
function M._ticking()
  return timer ~= nil
end

---Stops the redraw.
---
---A timer that outlives its buffer fires for the rest of the session against
---state nobody can see.
local function stop()
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

---Redraws the view in place.
---
---Deliberately not through `ui.scratch.show`: that ends by putting the buffer
---in the current window, which on a one second timer would drag the view back
---under the cursor every time the user moved away from it.
---@param buffer number
function M._redraw(buffer)
  if not vim.api.nvim_buf_is_valid(buffer) then
    return stop()
  end

  local records = operations.list()
  local lines, highlights = view.render(records, operations._now(), frame)

  shown = {}

  for index, record in ipairs(records) do
    -- Line 1 is the header.
    shown[index + 1] = record
  end

  vim.api.nvim_set_option_value('modifiable', true, { buf = buffer })
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.api.nvim_set_option_value('modified', false, { buf = buffer })
  vim.api.nvim_set_option_value('modifiable', false, { buf = buffer })

  vim.api.nvim_buf_clear_namespace(buffer, NAMESPACE, 0, -1)

  for _, highlight in ipairs(highlights) do
    vim.api.nvim_buf_set_extmark(buffer, NAMESPACE, highlight.line - 1, 0, {
      line_hl_group = highlight.group,
    })
  end
end

---Forgets the finished records and redraws.
---@param buffer number|nil
function M._clear_done(buffer)
  operations.clear_done()

  if buffer then
    M._redraw(buffer)
  end
end

---@return table|nil
local function under_cursor()
  return shown[vim.api.nvim_win_get_cursor(0)[1]]
end

---Opens what an operation has written.
---@param record table
local function show_output(record)
  if #record.output == 0 then
    return vim.notify(record.kind == 'http' and 'Nothing yet. A request reports its body when it completes.' or 'Nothing written yet.', vim.log.levels.INFO)
  end

  scratch.show(NAME .. '/' .. record.id .. '/output', 'text', record.output)
end

---Opens the thing an operation concerns.
---@param record table
local function open_target(record)
  if not record.target then
    return vim.notify('That one has nothing to open.', vim.log.levels.WARN)
  end

  vim.ui.open(record.target)
end

---List what Agitate has in flight, and what it finished recently
function M.List()
  view.highlights()

  local buffer = scratch.show(NAME, 'agitate-operations', { 'Agitate operations' })

  M._redraw(buffer)

  local keymaps = {
    ['<CR>'] = show_output,
    ['x'] = function(record)
      operations.cancel(record.id)
      M._redraw(buffer)
    end,
    ['r'] = function(record)
      local reason = view.retry_reason(record)

      if reason then
        return vim.notify(reason, vim.log.levels.WARN)
      end

      agitate_error.throw('core.op.List -- Error: retrying is not wired up yet.')
    end,
    ['o'] = open_target,
    ['C'] = function()
      M._clear_done(buffer)
    end,
  }

  for key, action in pairs(keymaps) do
    vim.keymap.set('n', key, function()
      local record = under_cursor()

      if record then
        action(record)
      end
    end, { buffer = buffer, nowait = true, silent = true })
  end

  vim.api.nvim_buf_set_extmark(buffer, NAMESPACE, 0, 0, {
    virt_lines = {
      { { '', 'Comment' } },
      { { '<CR> output   x cancel   r retry   o open target   C clear done   q quit', 'Comment' } },
    },
    virt_lines_above = true,
  })

  stop()

  timer = vim.uv.new_timer()
  timer:start(
    TICK,
    TICK,
    vim.schedule_wrap(function()
      frame = frame + 1
      M._redraw(buffer)
    end)
  )

  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buffer,
    once = true,
    callback = stop,
  })
end

return M
