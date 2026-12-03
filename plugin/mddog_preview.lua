if vim.g.loaded_mddog_preview then
  return
end
vim.g.loaded_mddog_preview = 1

local SUBCOMMANDS = {
  "start",
  "stop",
  "toggle",
  "refresh",
  "status",
  "focus",
  "stop_all",
}

vim.api.nvim_create_user_command("MddogPreview", function(opts)
  local mddog = require("mddog_preview")
  local arg = vim.trim(opts.args or "")
  local sub = arg == "" and "start" or arg

  if sub == "start" then
    mddog.start()
  elseif sub == "stop" then
    mddog.stop()
  elseif sub == "stop_all" then
    mddog.stop_all()
  elseif sub == "toggle" then
    mddog.toggle()
  elseif sub == "refresh" then
    mddog.refresh()
  elseif sub == "status" then
    mddog.status()
  elseif sub == "focus" then
    mddog.focus()
  else
    vim.notify(
      ("[mddog-preview] unknown subcommand %q (expected: %s)"):format(sub, table.concat(SUBCOMMANDS, ", ")),
      vim.log.levels.ERROR
    )
  end
end, {
  nargs = "?",
  desc = "Control mddog live Markdown preview in a terminal split",
  complete = function(arg_lead)
    return vim.tbl_filter(function(item)
      return vim.startswith(item, arg_lead)
    end, SUBCOMMANDS)
  end,
})
