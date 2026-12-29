describe('ui.operations', function()
  local ui = require('agitate.ui.operations')
  local operations = require('agitate.operations')

  ---@param started number
  ---@return table
  local function running(started)
    return { id = 1, kind = 'http', label = 'GET repos/acme/agitate', state = 'running', started_at = started, output = {} }
  end

  ---@param finished number
  ---@return table
  local function done(finished)
    return { id = 2, kind = 'http', label = 'POST pulls/12/reviews', state = 'done', started_at = 0, finished_at = finished, output = {} }
  end

  it('counts running and recent separately in the header', function()
    local lines = ui.render({ running(0), done(0) }, 0, 1)

    assert.is_truthy(lines[1]:find('1 running', 1, true))
    assert.is_truthy(lines[1]:find('1 recent', 1, true))
  end)

  it('shows elapsed for a running operation and a countdown for a finished one', function()
    local lines = ui.render({ running(0), done(0) }, 12000, 1)

    assert.is_truthy(lines[2]:find('0:12', 1, true))
    assert.is_truthy(lines[3]:find('left', 1, true))
  end)

  it('animates an operation whose progress cannot be known', function()
    local first = ui.render({ running(0) }, 0, 1)
    local second = ui.render({ running(0) }, 0, 2)

    assert.are_not.equal(first[2], second[2])
  end)

  it('draws no determinate bar without a progress fraction', function()
    local lines = ui.render({ running(0) }, 0, 1)

    assert.is_nil(lines[2]:find('%%'))
  end)

  it('draws a determinate bar when progress is known', function()
    local record = running(0)
    record.progress = 0.58

    local lines = ui.render({ record }, 0, 1)

    assert.is_truthy(lines[2]:find('58%%'))
  end)

  -- A clone reports two phases and each runs 0 to 100, so a bar that refills
  -- from zero looks like a fault unless the row says what it is measuring.
  it('names the phase a determinate bar is measuring', function()
    local record = running(0)
    record.progress, record.phase = 0.58, 'Resolving deltas'

    local lines = ui.render({ record }, 0, 1)

    assert.is_truthy(lines[2]:find('Resolving deltas', 1, true))
  end)

  it('says nothing about a phase a record does not have', function()
    local record = running(0)
    record.progress = 0.58

    local row = ui.render({ record }, 0, 1)[2]

    -- The timer follows the percentage and nothing else does. Asserting the
    -- percentage alone would pass against a renderer that appended anything
    -- at all after it, which is what hid the missing phase in the first place.
    assert.is_truthy(row:match('58%%%s+%d+:%d%d$'))
  end)

  it('draws no bar at all on a finished row', function()
    local first = ui.render({ done(0) }, 0, 1)
    local second = ui.render({ done(0) }, 0, 2)

    assert.are.equal(first[2], second[2])
    assert.is_nil(first[2]:find('#', 1, true))
  end)

  it('marks a finished operation with the done group', function()
    local _, highlights = ui.render({ done(0) }, 0, 1)

    assert.are.equal('AgitateOpDone', highlights[1].group)
    assert.are.equal(2, highlights[1].line)
  end)

  it('marks a running operation with the running group', function()
    local _, highlights = ui.render({ running(0) }, 0, 1)

    assert.are.equal('AgitateOpRunning', highlights[1].group)
  end)

  it('refuses retry on a record with no stored inputs', function()
    assert.is_truthy(ui.retry_reason({ state = 'done' }):find('retried', 1, true))
  end)

  it('refuses retry while an operation is still running', function()
    assert.is_truthy(ui.retry_reason({ state = 'running', retryable = true, inputs = {} }):find('running', 1, true))
  end)

  -- Inputs are the command that started the operation. A record carrying
  -- something else kept nothing this view knows how to run again.
  it('refuses retry on inputs that name no command', function()
    assert.is_truthy(ui.retry_reason({ state = 'failed', retryable = true, inputs = { path = 'user' } }):find('retried', 1, true))
  end)

  it('allows retry on a finished operation that kept its inputs', function()
    assert.is_nil(ui.retry_reason({ state = 'failed', retryable = true, inputs = { command = 'AgitateRepoClone' } }))
  end)

  it('defines its highlight groups as overridable links', function()
    ui.highlights()

    local group = vim.api.nvim_get_hl(0, { name = 'AgitateOpDone' })

    assert.are.equal('Comment', group.link)
    assert.is_not_nil(operations.RETENTION)
  end)
end)
