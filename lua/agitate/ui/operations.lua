local M = {}

local operations = require('agitate.operations')

---How wide the progress column is, in cells.
local BAR_WIDTH = 18

---How many cells of the indeterminate bar are filled as it sweeps.
local SWEEP_WIDTH = 4

---What each state looks like and which group colours it.
---
---The groups are links with `default = true`, so a colourscheme or a user
---overrides them without patching the plugin, and nothing is hardcoded to a
---palette that only works on one background.
local STATES = {
  running = { glyph = '>', group = 'AgitateOpRunning', link = 'DiagnosticOk' },
  cancelling = { glyph = '~', group = 'AgitateOpCancelled', link = 'WarningMsg' },
  done = { glyph = 'v', group = 'AgitateOpDone', link = 'Comment' },
  failed = { glyph = 'x', group = 'AgitateOpFailed', link = 'DiagnosticError' },
  cancelled = { glyph = 'o', group = 'AgitateOpCancelled', link = 'WarningMsg' },
}

---Defines the highlight groups, as overridable links.
function M.highlights()
  for _, state in pairs(STATES) do
    vim.api.nvim_set_hl(0, state.group, { link = state.link, default = true })
  end
end

---Formats milliseconds as `M:SS`.
---@param milliseconds number
---@return string
local function clock(milliseconds)
  local seconds = math.max(math.floor(milliseconds / 1000), 0)

  return string.format('%d:%02d', math.floor(seconds / 60), seconds % 60)
end

---@param value string
---@param width number
---@return string
local function pad(value, width)
  return value .. string.rep(' ', math.max(width - vim.fn.strdisplaywidth(value), 0))
end

---Draws the progress column.
---
---A filled bar always means a real fraction. Where completion cannot be known,
---which is every GitHub request, a block sweeps instead, so a slow request
---still reads as alive without claiming to be any particular way through.
---@param record table
---@param frame number
---@return string
local function bar(record, frame)
  -- Nothing is in progress once it has finished. A sweep here animated done,
  -- failed and cancelled rows for their whole five minutes, as though the work
  -- were still going.
  if record.finished_at then
    return string.rep(' ', BAR_WIDTH + 5)
  end

  if record.progress then
    local filled = math.floor(record.progress * BAR_WIDTH + 0.5)

    return string.rep('#', filled) .. string.rep('.', BAR_WIDTH - filled) .. string.format(' %3d%%', math.floor(record.progress * 100 + 0.5))
  end

  local start = frame % (BAR_WIDTH - SWEEP_WIDTH + 1)

  return string.rep(' ', start) .. string.rep('#', SWEEP_WIDTH) .. string.rep(' ', BAR_WIDTH - SWEEP_WIDTH - start) .. '     '
end

---Renders the registry.
---
---Pure: the clock and the animation frame are both parameters, so the result
---is a function of its inputs and nothing here reads the time.
---@param records table[] Newest first
---@param now number Milliseconds
---@param frame number The animation frame, advancing once a second
---@return string[] lines
---@return table[] highlights Each `{ line = number, group = string }`
function M.render(records, now, frame)
  local running, recent = 0, 0
  local label_width = 0

  for _, record in ipairs(records) do
    if record.finished_at then
      recent = recent + 1
    else
      running = running + 1
    end

    label_width = math.max(label_width, vim.fn.strdisplaywidth(record.label))
  end

  local lines = { 'Agitate operations    ' .. running .. ' running, ' .. recent .. ' recent' }
  local highlights = {}

  for _, record in ipairs(records) do
    local state = STATES[record.state] or STATES.failed

    -- The time column carries two meanings, so the finished one says which:
    -- a running operation shows how long it has been going, a finished one
    -- how long before the record is forgotten. Without the word, the column
    -- misreads for half its rows.
    local time = record.finished_at and clock(operations.RETENTION - (now - record.finished_at)) .. ' left' or clock(now - record.started_at)

    -- The phase follows the bar, for the work that reports one. A clone runs
    -- `Receiving objects` and then `Resolving deltas`, each from 0 to 100, so
    -- a bar refilling from zero reads as a fault unless the row says what it
    -- is measuring now.
    local phase = (record.progress and record.phase and not record.finished_at) and '  ' .. record.phase or ''

    lines[#lines + 1] = state.glyph .. ' ' .. pad(tostring(record.id), 4) .. pad(record.label, label_width + 2) .. bar(record, frame) .. '  ' .. time .. phase
    highlights[#highlights + 1] = { line = #lines, group = state.group }
  end

  return lines, highlights
end

---Says why a record cannot be retried, or nothing when it can.
---@param record table
---@return string|nil
function M.retry_reason(record)
  if record.state == 'running' or record.state == 'cancelling' then
    return 'that one is still running. Cancel it first.'
  end

  -- Inputs are the command that started the operation, which is what a retry
  -- re-runs. A record carrying anything else kept nothing runnable, which is
  -- the same answer as a record that kept nothing at all.
  if not record.retryable or type(record.inputs) ~= 'table' or not record.inputs.command then
    return 'that one cannot be retried, it did not keep what it was given.'
  end
end

return M
