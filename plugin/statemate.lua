if vim.g.loaded_statemate then
  return
end
vim.g.loaded_statemate = true

local group = vim.api.nvim_create_augroup("statemate", { clear = true })

-- These patterns hold no "/", so they match the file name only: a "#" in a parent directory does not count.
local ENC = { "*#enc", "*#enc#*" }

vim.api.nvim_create_autocmd("BufReadPost", {
  group = group,
  callback = function(args)
    require("statemate").offer_source(args.buf)
  end,
  desc = "statemate: offer the source file when a deployed file is opened",
})

vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
  group = group,
  pattern = "*#*",
  callback = function(args)
    require("statemate").detect_filetype(args.buf)
  end,
  desc = "statemate: detect the filetype from the name without attributes",
})

vim.api.nvim_create_autocmd("BufReadCmd", {
  group = group,
  pattern = ENC,
  callback = function(args)
    require("statemate").read_encrypted(args.buf, args.file)
  end,
  desc = "statemate: decrypt an #enc file on read",
})

vim.api.nvim_create_autocmd("BufWriteCmd", {
  group = group,
  pattern = ENC,
  callback = function(args)
    require("statemate").write_encrypted(args.buf, args.file)
  end,
  desc = "statemate: encrypt an #enc file on write",
})

vim.api.nvim_create_autocmd({ "FileWriteCmd", "FileAppendCmd" }, {
  group = group,
  pattern = ENC,
  callback = function(args)
    require("statemate").refuse_partial(args.file)
  end,
  desc = "statemate: refuse to write part of a buffer to an #enc file",
})

vim.api.nvim_create_user_command("Mate", function(cmd)
  require("statemate").command(cmd.fargs)
end, {
  nargs = "+",
  complete = function(lead, line)
    return require("statemate").complete(lead, line)
  end,
  desc = "Manage the current file with statemate",
})
