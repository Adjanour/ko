vim.bo.commentstring = '// %s'
vim.bo.tabstop = 4
vim.bo.shiftwidth = 4
vim.bo.expandtab = true

local buf = vim.api.nvim_get_current_buf()
local checkout = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h:h:h:h')
local namespace = vim.api.nvim_create_namespace('ko.check.' .. buf)
local generation = 0

local function diagnostics(stderr, cwd)
  local by_file = {}
  local last
  for line in stderr:gmatch('[^\n]+') do
    local path, row, col, message = line:match('^(.-):%s*(%d+):(%d+): (.*)$')
    if path then
      if path:sub(1, 1) ~= '/' then path = cwd .. '/' .. path end
      local target = vim.fn.bufadd(vim.fs.normalize(path))
      by_file[target] = by_file[target] or {}
      last = { lnum = tonumber(row) - 1, col = tonumber(col) - 1,
        message = message, source = 'ko', severity = vim.diagnostic.severity.ERROR }
      table.insert(by_file[target], last)
    elseif last and line:match('^  ') then
      last.message = last.message .. '\n' .. vim.trim(line)
    end
  end
  vim.diagnostic.reset(namespace)
  for target, items in pairs(by_file) do
    vim.diagnostic.set(namespace, target, items, { virtual_text = true })
  end
  return next(by_file) ~= nil
end

local function execute(action, args, quiet, bang)
  local path = vim.api.nvim_buf_get_name(buf)
  if path == '' or vim.bo[buf].modified then
    vim.notify('Save the Kō file first', vim.log.levels.WARN)
    return
  end
  local cwd = vim.fs.dirname(path)
  local compiler = checkout .. '/.zig-cache/ko-editor/bin/ko'
  if vim.fn.executable(compiler) == 0 then compiler = checkout .. '/zig-out/bin/ko' end
  local command = { vim.g.ko_compiler or (vim.fn.executable(compiler) == 1 and compiler or 'ko'), action }
  local output
  if action == 'build' or (action == 'run' and bang) then
    local build = cwd .. '/build.ko'
    command[2] = 'build'
    if action == 'build' then
      output = cwd .. '/ko-out/' .. vim.fn.fnamemodify(path, ':t:r')
      vim.fn.mkdir(cwd .. '/ko-out', 'p')
      table.insert(command, (bang and '--native-x86=' or '--native=') .. output)
    end
    -- A sibling build.ko joins the build (two-path form); without one,
    -- single-path `ko build <main.ko>` suffices — including for programs
    -- whose metaprogramming lives inline in main.ko.
    table.insert(command, path)
    if vim.fn.filereadable(build) == 1 then table.insert(command, build) end
  else
    table.insert(command, path)
  end
  if #args > 0 then
    table.insert(command, '--')
    vim.list_extend(command, args)
  end

  -- A slow check must never put old positions onto a newer revision.
  generation = generation + 1
  local request, tick = generation, vim.api.nvim_buf_get_changedtick(buf)
  vim.system(command, { cwd = cwd, text = true }, vim.schedule_wrap(function(result)
    local current = request == generation and vim.api.nvim_buf_is_valid(buf)
      and vim.api.nvim_buf_get_changedtick(buf) == tick
    if not current and action == 'check' then return end
    local stderr = result.stderr or ''
    local located = current and (result.code ~= 0 or action == 'check') and diagnostics(stderr, cwd)
    local message = vim.trim((result.stdout or '') .. '\n' .. stderr)
    if result.code ~= 0 then
      if quiet and located then return end
      vim.notify(message ~= '' and message or 'Kō failed with exit code ' .. result.code, vim.log.levels.ERROR)
    elseif not quiet or message ~= '' then
      local summary = output and 'Built ' .. output or ('Kō ' .. action .. ' succeeded')
      vim.notify(message ~= '' and message or summary)
    end
  end))
end

for _, name in ipairs({ 'Check', 'Run', 'Build', 'Test' }) do
  local action = name:lower()
  vim.api.nvim_buf_create_user_command(buf, 'Ko' .. name, function(opts)
    execute(action, opts.fargs, false, opts.bang)
  end, { nargs = action == 'run' and '*' or 0, bang = action == 'build' or action == 'run' })
  vim.keymap.set('n', '<leader>k' .. action:sub(1, 1), '<cmd>Ko' .. name .. '<cr>',
    { buffer = buf, desc = name .. ' Kō file' })
end

local group = vim.api.nvim_create_augroup('KoBuffer' .. buf, { clear = true })
vim.api.nvim_create_autocmd('BufWritePost', {
  group = group, buffer = buf, callback = function()
    if vim.g.ko_check_on_save ~= false then execute('check', {}, true) end
  end,
})
vim.api.nvim_create_autocmd('BufWipeout', {
  group = group, buffer = buf, callback = function() vim.diagnostic.reset(namespace) end,
})
