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

  -- A process that was cancelled also exits, and its callback reports that
  -- exit as a failure. Letting it through would turn the user's own decision
  -- into an error and resurrect a line the view had already settled.
  if record.state == 'cancelling' and state ~= 'cancelled' then
    return
  end

  if not LIVE[record.state] then
    return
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

  table.sort(listed, function(left, right)
    return left.id > right.id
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

return M
