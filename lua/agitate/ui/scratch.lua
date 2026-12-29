local M = {}

---Finds the buffer with exactly this name.
---
---`bufnr()` treats its argument as a pattern, and names such as
---`agitate://issues/a/b?state=open` contain characters that mean something in
---one, so the names are compared instead.
---@param name string
---@return number|nil buffer
function M.find(name)
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buffer) == name then
      return buffer
    end
  end
end

---Shows lines in a read only buffer, in the current window.
---
---Running a command again refreshes the buffer it opened before. Creating a
---second one fails, because two buffers cannot share a name.
---@param name string The buffer name
---@param filetype string
---@param lines string[]
---@param opts table|nil `{ keep = boolean }`. A kept buffer survives losing its
---window, for a view that has to be there to come back to
---@return number buffer
function M.show(name, filetype, lines, opts)
  local buffer = M.find(name)

  if not buffer then
    buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buffer, name)
    -- Wiped when it leaves the window, so a one off view does not pile up in
    -- the buffer list. A kept one is hidden instead: the operations view has
    -- a clock and a cursor position, and reading an operation's output in the
    -- same window would otherwise destroy the list the user came from.
    vim.api.nvim_set_option_value('bufhidden', opts ~= nil and opts.keep and 'hide' or 'wipe', { buf = buffer })
    vim.api.nvim_set_option_value('filetype', filetype, { buf = buffer })
  end

  vim.api.nvim_set_option_value('modifiable', true, { buf = buffer })
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  -- `nvim_buf_set_lines` marks the buffer changed, so a buffer nobody can
  -- edit would otherwise sit there showing `[+]`.
  vim.api.nvim_set_option_value('modified', false, { buf = buffer })
  vim.api.nvim_set_option_value('modifiable', false, { buf = buffer })

  vim.api.nvim_win_set_buf(0, buffer)

  vim.keymap.set('n', 'q', function()
    vim.api.nvim_buf_delete(buffer, { force = true })
  end, { buffer = buffer, nowait = true, silent = true })

  return buffer
end

return M
