local M = {}

-- Requires nothing on purpose. Both transports have to reach this module and
-- the layering runs one way, `api -> core -> service -> util`, so a registry
-- that `service` depends on cannot itself depend on anything above it. It also
-- reports nothing: output belongs to `vim.notify`, and a registry that threw
-- its own errors would become the second place they hide.

---How long a finished record stays visible, in milliseconds.
---
---Nothing purges on a schedule. `finished_at` is stored and the remaining time
---is worked out when a record is read, so with no view open nothing runs.
M.RETENTION = 5 * 60 * 1000

---How many lines of a process's output a record keeps.
---
---Bounded rather than complete: a clone writes a progress line per percent,
---and the record outlives the process by five minutes at most.
local OUTPUT_LINES = 200

---How long a cancelled process gets to exit on its own before it is killed.
M.GRACE = 3000

---States a record can still leave.
local LIVE = { running = true, cancelling = true }

local records = {}
local last_id = 0

---The clock.
---
---A function rather than a call to `vim.uv.now()` at each site, so retention
---and the countdown are testable without sleeping through five minutes.
---@return number milliseconds
function M._now()
  return vim.uv.now()
end

---Registers an operation and returns its id.
---@param spec table `{ kind = string, label = string, target = string|nil, retryable = boolean|nil, handle = table|nil, inputs = table|nil }`
---@return number id
function M.start(spec)
  -- Expired records are dropped here rather than on a schedule, which keeps
  -- the promise that nothing ticks when no view is open: the only moment the
  -- store grows is also the only moment it needs pruning.
  local now = M._now()

  for id, record in pairs(records) do
    if record.finished_at and now - record.finished_at >= M.RETENTION then
      records[id] = nil
    end
  end

  last_id = last_id + 1

  records[last_id] = {
    id = last_id,
    kind = spec.kind,
    label = spec.label,
    target = spec.target,
    retryable = spec.retryable or false,
    inputs = spec.inputs,
    handle = spec.handle,
    state = 'running',
    started_at = M._now(),
    output = {},
  }

  return last_id
end

---Moves a record out of the running states, once.
---@param id number
---@param state string `done`, `failed` or `cancelled`
function M.finish(id, state)
  local record = records[id]

  if not record then
    return
  end

  if not LIVE[record.state] then
    return
  end

  -- A process that was cancelled also exits, and its callback reports that
  -- exit however a killed process reports one. Recording it as a failure would
  -- turn the user's own decision into an error, so the cancel wins. A success
  -- is left alone: curl can finish in the window between the signal and its
  -- own callback, and the pull request it created exists either way.
  if record.state == 'cancelling' and state ~= 'done' then
    state = 'cancelled'
  end

  record.state = state
  record.finished_at = M._now()
  -- The handle is useless once the process is gone, and holding it keeps the
  -- `vim.system` object alive for the record's whole five minutes.
  record.handle = nil
end

---Appends what a process has written, keeping the tail.
---@param id number
---@param chunk string
function M.append_output(id, chunk)
  local record = records[id]

  if not record then
    return
  end

  -- Split on carriage returns as well as newlines: git separates progress
  -- updates with `\r` because it is overwriting one line on a terminal, so a
  -- newline-only split receives one line that grows for the whole clone.
  for _, line in ipairs(vim.split(chunk, '[\r\n]')) do
    if line ~= '' then
      record.output[#record.output + 1] = line
    end
  end

  local excess = #record.output - OUTPUT_LINES

  if excess > 0 then
    local kept = {}

    for index = excess + 1, #record.output do
      kept[#kept + 1] = record.output[index]
    end

    record.output = kept
  end
end

---Hands a record the process handle that can stop it.
---
---Separate from `start` because the handle does not exist until the process
---has been spawned, which is after the record has to exist to be finished.
---@param id number
---@param handle table A `vim.system` object
function M.attach(id, handle)
  local record = records[id]

  if record then
    record.handle = handle
  end
end

---Stops an operation: `SIGTERM`, then `SIGKILL` if it is still there.
---@param id number
function M.cancel(id)
  local record = records[id]

  if not record or not LIVE[record.state] then
    return
  end

  -- Asking twice does not send twice. Holding the key down would otherwise
  -- queue a fresh signal and another escalation closure per keypress.
  if record.state == 'cancelling' then
    return
  end

  local handle = record.handle

  if not handle then
    return M.finish(id, 'cancelled')
  end

  record.state = 'cancelling'
  handle:kill('sigterm')

  -- A process that ignores `SIGTERM` would otherwise sit in the view reading
  -- `cancelling` for the rest of the session, which is the one state the user
  -- has no way to act on.
  M._defer(M.GRACE, function()
    local current = records[id]

    if current and current.state == 'cancelling' then
      handle:kill('sigkill')
      M.finish(id, 'cancelled')
    end
  end)
end

---Records how far along an operation is.
---@param id number
---@param phase string|nil What git called this part of the work
---@param fraction number|nil Between 0 and 1
function M.progress(id, phase, fraction)
  local record = records[id]

  if record then
    record.phase, record.progress = phase, fraction
  end
end

---@param id number
---@return table|nil
function M.get(id)
  return records[id]
end

---Everything still running, plus everything that finished within the retention
---window, newest first.
---@param now number|nil Milliseconds, defaulting to the clock
---@return table[]
function M.list(now)
  now = now or M._now()

  local listed = {}

  for _, record in pairs(records) do
    if LIVE[record.state] or now - record.finished_at < M.RETENTION then
      listed[#listed + 1] = record
    end
  end

  -- Live work first, oldest first inside each group. Sorting by id alone sank
  -- a clone that had been running for four minutes below five requests that
  -- had since finished, and it inserted every new row above the cursor.
  table.sort(listed, function(left, right)
    local left_live, right_live = LIVE[left.state], LIVE[right.state]

    if left_live ~= right_live then
      return left_live
    end

    return left.id < right.id
  end)

  return listed
end

---Forgets every finished record. Running ones are never cleared, only cancelled.
function M.clear_done()
  for id, record in pairs(records) do
    if not LIVE[record.state] then
      records[id] = nil
    end
  end
end

---Defers a function.
---
---A seam rather than a direct `vim.defer_fn`, so the escalation can be tested
---without waiting out the grace period.
---@param milliseconds number
---@param fn fun()
function M._defer(milliseconds, fn)
  vim.defer_fn(fn, milliseconds)
end

-- Neovim exiting with work in flight leaves the processes running with nobody
-- to report to, and the registry does not outlive the session. The escalation
-- is deliberately not waited for here: there is no later moment to run it in.
vim.api.nvim_create_autocmd('VimLeavePre', {
  group = vim.api.nvim_create_augroup('agitate_operations', { clear = true }),
  callback = function()
    for id, record in pairs(records) do
      if LIVE[record.state] then
        M.cancel(id)
      end
    end
  end,
})

return M
