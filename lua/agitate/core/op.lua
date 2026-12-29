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

---The legend lives in a namespace of its own.
---
---`_redraw` clears the row highlights on every tick, and a legend sharing
---that namespace went with them: the keys vanished a second after the view
---opened.
local LEGEND = vim.api.nvim_create_namespace('agitate_operations_legend')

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

  -- Which record the cursor is on, not which line. Work finishing or starting
  -- reorders the rows under the cursor, and `x` on a row that moved would
  -- cancel whatever took its place.
  local focused = vim.api.nvim_win_get_buf(0) == buffer and shown[vim.api.nvim_win_get_cursor(0)[1]] or nil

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

  if focused then
    for line, record in pairs(shown) do
      if record.id == focused.id then
        vim.api.nvim_win_set_cursor(0, { line, 0 })

        return
      end
    end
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

---The record on the cursor's line, if the cursor is on one.
---@return table|nil
function M._under_cursor()
  return shown[vim.api.nvim_win_get_cursor(0)[1]]
end

---Opens what an operation has written.
---@param record table
---@param view_buffer number The list to come back to
local function show_output(record, view_buffer)
  if #record.output == 0 then
    return vim.notify(record.kind == 'http' and 'Nothing yet. A request reports its body when it completes.' or 'Nothing written yet.', vim.log.levels.INFO)
  end

  local output = scratch.show(NAME .. '/' .. record.id .. '/output', 'text', record.output)

  -- `q` goes back to the list rather than to whatever Neovim would pick. The
  -- view is an unlisted scratch buffer, which is never chosen as a
  -- replacement, so closing the output would otherwise leave an empty window
  -- in front of a list that is still there.
  vim.keymap.set('n', 'q', function()
    if vim.api.nvim_buf_is_valid(view_buffer) then
      vim.api.nvim_win_set_buf(0, view_buffer)
    end

    -- Switching away has already wiped it, since an output view is wiped when
    -- it leaves its window. This is for the case where there was no list left
    -- to go back to.
    if vim.api.nvim_buf_is_valid(output) then
      vim.api.nvim_buf_delete(output, { force = true })
    end
  end, { buffer = output, nowait = true, silent = true })
end

---Opens the thing an operation concerns.
---@param record table
local function open_target(record)
  if not record.target then
    return vim.notify('That one has nothing to open.', vim.log.levels.WARN)
  end

  -- Reported rather than dropped. With no opener configured `vim.ui.open`
  -- fails quietly, and a key that does nothing reads as a broken plugin.
  local opened, reason = vim.ui.open(record.target)

  if not opened then
    agitate_error.throw('core.op -- Error: could not open `' .. record.target .. '`.\n' .. tostring(reason))
  end
end

---Runs again what an operation was started by.
---
---The command, not the process. A clone that failed on authentication has to
---resolve a credential again, and a step that belonged to a chain has to bring
---its continuation with it, so re-running the stored argument vector would
---half-finish the work and report success. The arguments go to `vim.cmd` as a
---list, which hands them to the command as they are rather than rebuilding a
---command line, so a destination with a space in it needs no escaping and
---must not be given any.
---
---The original record is left as it finished. The retry is a new operation
---with a new id, so the registry shows both attempts.
---@param record table
function M._retry(record)
  local reason = view.retry_reason(record)

  if reason then
    return vim.notify(reason, vim.log.levels.WARN)
  end

  local arguments = record.inputs.args or {}

  -- Said out loud before it runs. The registry has no undo, and `r` next to
  -- `x` on a keyboard is close enough that the user should see what started.
  vim.notify('Retrying `:' .. vim.trim(record.inputs.command .. ' ' .. table.concat(arguments, ' ')) .. '`.', vim.log.levels.INFO)

  -- Guarded, because the command is a name stored five minutes ago. Agitate's
  -- own failures report themselves, but a command that is no longer registered
  -- raises out of the keymap, which reads as the view being broken.
  local started, failure = pcall(vim.cmd, { cmd = record.inputs.command, args = arguments })

  if not started then
    agitate_error.throw('core.op -- Error: could not re-run `:' .. record.inputs.command .. '`.\n' .. tostring(failure))
  end
end

---List what Agitate has in flight, and what it finished recently
function M.List()
  view.highlights()

  -- Kept, not wiped. `<CR>` on a row shows what that operation wrote, in this
  -- window, and a wiped view would take the list, its clock and the cursor's
  -- place in it along with it. `q` still closes it for good.
  local buffer = scratch.show(NAME, 'agitate-operations', { 'Agitate operations' }, { keep = true })

  M._redraw(buffer)

  local keymaps = {
    ['<CR>'] = function(record)
      show_output(record, buffer)
    end,
    ['x'] = function(record)
      operations.cancel(record.id)
      M._redraw(buffer)
    end,
    ['r'] = function(record)
      M._retry(record)
      M._redraw(buffer)
    end,
    ['o'] = open_target,
  }

  for key, action in pairs(keymaps) do
    vim.keymap.set('n', key, function()
      local record = M._under_cursor()

      if record then
        action(record)
      end
    end, { buffer = buffer, nowait = true, silent = true })
  end

  -- Outside that loop on purpose: clearing acts on the whole store, so gating
  -- it on a record under the cursor made it do nothing from the line the view
  -- opens on, which is the header.
  vim.keymap.set('n', 'C', function()
    M._clear_done(buffer)
  end, { buffer = buffer, nowait = true, silent = true })

  -- Under the header rather than above it, and only once: `List` on an already
  -- open view would otherwise stack a second copy.
  if #vim.api.nvim_buf_get_extmarks(buffer, LEGEND, 0, -1, {}) == 0 then
    vim.api.nvim_buf_set_extmark(buffer, LEGEND, 0, 0, {
      virt_lines = {
        { { '<CR> output   x cancel   r retry   o open target   C clear done   q quit', 'Comment' } },
        { { '', 'Comment' } },
      },
    })
  end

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
    group = vim.api.nvim_create_augroup('agitate_operations_view', { clear = true }),
    callback = stop,
  })
end

return M
