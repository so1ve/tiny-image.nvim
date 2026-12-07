local Buffer = require("tiny-image.buffer")
local Cli = require("tiny-image.cli")
local Config = require("tiny-image.config")
local Doc = require("tiny-image.doc")
local Format = require("tiny-image.format")
local Picker = require("tiny-image.picker")
local Renderer = require("tiny-image.renderer")

local M = {}

local commands_created = false

local function setup_commands()
  if commands_created then
    return
  end
  commands_created = true

  vim.api.nvim_create_user_command("TinyImageHover", function()
    Doc.hover()
  end, { desc = "Preview image or math block at cursor in a float" })

  vim.api.nvim_create_user_command("TinyImagePreview", function(args)
    local target = args.args ~= "" and args.args or nil
    Buffer.preview(target and { src = target } or {})
  end, { nargs = "?", complete = "file", desc = "Toggle live preview for current image/SVG or preview a file" })

  vim.api.nvim_create_user_command("TinyImageToggle", function()
    local enabled = Doc.toggle_inline()
    vim.notify("tiny-image: inline doc rendering " .. (enabled and "enabled" or "disabled"), vim.log.levels.INFO)
  end, { desc = "Toggle inline document image rendering" })

  vim.api.nvim_create_user_command("TinyImageOpen", function(args)
    local target = args.args ~= "" and args.args or nil
    Buffer.open_external(target)
  end, { nargs = "?", complete = "file", desc = "Open current image in external viewer" })

  vim.api.nvim_create_user_command("TinyImageDiff", function()
    Buffer.diff_images()
  end, { desc = "Compare two side-by-side images" })

  vim.api.nvim_create_user_command("TinyImageClearCache", function()
    Renderer.clean_all()
    Format.clear_cache()
    vim.notify("tiny-image: cache cleared", vim.log.levels.INFO)
  end, { desc = "Clear tiny-image conversion cache" })

  vim.api.nvim_create_user_command("TinyImageBuild", function()
    Cli.build()
  end, { desc = "Build tiny-image-cli locally with Cargo" })

  vim.api.nvim_create_user_command("TinyImageDownload", function()
    Cli.download()
  end, { desc = "Download prebuilt tiny-image-cli binary" })
end

function M.setup(opts)
  Config.setup(opts)
  Renderer.setup()
  Buffer.setup()
  Doc.setup()
  Picker.setup()
  setup_commands()
end

function M.attach(buf, opts)
  return Buffer.attach(buf or vim.api.nvim_get_current_buf(), opts)
end

function M.hover(buf)
  return Doc.hover(buf)
end

function M.preview(opts)
  return Buffer.preview(opts)
end

function M.toggle_inline(buf)
  return Doc.toggle_inline(buf)
end

function M.open_external(path_or_buf)
  return Buffer.open_external(path_or_buf)
end

function M.diff(buf)
  return Buffer.diff_images(buf)
end

function M.clean(buf)
  if buf then
    Renderer.clean_buf(buf)
  else
    Renderer.clean_all()
  end
end

function M.clear_cache()
  Renderer.clean_all()
  Format.clear_cache()
end

function M.build(opts, cb)
  return Cli.build(opts, cb)
end

function M.download(opts, cb)
  return Cli.download(opts, cb)
end

return M
