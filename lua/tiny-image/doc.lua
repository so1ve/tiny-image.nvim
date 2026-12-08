local Config = require("tiny-image.config")
local Format = require("tiny-image.format")
local Renderer = require("tiny-image.renderer")
local Source = require("tiny-image.source")
local Terminal = require("tiny-image.terminal")
local uv = vim.uv

local M = {}

local attached_bufs = {}
local active_hover = nil

local function url_decode(str)
  return (str:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function clean_markdown_target(raw)
  local s = vim.trim(raw or "")
  if s:sub(1, 1) == "<" then
    local inside = s:match("^<([^>]+)>")
    if inside then
      return inside
    end
  end
  -- Strip optional title: `path/to/img.png "title"` or `'title'`
  local target = s:match("^(%S+)")
  return target or s
end

local function is_supported_ft(ft)
  for _, allowed in ipairs(Config.options.doc.filetypes or {}) do
    if allowed == ft then
      return true
    end
  end
  return false
end

function M.find_items(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return {}
  end

  local ft = vim.bo[buf].filetype
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local items = {}

  local in_fence = false
  local fence_char = nil
  local fence_len = 0
  local fence_lang = nil
  local fence_start = nil
  local fence_body = nil

  local in_math = false
  local math_kind = nil
  local math_end_pat = nil
  local math_start = nil
  local math_body = nil

  local doc_cfg = Config.options.doc or {}
  local math_enabled = doc_cfg.math and doc_cfg.math.enabled ~= false
  local mermaid_enabled = doc_cfg.mermaid and doc_cfg.mermaid.enabled ~= false

  for idx, line in ipairs(lines) do
    local row = idx - 1

    if in_fence then
      local close = line:match("^%s*(" .. fence_char .. "+)%s*$")
      if close and #close >= fence_len then
        if fence_lang == "mermaid" and mermaid_enabled and #fence_body > 0 then
          items[#items + 1] = {
            kind = "mermaid",
            content = table.concat(fence_body, "\n"),
            row = fence_start,
            col = 0,
            end_row = row,
            end_col = #line,
          }
        end
        in_fence = false
        fence_body = nil
      elseif fence_body then
        fence_body[#fence_body + 1] = line
      end
    elseif in_math then
      if line:match(math_end_pat) then
        if math_enabled and #math_body > 0 then
          items[#items + 1] = {
            kind = math_kind,
            content = table.concat(math_body, "\n"),
            row = math_start,
            col = 0,
            end_row = row,
            end_col = #line,
          }
        end
        in_math = false
        math_body = nil
      else
        math_body[#math_body + 1] = line
      end
    else
      -- Check fenced code block opening (markdown / org / etc.)
      local fchars, flang = line:match("^%s*([`~][`~][`~]+)%s*(%S*)")
      if fchars then
        in_fence = true
        fence_char = fchars:sub(1, 1)
        fence_len = #fchars
        fence_lang = (flang or ""):lower()
        fence_start = row
        fence_body = fence_lang == "mermaid" and {} or nil
      elseif math_enabled and line:match("^%s*%$%$%s*$") then
        in_math = true
        math_kind = "latex"
        math_end_pat = "^%s*%$%$%s*$"
        math_start = row
        math_body = {}
      elseif math_enabled and line:match("^%s*\\%[%s*$") then
        in_math = true
        math_kind = "latex"
        math_end_pat = "^%s*\\%]%s*$"
        math_start = row
        math_body = {}
      elseif math_enabled and ft == "typst" and line:match("^%s*%$%s*$") then
        in_math = true
        math_kind = "typst"
        math_end_pat = "^%s*%$%s*$"
        math_start = row
        math_body = {}
      else
        -- Single-line display math: $$ ... $$
        if math_enabled then
          local s, e, expr = line:find("%$%$(.-)%$%$")
          if s and expr and vim.trim(expr) ~= "" then
            items[#items + 1] = {
              kind = "latex",
              content = vim.trim(expr),
              row = row,
              col = s - 1,
              end_row = row,
              end_col = e,
            }
          end
        end

        -- Markdown images: ![alt](target)
        local pos = 1
        while true do
          local s, e, _, raw = line:find("!%[(.-)%]%((.-)%)", pos)
          if not s then
            break
          end
          local target = clean_markdown_target(raw)
          if target ~= "" then
            items[#items + 1] = {
              kind = "image",
              src = target,
              row = row,
              col = s - 1,
              end_row = row,
              end_col = e,
            }
          end
          pos = e + 1
        end

        -- Wiki-style images: ![[target]] or ![[target|size]]
        pos = 1
        while true do
          local s, e, raw = line:find("!%[%[(.-)%]%]", pos)
          if not s then
            break
          end
          local target = vim.trim((raw:match("^([^|]+)") or raw))
          if target ~= "" and Config.supports_format(target) then
            items[#items + 1] = {
              kind = "image",
              src = target,
              row = row,
              col = s - 1,
              end_row = row,
              end_col = e,
            }
          end
          pos = e + 1
        end

        -- HTML images: <img ... src="..." ...>
        pos = 1
        while true do
          local s, e, tag = line:find("(<[iI][mM][gG]%s+[^>]->)", pos)
          if not s then
            break
          end
          local src = tag:match('[sS][rR][cC]%s*=%s*"([^"]+)"') or tag:match("[sS][rR][cC]%s*=%s*'([^']+)'")
          if src and src ~= "" then
            items[#items + 1] = {
              kind = "image",
              src = vim.trim(src),
              row = row,
              col = s - 1,
              end_row = row,
              end_col = e,
            }
          end
          pos = e + 1
        end

        -- Typst images: #image("path") or image("path")
        if ft == "typst" then
          pos = 1
          while true do
            local s, e, src = line:find('#?image%(%s*"([^"]+)"', pos)
            if not s then
              break
            end
            items[#items + 1] = {
              kind = "image",
              src = src,
              row = row,
              col = s - 1,
              end_row = row,
              end_col = e,
            }
            pos = e + 1
          end
        end

        -- LaTeX images: \includegraphics[...]{path}
        if ft == "tex" or ft == "plaintex" or ft == "latex" then
          pos = 1
          while true do
            local s, e, src = line:find("\\includegraphics%b[]{([^}]+)}", pos)
            if not s then
              s, e, src = line:find("\\includegraphics{([^}]+)}", pos)
            end
            if not s then
              break
            end
            items[#items + 1] = {
              kind = "image",
              src = vim.trim(src),
              row = row,
              col = s - 1,
              end_row = row,
              end_col = e,
            }
            pos = e + 1
          end
        end
      end
    end
  end

  return items
end

function M.resolve_doc_path(buf, raw_src)
  local buf_path = vim.api.nvim_buf_get_name(buf)
  local resolver = Config.options.doc and Config.options.doc.resolve
  if type(resolver) == "function" then
    local custom = resolver(buf_path, raw_src)
    if custom then
      return custom
    end
  end

  local src = url_decode(raw_src)
  if src:match("^https?://") then
    return Config.options.doc.remote ~= false and src or nil
  end
  if src:match("^file://") then
    return vim.fs.normalize(vim.uri_to_fname(src))
  end

  if src:sub(1, 1) == "~" or src:sub(1, 1) == "/" then
    return vim.fs.normalize(vim.fn.expand(src))
  end

  local roots = {}
  if buf_path ~= "" then
    roots[#roots + 1] = vim.fs.dirname(buf_path)
  end
  roots[#roots + 1] = vim.fn.getcwd()

  local img_dirs = Config.options.doc.img_dirs or {}
  for _, root in ipairs(roots) do
    local direct = vim.fs.normalize(vim.fs.joinpath(root, src))
    if uv.fs_stat(direct) then
      return direct
    end
    for _, dir in ipairs(img_dirs) do
      local candidate = vim.fs.normalize(vim.fs.joinpath(root, dir, src))
      if uv.fs_stat(candidate) then
        return candidate
      end
    end
  end

  -- Fall back to buffer-relative path so error messages show the expected target.
  return vim.fs.normalize(vim.fs.joinpath(roots[1], src))
end

local function materialize_item(buf, item, cb)
  if item.kind == "mermaid" then
    Format.render_mermaid(item.content, cb)
    return
  end
  if item.kind == "latex" or item.kind == "typst" then
    Format.render_math(item.kind, item.content, cb)
    return
  end

  local resolved_ref = M.resolve_doc_path(buf, item.src)
  if not resolved_ref then
    cb("Remote images are disabled in doc config")
    return
  end

  Source.resolve(resolved_ref, { allow_http = Config.options.doc.remote ~= false }, function(resolved)
    if resolved.ignored then
      cb("Unsupported image source")
      return
    end
    if resolved.missing or resolved.err then
      cb(resolved.err or "Image not found")
      return
    end
    Format.ensure_png(resolved, {}, cb)
  end)
end

function M.item_at_cursor(buf, cursor)
  buf = buf or vim.api.nvim_get_current_buf()
  cursor = cursor or vim.api.nvim_win_get_cursor(0)
  local row = cursor[1] - 1
  local col = cursor[2]

  local items = M.find_items(buf)
  local line_match = nil
  for _, item in ipairs(items) do
    if row >= item.row and row <= item.end_row then
      if item.row == item.end_row then
        if col >= item.col and col <= item.end_col then
          return item
        end
        line_match = line_match or item
      else
        return item
      end
    end
  end
  return line_match
end

function M.close_hover()
  if not active_hover then
    return
  end
  local h = active_hover
  active_hover = nil
  if h.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, h.augroup)
  end
  if h.buf and vim.api.nvim_buf_is_valid(h.buf) then
    Renderer.clean_buf(h.buf)
  end
  if h.win and vim.api.nvim_win_is_valid(h.win) then
    pcall(vim.api.nvim_win_close, h.win, true)
  end
end

function M.hover(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  M.close_hover()

  local item = M.item_at_cursor(buf)
  if not item then
    vim.notify("tiny-image: no image or math block at cursor", vim.log.levels.INFO)
    return false
  end

  local source_win = vim.api.nvim_get_current_win()
  local float_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[float_buf].buftype = "nofile"
  vim.bo[float_buf].bufhidden = "wipe"
  vim.bo[float_buf].swapfile = false
  vim.bo[float_buf].modifiable = false

  local doc_cfg = Config.options.doc or {}
  local max_w = math.min(doc_cfg.max_width or 80, math.max(20, vim.o.columns - 4))
  local max_h = math.min(doc_cfg.max_height or 30, math.max(8, vim.o.lines - 4))

  local win = vim.api.nvim_open_win(float_buf, false, {
    relative = "cursor",
    row = 1,
    col = 0,
    width = math.min(max_w, 40),
    height = 3,
    style = "minimal",
    border = "rounded",
    focusable = false,
  })

  local augroup = vim.api.nvim_create_augroup("tiny-image.doc.hover", { clear = true })
  active_hover = { buf = float_buf, win = win, augroup = augroup, item = item }

  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter", "BufLeave", "WinLeave", "BufWipeout" }, {
    group = augroup,
    buffer = buf,
    once = true,
    callback = function()
      M.close_hover()
    end,
  })

  Renderer.set_status(float_buf, { "Loading..." }, "Comment")

  Terminal.detect(function()
    if not active_hover or active_hover.buf ~= float_buf or not vim.api.nvim_win_is_valid(win) then
      return
    end
    materialize_item(buf, item, function(err, asset)
      if not active_hover or active_hover.buf ~= float_buf or not vim.api.nvim_win_is_valid(win) then
        return
      end
      if err then
        local msg = "tiny-image: " .. tostring(err)
        local w = math.min(max_w, math.max(24, #msg + 2))
        pcall(vim.api.nvim_win_set_config, win, {
          relative = "cursor",
          win = source_win,
          row = 1,
          col = 0,
          width = w,
          height = 2,
        })
        Renderer.set_status(float_buf, { msg }, "WarningMsg")
        return
      end

      local cols, rows = Format.fit_cells(asset.width, asset.height, max_w, max_h, "fit")
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "cursor",
        win = source_win,
        row = 1,
        col = 0,
        width = math.max(1, cols),
        height = math.max(1, rows),
      })
      Renderer.place(float_buf, asset, {
        label = item.src or item.kind,
        max_width = cols,
        max_height = rows,
        auto_resize = false,
      })
    end)
  end)

  return true
end

function M.render_inline(buf)
  local state = attached_bufs[buf]
  if not state or not state.inline or not vim.api.nvim_buf_is_valid(buf) then
    return
  end

  state.gen = state.gen + 1
  local gen = state.gen

  Renderer.clean_buf(buf)
  local items = M.find_items(buf)
  if #items == 0 then
    return
  end

  local doc_cfg = Config.options.doc or {}
  local max_w = doc_cfg.max_width or 80
  local max_h = doc_cfg.max_height or 30

  Terminal.detect(function()
    local cur = attached_bufs[buf]
    if not cur or cur.gen ~= gen or not cur.inline or not vim.api.nvim_buf_is_valid(buf) then
      return
    end

    for _, item in ipairs(items) do
      materialize_item(buf, item, function(err, asset)
        local latest = attached_bufs[buf]
        if err or not latest or latest.gen ~= gen or not latest.inline or not vim.api.nvim_buf_is_valid(buf) then
          return
        end
        local is_math = item.kind == "latex" or item.kind == "typst"
        Renderer.place(buf, asset, {
          inline = true,
          row = item.end_row,
          range = { item.row, item.col, item.end_row, item.end_col },
          conceal = is_math and doc_cfg.conceal_math ~= false,
          max_width = max_w,
          max_height = max_h,
          label = item.src or item.kind,
        })
      end)
    end
  end)
end

function M.detach_buf(buf)
  local state = attached_bufs[buf]
  if not state then
    return
  end
  if state.timer and not state.timer:is_closing() then
    state.timer:stop()
    state.timer:close()
  end
  if state.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
  end
  attached_bufs[buf] = nil
  Renderer.clean_buf(buf)
end

function M.attach_buf(buf, opts)
  opts = opts or {}
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  if attached_bufs[buf] then
    if opts.inline ~= nil then
      attached_bufs[buf].inline = opts.inline
      if opts.inline then
        M.render_inline(buf)
      else
        Renderer.clean_buf(buf)
      end
    end
    return true
  end

  local augroup = vim.api.nvim_create_augroup("tiny-image.doc." .. buf, { clear = true })
  local timer = assert(uv.new_timer())
  local inline = opts.inline
  if inline == nil then
    inline = Config.options.doc and Config.options.doc.inline ~= false
  end

  attached_bufs[buf] = {
    inline = inline,
    gen = 0,
    augroup = augroup,
    timer = timer,
  }

  local function schedule_update()
    local state = attached_bufs[buf]
    if not state or not state.inline then
      return
    end
    state.timer:stop()
    state.timer:start(150, 0, function()
      vim.schedule(function()
        M.render_inline(buf)
      end)
    end)
  end

  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave", "BufWritePost" }, {
    group = augroup,
    buffer = buf,
    callback = schedule_update,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = augroup,
    buffer = buf,
    callback = function()
      M.detach_buf(buf)
    end,
  })

  if inline then
    M.render_inline(buf)
  end
  return true
end

function M.toggle_inline(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local state = attached_bufs[buf]
  if not state then
    M.attach_buf(buf, { inline = true })
    return true
  end
  state.inline = not state.inline
  if state.inline then
    M.render_inline(buf)
  else
    Renderer.clean_buf(buf)
  end
  return state.inline
end

function M.setup()
  if not (Config.options.doc and Config.options.doc.enabled ~= false) then
    return
  end

  local group = vim.api.nvim_create_augroup("tiny-image.doc", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    callback = function(ev)
      if vim.bo[ev.buf].buftype ~= "" then
        return
      end
      if not is_supported_ft(vim.bo[ev.buf].filetype) then
        return
      end
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(ev.buf) then
          M.attach_buf(ev.buf)
        end
      end)
    end,
  })
end

return M
