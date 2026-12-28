describe('core.issue submission', function()
  local http = require('agitate.service.http')
  local core = require('agitate.core.issue')
  local original_request, original_notify, original_options
  local response_ok

  before_each(function()
    original_request, original_notify = http.request, vim.notify
    original_options = require('agitate.config').options
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    vim.notify = function() end
    http.request = function(_, callback)
      if response_ok then
        return callback(true, { status = 201, body = { number = 1, html_url = 'https://github.com/acme/agitate/1' }, raw = '{}' })
      end

      callback(false, { message = 'network down' })
    end
  end)

  after_each(function()
    http.request, vim.notify = original_request, original_notify
    require('agitate.config').options = original_options
    vim.cmd('silent! %bwipeout!')
  end)

  for name, open in pairs({
    create = function()
      core.Create({ '-u', 'acme', '-r', 'agitate' })
    end,
    comment = function()
      core.Comment({ '-n', '1', '-u', 'acme', '-r', 'agitate' })
    end,
  }) do
    it('keeps the text of a ' .. name .. ' until GitHub accepts it', function()
      open()
      local buffer = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { 'Title', '', 'Body' })

      response_ok = false
      vim.cmd('write')
      assert.are.same({ 'Title', '', 'Body' }, vim.api.nvim_buf_get_lines(buffer, 0, -1, false))

      response_ok = true
      vim.cmd('write')
      assert.is_false(vim.api.nvim_buf_is_valid(buffer))
    end)
  end
end)
