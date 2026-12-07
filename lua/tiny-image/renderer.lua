local bit = require("bit")
local Config = require("tiny-image.config")
local Format = require("tiny-image.format")
local Terminal = require("tiny-image.terminal")
local uv = vim.uv

local M = {}

local NS = vim.api.nvim_create_namespace("tiny-image")
local STATUS_NS = vim.api.nvim_create_namespace("tiny-image.status")
M.ns = NS

local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)
-- Official Kitty Unicode Placeholder row/column diacritics table (297 entries).
-- stylua: ignore
local DIACRITICS = vim.split(
  "0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244",
  ","
)

local POSITIONS = setmetatable({}, {
  __index = function(t, k)
    local hex = DIACRITICS[k]
    if not hex then
      return ""
    end
    local ch = vim.fn.nr2char(tonumber(hex, 16))
    rawset(t, k, ch)
    return ch
  end,
})

local NVIM_ID_BITS = 10
local nvim_prefix = nil
local next_img_seq = 32
local next_placement_id = 1

local images_by_key = {}
local lru_list = {}
local lru_bytes = 0
local placements_by_buf = {}

local function alloc_image_id()
  if not nvim_prefix then
    local pid = vim.fn.getpid()
    nvim_prefix = bit.band(bit.bxor(pid, bit.rshift(pid, 5), bit.rshift(pid, NVIM_ID_BITS)), 0x3FF)
  end
  next_img_seq = next_img_seq + 1
  if next_img_seq >= bit.lshift(1, 24 - NVIM_ID_BITS) then
    next_img_seq = 32
  end
  return bit.bor(bit.lshift(nvim_prefix, 24 - NVIM_ID_BITS), next_img_seq)
end

local function alloc_placement_id()
  next_placement_id = next_placement_id + 1
  if next_placement_id > 0xFFFFFF then
    next_placement_id = 1
  end
  return next_placement_id
end

local function touch_lru(img)
  local now = uv.hrtime()
  for i, entry in ipairs(lru_list) do
    if entry.img == img then
      entry.used = now
      table.remove(lru_list, i)
      lru_list[#lru_list + 1] = entry
      return
    end
  end

  local limit = Config.options.max_lru_bytes or (200 * 1024 * 1024)
  while lru_bytes + img.rgba_bytes > limit and #lru_list > 0 do
    local victim = table.remove(lru_list, 1).img
    if victim ~= img then
      if victim.sent then
        Terminal.delete_image(victim.id)
        victim.sent = false
      end
      lru_bytes = math.max(0, lru_bytes - victim.rgba_bytes)
      images_by_key[victim.key] = nil
    end
  end

  lru_bytes = lru_bytes + img.rgba_bytes
  lru_list[#lru_list + 1] = { img = img, used = now }
end

local function get_or_create_image(asset)
  local key = asset.cache_key or asset.png
  local existing = images_by_key[key]
  if existing and existing.png == asset.png then
    return existing
  end

  local img = {
    id = alloc_image_id(),
    key = key,
    png = asset.png,
    width = asset.width,
    height = asset.height,
    source_format = asset.source_format or asset.format or "png",
    size = asset.size or 0,
    rgba_bytes = (asset.width * 4 + 1) * asset.height,
    sent = false,
  }
  images_by_key[key] = img
  return img
end

local function ensure_transmitted(img)
  if img.sent then
    touch_lru(img)
    return true
  end
  local env = Terminal.env()
  local ok = Terminal.transmit_png(img.id, img.png, env.remote)
  if ok then
    img.sent = true
    touch_lru(img)
  end
  return ok
end

function M.build_grid(cols, rows)
  local clamped_rows = math.min(#DIACRITICS, math.max(1, rows))
  local clamped_cols = math.min(#DIACRITICS, math.max(1, cols))
  local lines = {}
  for r = 1, clamped_rows do
    local row_diacritic = POSITIONS[r]
    local cells = {}
    for c = 1, clamped_cols do
      cells[#cells + 1] = PLACEHOLDER .. row_diacritic .. POSITIONS[c]
    end
    lines[r] = table.concat(cells)
  end
  return lines
end

function M.set_status(buf, lines, hl)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, STATUS_NS, 0, -1)
  if not lines or #lines == 0 then
    return
  end
  local group = hl or "Comment"
  local virt_lines = {}
  for _, line in ipairs(lines) do
    virt_lines[#virt_lines + 1] = { { line, group } }
  end
  vim.api.nvim_buf_set_extmark(buf, STATUS_NS, 0, 0, {
    virt_lines = virt_lines,
    virt_lines_above = false,
    undo_restore = false,
    strict = false,
  })
end

function M.clear_status(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, STATUS_NS, 0, -1)
  end
end

local Placement = {}
Placement.__index = Placement

local function visible_wins(buf)
  local wins = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      wins[#wins + 1] = win
    end
  end
  return wins
end

function Placement:clear_extmarks()
  if vim.api.nvim_buf_is_valid(self.buf) then
    for _, eid in ipairs(self.eids) do
      pcall(vim.api.nvim_buf_del_extmark, self.buf, NS, eid)
    end
  end
  self.eids = {}
end

function Placement:compute_bounds()
  local wins = visible_wins(self.buf)
  local max_w = self.opts.max_width or vim.o.columns
  local max_h = self.opts.max_height or math.max(1, vim.o.lines - 2)

  if #wins > 0 then
    local win_w, win_h = math.huge, math.huge
    for _, win in ipairs(wins) do
      local info = vim.fn.getwininfo(win)[1]
      local textoff = info and info.textoff or 0
      local w = math.max(1, vim.api.nvim_win_get_width(win) - textoff)
      local h = math.max(1, vim.api.nvim_win_get_height(win) - (self.show_info and 2 or 0))
      win_w = math.min(win_w, w)
      win_h = math.min(win_h, h)
    end
    if self.opts.max_width then
      max_w = math.min(win_w, self.opts.max_width)
    else
      max_w = win_w
    end
    if self.opts.max_height then
      max_h = math.min(win_h, self.opts.max_height)
    else
      max_h = win_h
    end
  end

  local cols, rows, pct = Format.fit_cells(self.img.width, self.img.height, max_w, max_h, self.zoom)
  return cols, rows, pct, wins
end

function Placement:info_line(pct)
  local label = self.opts.label or vim.fs.basename(self.img.png)
  local fmt = (self.img.source_format or "png"):upper()
  local zoom_desc
  if self.zoom == "fit" or self.zoom == nil then
    zoom_desc = string.format("fit (%d%%)", pct)
  elseif self.zoom == "actual" then
    zoom_desc = "1:1 (100%)"
  else
    zoom_desc = string.format("%d%%", math.floor(self.zoom * 100 + 0.5))
  end
  return string.format(
    " %s  ·  %dx%d  ·  %s  ·  %s  ·  %s",
    label,
    self.img.width,
    self.img.height,
    fmt,
    Format.format_bytes(self.img.size),
    zoom_desc
  )
end

function Placement:render(force)
  if self.closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end

  local env = Terminal.env()
  if not env.supported then
    self:clear_extmarks()
    M.set_status(self.buf, {
      "Terminal does not advertise Kitty Graphics Protocol support.",
      "Press `o` to open in an external viewer, or run `:checkhealth tiny-image`.",
    }, "WarningMsg")
    return
  end

  local wins = visible_wins(self.buf)
  if not self.opts.inline then
    for _, win in ipairs(wins) do
      for opt, val in pairs(Config.options.wo or {}) do
        pcall(vim.api.nvim_set_option_value, opt, val, { win = win, scope = "local" })
      end
    end
  end

  local cols, rows, pct
  cols, rows, pct, wins = self:compute_bounds()
  if not self.opts.inline and #wins == 0 and #vim.api.nvim_list_uis() > 0 then
    return
  end

  local state_key = string.format("%d:%d:%s:%s", cols, rows, tostring(self.show_info), tostring(self.opts.row or 0))
  if not force and self._last_state == state_key and self.img.sent then
    return
  end
  self._last_state = state_key

  M.clear_status(self.buf)
  ensure_transmitted(self.img)

  if env.placeholders then
    Terminal.place_virtual(self.img.id, self.id, cols, rows)

    local hl = "TinyImagePlacement" .. self.id
    vim.api.nvim_set_hl(0, hl, {
      fg = self.img.id,
      sp = self.id,
      bg = "NONE",
      nocombine = true,
    })

    local grid = M.build_grid(cols, rows)
    self:clear_extmarks()

    local line_count = vim.api.nvim_buf_line_count(self.buf)
    if self.opts.inline then
      local row = math.min(math.max(0, self.opts.row or 0), math.max(0, line_count - 1))
      local virt_lines = {}
      for _, row_str in ipairs(grid) do
        virt_lines[#virt_lines + 1] = { { row_str, hl } }
      end
      local ext = {
        virt_lines = virt_lines,
        virt_lines_above = false,
        undo_restore = false,
        strict = false,
      }
      if self.opts.conceal and self.opts.range then
        local r = self.opts.range
        ext.end_row = math.min(r[3], math.max(0, line_count - 1))
        ext.end_col = r[4]
        ext.conceal = ""
        row = math.min(math.max(0, r[1]), math.max(0, line_count - 1))
        self.eids[#self.eids + 1] = vim.api.nvim_buf_set_extmark(self.buf, NS, row, r[2], ext)
      else
        self.eids[#self.eids + 1] = vim.api.nvim_buf_set_extmark(self.buf, NS, row, 0, ext)
      end
    else
      local virt_lines = {}
      for i = 2, #grid do
        virt_lines[#virt_lines + 1] = { { grid[i], hl } }
      end
      if self.show_info then
        virt_lines[#virt_lines + 1] = { { "" } }
        virt_lines[#virt_lines + 1] = { { self:info_line(pct), "TinyImageInfo" } }
      end

      self.eids[#self.eids + 1] = vim.api.nvim_buf_set_extmark(self.buf, NS, 0, 0, {
        virt_text = { { grid[1], hl } },
        virt_text_pos = "overlay",
        virt_text_hide = false,
        virt_lines = #virt_lines > 0 and virt_lines or nil,
        undo_restore = false,
        strict = false,
      })

      for _, win in ipairs(wins) do
        pcall(vim.api.nvim_win_call, win, function()
          vim.fn.winrestview({ topline = 1, lnum = 1, col = 0, leftcol = 0 })
        end)
      end
    end
  else
    -- Fallback direct placement (e.g., WezTerm without Unicode Placeholders).
    self:clear_extmarks()
    for _, win in ipairs(wins) do
      local pos = vim.api.nvim_win_get_position(win)
      local cfg = vim.api.nvim_win_get_config(win)
      local border_top = (cfg.border and cfg.border ~= "none") and 1 or 0
      local border_left = (cfg.border and cfg.border ~= "none") and 1 or 0
      Terminal.place_direct(self.img.id, self.id, pos[1] + 1 + border_top, pos[2] + 1 + border_left, cols, rows)
    end
    if self.show_info and not self.opts.inline then
      M.set_status(self.buf, { self:info_line(pct) }, "TinyImageInfo")
    end
  end

  self.cols = cols
  self.rows = rows
  self.pct = pct
end

function Placement:set_zoom(zoom)
  self.zoom = zoom
  self:render(true)
end

function Placement:zoom_by(factor)
  local current
  if type(self.zoom) == "number" then
    current = self.zoom
  elseif self.zoom == "actual" then
    current = 1.0
  else
    current = (self.pct or 100) / 100
  end
  local next_zoom = math.max(0.1, math.min(8.0, current * factor))
  self:set_zoom(next_zoom)
end

function Placement:toggle_info()
  self.show_info = not self.show_info
  self:render(true)
end

function Placement:close()
  if self.closed then
    return
  end
  self.closed = true

  if self._resize_timer and not self._resize_timer:is_closing() then
    self._resize_timer:stop()
    self._resize_timer:close()
  end
  if self.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
    self.augroup = nil
  end

  self:clear_extmarks()
  if self.img and self.img.sent then
    Terminal.delete_placement(self.img.id, self.id)
  end

  local list = placements_by_buf[self.buf]
  if list then
    list[self.id] = nil
    if not next(list) then
      placements_by_buf[self.buf] = nil
    end
  end
end

function M.place(buf, asset, opts)
  opts = opts or {}
  local img = get_or_create_image(asset)
  local self = setmetatable({
    id = alloc_placement_id(),
    buf = buf,
    img = img,
    opts = opts,
    zoom = opts.zoom or "fit",
    show_info = opts.show_info == true,
    eids = {},
    closed = false,
  }, Placement)

  placements_by_buf[buf] = placements_by_buf[buf] or {}
  placements_by_buf[buf][self.id] = self

  if opts.auto_resize ~= false then
    self.augroup = vim.api.nvim_create_augroup("tiny-image.placement." .. self.id, { clear = true })
    local function schedule_render()
      if self.closed then
        return
      end
      if not self._resize_timer then
        self._resize_timer = assert(uv.new_timer())
      end
      self._resize_timer:stop()
      self._resize_timer:start(20, 0, function()
        vim.schedule(function()
          if not self.closed then
            self:render(false)
          end
        end)
      end)
    end

    vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
      group = self.augroup,
      buffer = buf,
      callback = schedule_render,
    })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
      group = self.augroup,
      callback = schedule_render,
    })
  end

  self:render(true)
  return self
end

function M.get_for_buf(buf)
  local map = placements_by_buf[buf]
  if not map then
    return {}
  end
  local list = {}
  for _, p in pairs(map) do
    list[#list + 1] = p
  end
  return list
end

function M.clean_buf(buf)
  local map = placements_by_buf[buf]
  if map then
    for _, p in ipairs(vim.tbl_values(map)) do
      p:close()
    end
  end
  M.clear_status(buf)
end

function M.clean_all()
  for _, buf in ipairs(vim.tbl_keys(placements_by_buf)) do
    M.clean_buf(buf)
  end
  for _, img in pairs(images_by_key) do
    if img.sent then
      Terminal.delete_image(img.id)
      img.sent = false
    end
  end
  images_by_key = {}
  lru_list = {}
  lru_bytes = 0
end

function M.setup()
  vim.api.nvim_set_hl(0, "TinyImageInfo", { link = "Comment", default = true })

  local group = vim.api.nvim_create_augroup("tiny-image.renderer", { clear = true })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = group,
    callback = function(ev)
      M.clean_buf(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("ExitPre", {
    group = group,
    once = true,
    callback = function()
      M.clean_all()
    end,
  })
end

return M
