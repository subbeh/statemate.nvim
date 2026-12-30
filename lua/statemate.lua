local M = {}

---@param msg string
---@param level? integer
local function notify(msg, level)
  -- Scheduled, so that a message from an autocommand is not shown as a Vim error with a traceback.
  vim.schedule(function()
    vim.notify("statemate: " .. msg, level or vim.log.levels.INFO)
  end)
end

---@param msg string
local function fail(msg)
  notify(msg, vim.log.levels.ERROR)
end

---@param path string
---@return string
local function tail(path)
  return vim.fn.fnamemodify(path, ":t")
end

---@param cmd string[]
---@param stdin? string
---@return string? stdout nil on failure
---@return string? err
local function run(cmd, stdin)
  if vim.fn.executable("mate") == 0 then
    return nil, "mate not found"
  end
  local res = vim.system(cmd, { stdin = stdin }):wait()
  if res.code ~= 0 then
    return nil, (vim.trim(res.stderr or ""):gsub("^Error: ", ""))
  end
  return res.stdout
end

---@param path string
---@return string? content nil when the file cannot be read
local function read_file(path)
  local f = io.open(path, "rb")
  local content = f and f:read("*a")
  if f then
    f:close()
  end
  return content
end

---The entries mate manages for a source or target path.
---@param path string
---@return table[]? entries nil when mate failed
---@return string? err
local function managed(path)
  local out, err = run({ "mate", "managed", "--json", path })
  if not out then
    return nil, err
  end
  return vim.json.decode(out)
end

---@param a string
---@param b string
---@return boolean
local function same_file(a, b)
  return a == b or (vim.uv.fs_realpath(a) or a) == (vim.uv.fs_realpath(b) or b)
end

---@param buf integer
function M.offer_source(buf)
  local path = vim.api.nvim_buf_get_name(buf)
  if tail(path):find("#", 1, true) or vim.fn.filereadable(path) == 0 then
    return
  end

  local src
  for _, entry in ipairs(managed(path) or {}) do
    if same_file(entry.source, path) then
      return
    end
    -- An inactive entry belongs to another profile, so its source is not what deployed this file.
    if entry.active then
      src = src or entry
    end
  end
  if not src or vim.fn.filereadable(src.source) == 0 then
    return
  end

  local choices = {
    { label = "source: " .. tail(src.source), path = src.source },
    { label = "target: " .. vim.fn.fnamemodify(path, ":~") },
  }
  vim.schedule(function()
    vim.ui.select(choices, {
      prompt = "statemate: managed file, edit which?",
      format_item = function(item)
        return item.label
      end,
    }, function(choice)
      if not choice or not choice.path then
        notify("editing the target; `mate apply` will overwrite it", vim.log.levels.WARN)
        return
      end
      vim.cmd("keepalt edit " .. vim.fn.fnameescape(choice.path))
      vim.bo.buflisted = true
      notify("editing source " .. tail(choice.path) .. (src.attrs.tmpl and " (template: {{ }} is unrendered)" or ""))
    end)
  end)
end

---@param buf integer
function M.detect_filetype(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local clean = vim.fs.joinpath(vim.fs.dirname(name), (tail(name):gsub("#.*$", "")))
  local ft = vim.filetype.match({ filename = clean, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
end

---What was on disk when an #enc buffer was last read or written. Neovim does not track that for BufReadCmd.
---@type table<integer, { path: string, content: string? }>
local seen = {}

---@param buf integer
---@param file string
function M.read_encrypted(buf, file)
  local path = vim.fn.fnamemodify(file, ":p")
  local bo = vim.bo[buf]

  -- Neither may hold the plaintext.
  bo.swapfile = false
  bo.undofile = false

  -- An earlier read that failed left the buffer locked.
  if not bo.modifiable then
    bo.modifiable = true
    bo.readonly = false
  end

  -- Read before mate does, so that a change in between is noticed on write.
  local on_disk = read_file(path)
  seen[buf] = { path = path, content = on_disk }

  -- A new file starts empty, and is encrypted when it is written.
  if vim.fn.filereadable(path) == 0 then
    M.detect_filetype(buf)
    return
  end

  local out, err = run({ "mate", "cat", path })
  if not out then
    -- Locked, so that no write replaces the ciphertext with an empty buffer.
    bo.modifiable = false
    bo.readonly = true
    fail(("could not decrypt %s: %s"):format(tail(path), err))
    return
  end

  local lines = vim.split(out, "\n", { plain = true })
  if lines[#lines] == "" then
    table.remove(lines)
  end
  -- Without undo, or the first `u` would empty the file.
  local undolevels = bo.undolevels
  bo.undolevels = -1
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  bo.undolevels = undolevels
  bo.modified = false
  M.detect_filetype(buf)

  -- `mate cat` prints a file that is not encrypted as it is.
  if on_disk == out then
    notify(tail(path) .. " is NOT encrypted on disk; saving it encrypts it", vim.log.levels.WARN)
  else
    notify("decrypted " .. tail(path))
  end
end

---Encrypt with mate, so that the recipients, age or gpg, and local overrides are the ones mate uses.
---@param plaintext string
---@return string? ciphertext
---@return string? err
local function encrypt(plaintext)
  -- mate only encrypts files, so give it a link to stdin: no temporary file holds the plaintext.
  local link = vim.fn.tempname()
  local ok, err = vim.uv.fs_symlink("/dev/stdin", link)
  if not ok then
    return nil, err
  end
  -- `cat |` because Neovim's stdin is a socket, which Linux cannot open through /dev/stdin.
  local out
  out, err = run({ "sh", "-c", 'cat | mate encrypt "$1"', "sh", link }, plaintext)
  local ciphertext = out and read_file(link .. "#enc")
  vim.fn.delete(link)
  vim.fn.delete(link .. "#enc")
  if not ciphertext or ciphertext == "" then
    return nil, err or "mate wrote no ciphertext"
  end
  return ciphertext
end

---On failure the buffer stays modified, so that the failed save shows.
---@param buf integer
---@param file string
function M.write_encrypted(buf, file)
  local path = vim.fn.fnamemodify(file, ":p")
  if not vim.bo[buf].modifiable then
    fail(tail(path) .. " was not decrypted; not written")
    return
  end
  local last = seen[buf]
  if last and last.path == path and vim.v.cmdbang == 0 then
    local on_disk = read_file(path)
    if on_disk and on_disk ~= last.content then
      fail(tail(path) .. " changed on disk since it was read; not written (:e! reloads it, :w! overwrites it)")
      return
    end
  end

  local ciphertext, err = encrypt(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n")
  if not ciphertext then
    fail(("encryption failed, %s not written: %s"):format(tail(path), err))
    return
  end

  local f, ok
  f, err = io.open(path, "wb")
  if f then
    ok, err = f:write(ciphertext)
    local closed, close_err = f:close()
    ok, err = ok and closed, err or close_err
  end
  if not ok then
    fail(("could not write %s: %s"):format(tail(path), err))
    return
  end

  if path == vim.api.nvim_buf_get_name(buf) then
    vim.bo[buf].modified = false
    seen[buf] = { path = path, content = ciphertext }
  end
  notify("encrypted " .. tail(path))
end

---Refuse `:'<,'>w` and `:w >>`: Neovim itself would write them, as plaintext.
---@param file string
function M.refuse_partial(file)
  fail(tail(file) .. " is encrypted, so only a whole buffer can be written to it; not written")
end

---@param path string
---@return integer?
local function find_buf(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" and same_file(name, path) then
      return buf
    end
  end
end

---@class statemate.File
---@field path string the current buffer's file
---@field source? string nil when mate does not manage the file
---@field targets string[]

---The file in the current buffer, as mate knows it.
---@return statemate.File?
---@return string? err
local function current()
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" or vim.bo.buftype ~= "" then
    return nil, "this buffer is not a file"
  end
  local entries, err = managed(path)
  if not entries then
    return nil, err
  end

  local by_source, active = {}, {}
  for _, entry in ipairs(entries) do
    if same_file(entry.source, path) then
      table.insert(by_source, entry)
    elseif entry.active then
      table.insert(active, entry)
    end
  end

  local file = { path = path, targets = {} }
  for _, entry in ipairs(#by_source > 0 and by_source or active) do
    if file.source and file.source ~= entry.source then
      return nil, "several sources deploy this file; open the source instead"
    end
    file.source = entry.source
    table.insert(file.targets, entry.target)
  end

  -- mate works on what is on disk.
  local src_buf = file.source and find_buf(file.source)
  if vim.bo.modified or (src_buf and vim.bo[src_buf].modified) then
    return nil, "there are unsaved changes; write the file first"
  end
  return file
end

---Reopen a renamed source under its new name, wherever it is open.
---@param old string
---@param new string
---@param buf? integer the buffer that held old
local function follow(old, new, buf)
  notify(("%s -> %s"):format(tail(old), tail(new)))
  if not buf then
    return
  end
  local new_buf = vim.fn.bufadd(new)
  vim.bo[new_buf].buflisted = vim.bo[buf].buflisted
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim_win_call(win, function()
      local view = vim.fn.winsaveview()
      vim.cmd("keepalt edit " .. vim.fn.fnameescape(new))
      vim.fn.winrestview(view)
    end)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end

---Run mate where it can ask its questions.
---@param args string[]
local function terminal(args)
  vim.cmd("botright 15new")
  vim.bo.bufhidden = "wipe"
  vim.fn.jobstart(vim.list_extend({ "mate" }, args), {
    term = true,
    on_exit = function(_, code)
      if code ~= 0 then
        fail(("mate %s failed (exit %d)"):format(args[1], code))
      end
      vim.cmd("checktime")
    end,
  })
  vim.cmd("startinsert")
end

---The file name with attributes added (`+import`, `+perm:600`) or removed (`-import`, `-perm`).
---@param name string
---@param changes string[]
---@return string? name
---@return string? err
local function change_attrs(name, changes)
  local parts = vim.split(name, "#", { plain = true })
  for _, change in ipairs(changes) do
    local op, attr = change:match("^([+-])(.+)$")
    if not op then
      return nil, ("%s: give +<attribute> or -<attribute>"):format(change)
    end
    local key = attr:match("^[^:]*")
    if key == "enc" then
      return nil, "use :Mate encrypt or :Mate decrypt to change #enc"
    end
    local kept = { parts[1] }
    for i = 2, #parts do
      if parts[i]:match("^[^:]*") ~= key then
        table.insert(kept, parts[i])
      end
    end
    if op == "+" then
      table.insert(kept, attr)
    end
    parts = kept
  end
  return table.concat(parts, "#")
end

---@type table<string, { managed: boolean, run: fun(file: statemate.File, args: string[]): string? }>
local commands = {
  encrypt = {
    managed = true,
    run = function(file)
      local buf = find_buf(file.source)
      local ok, err = run({ "mate", "encrypt", file.source })
      if not ok then
        return err
      end
      -- The undo history on disk holds the plaintext.
      vim.fn.delete(vim.fn.undofile(file.source))
      follow(file.source, file.source .. "#enc", buf)
    end,
  },
  decrypt = {
    managed = true,
    run = function(file)
      local buf = find_buf(file.source)
      local ok, err = run({ "mate", "decrypt", file.source })
      if not ok then
        return err
      end
      local parts = vim.split(tail(file.source), "#", { plain = true })
      local name = table.concat(
        vim.tbl_filter(function(part)
          return part ~= "enc"
        end, parts),
        "#"
      )
      follow(file.source, vim.fs.joinpath(vim.fs.dirname(file.source), name), buf)
    end,
  },
  attr = {
    managed = true,
    run = function(file, args)
      if #args == 0 then
        return "give the attributes to change, such as +import or -tmpl"
      end
      local name, err = change_attrs(tail(file.source), args)
      if not name then
        return err
      end
      if name == tail(file.source) then
        return "nothing to change"
      end
      local new = vim.fs.joinpath(vim.fs.dirname(file.source), name)
      local buf = find_buf(file.source)

      local ok
      if name:find("#", 1, true) then
        ok, err = run({ "mate", "rename", file.source, name })
      elseif vim.uv.fs_lstat(new) then
        err = "file already exists: " .. new
      else
        -- `mate rename` keeps the attributes when the new name has none, so it cannot drop the last one.
        ok, err = vim.uv.fs_rename(file.source, new)
      end
      if not ok then
        return err
      end

      -- `mate rename` accepts an invalid attribute, after which every mate command fails.
      ok, err = managed(new)
      if not ok then
        vim.uv.fs_rename(new, file.source)
        return err
      end
      follow(file.source, new, buf)
    end,
  },
  add = {
    managed = false,
    run = function(file, args)
      if file.source then
        return "already managed, by " .. vim.fn.fnamemodify(file.source, ":~")
      end
      terminal(vim.list_extend(vim.list_extend({ "add" }, args), { "--", file.path }))
    end,
  },
  forget = {
    managed = false,
    run = function(file)
      local targets = file.source and file.targets or { file.path }
      local ok, err = run(vim.list_extend({ "mate", "forget" }, targets))
      if not ok then
        return err
      end
      if file.source then
        local src = vim.fn.fnamemodify(file.source, ":~")
        notify(
          ("forgotten, but the next `mate apply` tracks it again unless you delete %s"):format(src),
          vim.log.levels.WARN
        )
      else
        notify("forgotten " .. tail(file.path))
      end
    end,
  },
  apply = {
    managed = true,
    run = function(file)
      terminal({ "apply", file.source })
    end,
  },
}

---@param fargs string[]
function M.command(fargs)
  local cmd = commands[fargs[1]]
  if not cmd then
    fail("unknown command: " .. fargs[1])
    return
  end
  local file, err = current()
  if file and cmd.managed and not file.source then
    err = tail(file.path) .. " is not managed by mate"
  elseif file then
    err = cmd.run(file, vim.list_slice(fargs, 2))
  end
  if err then
    fail(err)
  end
end

local ATTRS = { "tmpl", "link", "import", "profile:", "perm:", "owner:", "group:" }

---@param lead string
---@param line string
---@return string[]
function M.complete(lead, line)
  local words = vim.split(line, "%s+")
  local items = {}
  if #words <= 2 then
    items = vim.tbl_keys(commands)
    table.sort(items)
  elseif words[2] == "attr" then
    for _, attr in ipairs(ATTRS) do
      vim.list_extend(items, { "+" .. attr, "-" .. attr:gsub(":", "") })
    end
  elseif words[2] == "add" then
    items = { "--encrypt", "--for-profile", "--source", "--template" }
  end
  return vim.tbl_filter(function(item)
    return vim.startswith(item, lead)
  end, items)
end

return M
