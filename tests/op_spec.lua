describe('core.op', function()
  local core = require('agitate.core.op')
  local operations = require('agitate.operations')

  after_each(function()
    vim.cmd('silent! %bwipeout!')
  end)

  it('stops redrawing once the buffer is gone', function()
    core.List()

    local buffer = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_delete(buffer, { force = true })

    assert.is_false(core._ticking())
  end)

  it('does not pull the buffer back into the current window on a redraw', function()
    core.List()

    local view = vim.api.nvim_get_current_buf()
    vim.cmd('new')
    local elsewhere = vim.api.nvim_get_current_buf()

    core._redraw(view)

    assert.are.equal(elsewhere, vim.api.nvim_get_current_buf())
  end)

  -- Cancelling the wrong operation is the worst thing this view can do, and
  -- the rows move on their own: finishing an operation drops it below the live
  -- ones, which pulls everything under it up a line.
  it('keeps the cursor on the same operation when the rows move', function()
    local above = operations.start({ kind = 'http', label = 'GET above' })
    operations.start({ kind = 'http', label = 'GET below' })

    core.List()

    local buffer = vim.api.nvim_get_current_buf()
    local line

    for index, text in ipairs(vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
      if text:find('GET below', 1, true) then
        line = index
      end
    end

    vim.api.nvim_win_set_cursor(0, { line, 0 })

    operations.finish(above, 'done')
    core._redraw(buffer)

    assert.is_truthy(core._under_cursor().label:find('GET below', 1, true))
  end)

  -- Reading an operation's output put that buffer in this window, and the
  -- view was wiped the moment it left it, which closed the list and stopped
  -- its clock. Reading what an operation wrote should not cost the list.
  it('survives another buffer taking its window', function()
    core.List()

    local view = vim.api.nvim_get_current_buf()

    require('agitate.ui.scratch').show('agitate://operations/1/output', 'text', { 'some output' })

    assert.is_true(vim.api.nvim_buf_is_valid(view))
    assert.is_true(core._ticking())
  end)

  -- The whole round trip, because the pieces are only useful together: read
  -- what an operation wrote, close it, and be back on the list.
  it('opens an operation output and comes back to the list', function()
    local id = operations.start({ kind = 'git', label = 'clone marker/repo' })
    operations.append_output(id, 'Cloning into marker...\n')
    operations.finish(id, 'done')

    core.List()

    local view = vim.api.nvim_get_current_buf()

    for line, text in ipairs(vim.api.nvim_buf_get_lines(view, 0, -1, false)) do
      if text:find('marker/repo', 1, true) then
        vim.api.nvim_win_set_cursor(0, { line, 0 })
      end
    end

    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)

    assert.is_truthy(vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()):find('/output', 1, true))

    vim.api.nvim_feedkeys('q', 'x', false)

    assert.are.equal(view, vim.api.nvim_get_current_buf())
    assert.is_true(core._ticking())
  end)

  it('clears finished operations and leaves running ones', function()
    local running = operations.start({ kind = 'http', label = 'GET one' })
    local finished = operations.start({ kind = 'http', label = 'GET two' })
    operations.finish(finished, 'done')

    core.List()
    core._clear_done()

    assert.is_nil(operations.get(finished))
    assert.are.equal('running', operations.get(running).state)
  end)

  it('shows the operations in the buffer it opens', function()
    local id = operations.start({ kind = 'http', label = 'GET marker/path' })

    core.List()

    local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false)

    assert.is_truthy(lines[1]:find('running', 1, true))
    assert.is_truthy(table.concat(lines, '\n'):find('GET marker/path', 1, true))
    assert.is_not_nil(operations.get(id))
  end)

  describe('retry', function()
    local original_cmd, original_notify
    local ran, notified

    before_each(function()
      original_cmd, original_notify = vim.cmd, vim.notify
      ran, notified = {}, ''

      vim.cmd = setmetatable({}, {
        __call = function(_, command)
          ran[#ran + 1] = command
        end,
      })

      vim.notify = function(message)
        notified = notified .. tostring(message)
      end
    end)

    after_each(function()
      vim.cmd, vim.notify = original_cmd, original_notify
    end)

    -- Re-runs the command, not the process: a clone that failed on
    -- authentication has to resolve a credential again, and a step that was
    -- part of a chain has to bring its continuation with it.
    it('re-runs the command a record kept, arguments and all', function()
      local id = operations.start({
        kind = 'git',
        label = 'clone acme/agitate',
        retryable = true,
        inputs = { command = 'AgitateRepoClone', args = { '-r', 'acme/agitate', '-d', '/tmp/two words' } },
      })
      operations.finish(id, 'failed')

      core._retry(operations.get(id))

      assert.are.same({ cmd = 'AgitateRepoClone', args = { '-r', 'acme/agitate', '-d', '/tmp/two words' } }, ran[1])
    end)

    -- The registry has no undo, so a key that starts work says what it started.
    it('says what it re-ran', function()
      local id = operations.start({
        kind = 'git',
        label = 'clone acme/agitate',
        retryable = true,
        inputs = { command = 'AgitateRepoClone', args = { '-r', 'acme/agitate' } },
      })
      operations.finish(id, 'failed')

      core._retry(operations.get(id))

      assert.is_truthy(notified:find('AgitateRepoClone -r acme/agitate', 1, true))
    end)

    it('refuses a record that is still running', function()
      local id = operations.start({
        kind = 'git',
        label = 'clone acme/agitate',
        retryable = true,
        inputs = { command = 'AgitateRepoClone', args = {} },
      })

      core._retry(operations.get(id))

      assert.are.equal(0, #ran)
      assert.is_truthy(notified:find('still running', 1, true))
    end)

    it('refuses a record that kept nothing to re-run', function()
      local id = operations.start({ kind = 'http', label = 'GET user' })
      operations.finish(id, 'failed')

      core._retry(operations.get(id))

      assert.are.equal(0, #ran)
      assert.is_truthy(notified:find('cannot be retried', 1, true))
    end)
  end)

  it('registers its command', function()
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    assert.is_not_nil(vim.fn.getcompletion('AgitateOpList', 'command')[1])
  end)
end)
