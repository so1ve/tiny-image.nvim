local Buffer = require("tiny-image.buffer")
local Config = require("tiny-image.config")
local Renderer = require("tiny-image.renderer")
local Source = require("tiny-image.source")

local M = {}

local patched = false

local function item_path(ctx)
  local ok, util = pcall(require, "snacks.picker.util")
  if ok and util and type(util.path) == "function" then
    return util.path(ctx.item)
  end
  return ctx.item and ctx.item.file or nil
end

function M.preview(ctx)
  local path = item_path(ctx)
  if not path then
    return false
  end
  local buf = ctx.preview:scratch()
  local title = (ctx.item and (ctx.item.preview_title or ctx.item.title)) or vim.fn.fnamemodify(path, ":t")
  ctx.preview:set_title(title)
  Buffer.attach(buf, {
    src = path,
    scratch = true,
    keys = false,
  })
  return true
end

function M.patch_snacks(preview_mod)
  if patched then
    return true
  end

  local mod = preview_mod
  if not mod then
    local ok, loaded = pcall(require, "snacks.picker.preview")
    if not ok or type(loaded) ~= "table" then
      return false
    end
    mod = loaded
  end

  if mod._tiny_image_patched then
    patched = true
    return true
  end

  local orig_file = mod.file
  mod._tiny_image_patched = true

  mod.image = function(ctx)
    return M.preview(ctx)
  end

  mod.file = function(ctx)
    local path = item_path(ctx)
    if path and not Source.is_virtual(path) and Config.supports_format(path) then
      return M.preview(ctx)
    end
    if ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf) then
      Renderer.clean_buf(ctx.buf)
    end
    return orig_file(ctx)
  end

  patched = true
  return true
end

function M.setup()
  if not (Config.options.integrations and Config.options.integrations.snacks_picker ~= false) then
    return
  end

  if M.patch_snacks() then
    return
  end

  local group = vim.api.nvim_create_augroup("tiny-image.picker", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "snacks_picker_list",
    once = true,
    callback = function()
      M.patch_snacks()
    end,
  })
end

return M
