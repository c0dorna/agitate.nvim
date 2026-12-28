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

  it('registers its command', function()
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    assert.is_not_nil(vim.fn.getcompletion('AgitateOpList', 'command')[1])
  end)
end)
