-- Run with `make test`. Uses the real mate and age-keygen on a scratch repository; `mate apply` is faked.
local root = vim.fn.getcwd()
local tmp = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/statemate"
local home, repo = tmp .. "/home", tmp .. "/repo"
local src_dir, target_dir = repo .. "/app/.config/app", home .. "/.config/app"

local function sh(cmd)
  local res = vim.system(cmd, { text = true }):wait()
  assert(res.code == 0, table.concat(cmd, " ") .. ": " .. (res.stderr or ""))
  return vim.trim(res.stdout)
end
local function put(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function get(path)
  local f = io.open(path, "rb")
  local text = f and f:read("*a")
  if f then
    f:close()
  end
  return text
end
local function eq(want, got)
  assert(vim.deep_equal(want, got), ("want %s, got %s"):format(vim.inspect(want), vim.inspect(got)))
end

vim.env.HOME = home
for name, dir in pairs({ CONFIG = "/.config", STATE = "/.local/state", DATA = "/.local/share", CACHE = "/.cache" }) do
  vim.env["XDG_" .. name .. "_HOME"] = home .. dir
end
vim.env.STATEMATE_DIR = repo
vim.env.STATEMATE_KEY_FILE = nil
vim.env.STATEMATE_LOG_FILE = nil

vim.fn.mkdir(repo, "p")
vim.fn.mkdir(home, "p")
local keys = {}
for i = 1, 2 do
  sh({ "age-keygen", "-o", tmp .. "/key" .. i })
  keys[i] = sh({ "age-keygen", "-y", tmp .. "/key" .. i })
end
-- Two recipients on one line: both must be able to read what is saved.
put(
  repo .. "/mate.yaml",
  ("target_base: %s\nsources: [app]\nage:\n  identity: %s\n  recipients: [%s, %s]\n"):format(
    home,
    tmp .. "/key1",
    keys[1],
    keys[2]
  )
)

vim.o.undofile = true
vim.o.undodir = tmp .. "/undo"
vim.fn.mkdir(vim.o.undodir, "p")
vim.opt.runtimepath:prepend(root)
vim.cmd("filetype on")
vim.cmd("runtime plugin/statemate.lua")

local messages = {}
vim.notify = function(msg)
  table.insert(messages, msg)
end
local function said(text)
  local found = vim.wait(5000, function()
    return table.concat(messages, "\n"):find(text, 1, true) ~= nil
  end, 10)
  assert(found, ("no message with %q in %s"):format(text, vim.inspect(messages)))
end
local function edit(path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
end
local function lines()
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end
local function name()
  return vim.api.nvim_buf_get_name(0)
end

local tests = {}
local function test(title, fn)
  table.insert(tests, { title, fn })
end

test("detects the filetype without the attributes", function()
  put(src_dir .. "/a.json#profile:work#tmpl", "{}\n")
  edit(src_dir .. "/a.json#profile:work#tmpl")
  eq("json", vim.bo.filetype)
end)

test("offers the source of a target", function()
  put(src_dir .. "/b.conf#tmpl", "source\n")
  put(target_dir .. "/b.conf", "target\n")
  local pick = 2
  vim.ui.select = function(items, _, done)
    done(items[pick])
  end
  edit(target_dir .. "/b.conf")
  said("will overwrite it")
  eq(target_dir .. "/b.conf", name())
  pick = 1
  vim.cmd("edit!")
  said("editing source b.conf#tmpl (template")
  eq(src_dir .. "/b.conf#tmpl", name())
end)

test("round-trips an #enc file for every recipient", function()
  local path = src_dir .. "/c.json#enc#perm:600"
  edit(path)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { '{"a": 1}\r', "", "é" })
  vim.cmd("write")
  said("encrypted c.json")
  eq(false, vim.bo.modified)
  assert(get(path):find("^%-%-%-%-%-BEGIN AGE"), "not armored ciphertext")
  for i = 1, 2 do
    local res = vim.system({ "age", "-d", "-i", tmp .. "/key" .. i, path }):wait()
    eq('{"a": 1}\r\n\né\n', res.stdout)
  end

  vim.cmd("bwipeout")
  edit(path)
  eq({ '{"a": 1}\r', "", "é" }, lines())
  eq("json", vim.bo.filetype)
  eq({ false, false, false }, { vim.bo.modified, vim.bo.swapfile, vim.bo.undofile })
  vim.cmd("silent! undo")
  eq(3, #lines())
end)

test("never overwrites an #enc file it could not decrypt", function()
  local path = src_dir .. "/d.conf#enc"
  local broken = "-----BEGIN AGE ENCRYPTED FILE-----\nbroken\n-----END AGE ENCRYPTED FILE-----\n"
  put(path, broken)
  edit(path)
  said("could not decrypt d.conf#enc")
  vim.cmd("write!")
  said("was not decrypted; not written")
  eq(broken, get(path))
  vim.fn.delete(path)
end)

test("keeps the buffer modified and the file intact when encryption fails", function()
  local path = src_dir .. "/c.json#enc#perm:600"
  local before = get(path)
  edit(path)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "new" })
  local config = get(repo .. "/mate.yaml")
  put(repo .. "/mate.yaml", ("target_base: %s\nsources: [app]\n"):format(home))
  vim.cmd("write")
  put(repo .. "/mate.yaml", config)
  said("encryption failed")
  eq(true, vim.bo.modified)
  eq(before, get(path))
end)

test("never writes part of a buffer to an #enc file", function()
  local path = src_dir .. "/j.conf#enc"
  local before = sh({ "sh", "-c", 'echo secret | age -a -r "$1"', "sh", keys[1] })
  put(path, before)
  local function refused(from)
    edit(from)
    for _, cmd in ipairs({ "2,3write! %s", "write >> %s", "2,3write >> %s" }) do
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
      messages = {}
      vim.cmd(cmd:format(vim.fn.fnameescape(path)))
      said("only a whole buffer")
      eq(before, get(path))
      eq(true, vim.bo.modified)
    end
  end
  refused(src_dir .. "/part.conf")
  vim.cmd("2,3write " .. vim.fn.fnameescape(src_dir .. "/new.conf#enc"))
  eq(nil, get(src_dir .. "/new.conf#enc"))
  vim.cmd("bwipeout!")
  refused(path)
  vim.cmd("bwipeout!")
end)

test("refuses to overwrite an #enc file that changed on disk", function()
  local path = src_dir .. "/h.conf#enc"
  edit(path)
  for _, text in ipairs({ "one", "two" }) do
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
    vim.cmd("write")
    eq(false, vim.bo.modified)
  end
  local other = sh({ "sh", "-c", 'echo other | age -a -r "$1"', "sh", keys[1] }) .. "\n"
  put(path, other)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "three" })
  vim.cmd("write")
  said("changed on disk")
  eq(true, vim.bo.modified)
  eq(other, get(path))

  vim.cmd("edit!")
  eq({ "other" }, lines())
  put(path, other .. "\n")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "three" })
  vim.cmd("write!")
  eq(false, vim.bo.modified)
  eq("three", sh({ "mate", "cat", path }))
  vim.cmd("saveas " .. vim.fn.fnameescape(src_dir .. "/i.conf#enc"))
  eq("three", sh({ "mate", "cat", src_dir .. "/i.conf#enc" }))
end)

test("encrypts and decrypts from the source, and the buffer follows", function()
  local path = src_dir .. "/e.conf#tmpl"
  put(path, "one\n")
  edit(path)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "two" })
  vim.cmd("Mate encrypt")
  said("unsaved changes")
  vim.cmd("write")
  local undo = vim.fn.undofile(path)
  eq(1, vim.fn.filereadable(undo))

  vim.cmd("Mate encrypt")
  eq(path .. "#enc", name())
  eq({ "two" }, lines())
  eq({ nil, 0, 0 }, { get(path), vim.fn.filereadable(undo), vim.fn.bufexists(path) })
  assert(not get(path .. "#enc"):find("two"), "plaintext in the #enc file")

  vim.cmd("Mate decrypt")
  eq(path, name())
  eq("two\n", get(path))
end)

test("changes attributes from the target, and an open source follows", function()
  vim.ui.select = function() end
  put(src_dir .. "/f.conf", "x\n")
  put(target_dir .. "/f.conf", "x\n")
  edit(src_dir .. "/f.conf")
  vim.cmd("split")
  edit(target_dir .. "/f.conf")
  vim.cmd("Mate attr +import +perm:600")
  eq(target_dir .. "/f.conf", name())
  eq("x\n", get(src_dir .. "/f.conf#import#perm:600"))
  vim.cmd("wincmd p")
  eq(src_dir .. "/f.conf#import#perm:600", name())
  vim.cmd("Mate attr +perm:644 -import")
  eq(src_dir .. "/f.conf#perm:644", name())
  vim.cmd("Mate attr -perm")
  eq(src_dir .. "/f.conf", name())
  vim.cmd("only")
end)

test("undoes an attribute mate rejects", function()
  edit(src_dir .. "/f.conf")
  vim.cmd("Mate attr +bogus")
  said("unknown attribute #bogus")
  eq("x\n", get(src_dir .. "/f.conf"))
  vim.cmd("Mate attr +enc")
  said("use :Mate encrypt")
end)

test("adds an unmanaged file", function()
  put(target_dir .. "/g.conf", "g\n")
  edit(target_dir .. "/g.conf")
  vim.cmd("Mate forget")
  said("no tracked files match")
  vim.cmd("Mate apply")
  said("g.conf is not managed by mate")
  vim.cmd("Mate add --source app")
  assert(vim.wait(5000, function()
    return get(src_dir .. "/g.conf") == "g\n"
  end, 10))
  vim.cmd("only! | stopinsert")
end)

test("applies and forgets only this file, and reports a failed apply", function()
  local path = vim.env.PATH
  local fake = [[#!/bin/sh
case "$1" in apply | forget) ;; *) exec %s "$@" ;; esac
echo "$@" >%s/ran
[ "$1" = forget ]
]]
  put(tmp .. "/bin/mate", fake:format(vim.fn.exepath("mate"), tmp))
  sh({ "chmod", "+x", tmp .. "/bin/mate" })
  vim.env.PATH = tmp .. "/bin:" .. path
  edit(target_dir .. "/f.conf")
  vim.cmd("Mate apply")
  said("mate apply failed (exit 1)")
  eq("apply " .. src_dir .. "/f.conf\n", get(tmp .. "/ran"))
  vim.cmd("only! | stopinsert")
  edit(src_dir .. "/f.conf")
  vim.cmd("Mate forget")
  said("tracks it again unless you delete")
  eq("forget " .. target_dir .. "/f.conf\n", get(tmp .. "/ran"))
  vim.env.PATH = path
end)

test("leaves ordinary files alone without mate", function()
  local path = vim.env.PATH
  local file = src_dir .. "/c.json#enc#perm:600"
  local before = get(file)
  vim.cmd("silent! %bwipeout!")
  vim.env.PATH = tmp .. "/none"
  edit(target_dir .. "/f.conf")
  eq({ "x" }, lines())
  eq({}, messages)
  vim.cmd("Mate encrypt")
  said("mate not found")
  edit(file)
  said("could not decrypt")
  vim.cmd("write!")
  eq(before, get(file))
  vim.env.PATH = path
end)

local failed = 0
for _, t in ipairs(tests) do
  messages = {}
  local ok, err = xpcall(t[2], debug.traceback)
  failed = failed + (ok and 0 or 1)
  io.write((ok and "ok   " or "FAIL ") .. t[1] .. (ok and "" or "\n" .. err) .. "\n")
end
vim.fn.delete(tmp, "rf")
vim.cmd(failed == 0 and "qall!" or "cquit 1")
