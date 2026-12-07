local Cli = require("tiny-image.cli")
local Config = require("tiny-image.config")
local Format = require("tiny-image.format")
local Renderer = require("tiny-image.renderer")
local Source = require("tiny-image.source")
local Terminal = require("tiny-image.terminal")
local uv = vim.uv

local M = {}

local buf_state = {}
local attach_gen = {}
local live_previews = {}

local function next_gen(buf)
  attach_gen[buf] = (attach_gen[buf] or 0) + 1
  return attach_gen[buf]
end

local function safe_clear_lines(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local was_ro = vim.bo[buf].readonly
  local was_mod = vim.bo[buf].modifiable
  vim.bo[buf].readonly = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  vim.bo[buf].modified = false
  vim.bo[buf].modifiable = was_mod
  vim.bo[buf].readonly = was_ro
end

function M.open_external(path_or_buf)
  local path = path_or_buf
  if type(path_or_buf) == "number" or path_or_buf == nil then
    local buf = path_or_buf or vim.api.nvim_get_current_buf()
    local state = buf_state[buf]
    path = state and (state.resolved_path or state.png_path) or vim.api.nvim_buf_get_name(buf)
  end

  if not path or path == "" or not uv.fs_stat(path) then
    vim.notify("tiny-image: no local image file available to open", vim.log.levels.WARN)
    return false
  end

  local viewer = Config.resolve_viewer()
  if not viewer then
    vim.notify("tiny-image: no external image viewer found in PATH", vim.log.levels.WARN)
    return false
  end

  local cmd = vim.list_extend(vim.deepcopy(viewer), { path })
  vim.system(cmd, { detach = true })
  return true
end

local function find_diff_pair(current_buf)
  local cur_state = buf_state[current_buf]
  if not cur_state or not cur_state.asset then
    return nil
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local other = vim.api.nvim_win_get_buf(win)
    if other ~= current_buf and buf_state[other] and buf_state[other].asset then
      local a, b = buf_state[other], cur_state
      -- Prefer virtual/older revision on the left, local/newer on the right.
      if cur_state.kind ~= "local" and a.kind == "local" then
        a, b = cur_state, a
      end
      return a, b
    end
  end
  return nil
end

function M.diff_images(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local left, right = find_diff_pair(buf)
  if not left or not right then
    vim.notify("tiny-image: open two images side-by-side to compare them", vim.log.levels.INFO)
    return
  end

  local modes = {
    { name = "Right (New)", asset = right.asset, label = right.label },
    { name = "Left (Old)", asset = left.asset, label = left.label },
  }

  local function open_compare_float(diff_asset, metric)
    if diff_asset then
      table.insert(modes, 1, {
        name = metric and ("Diff (" .. metric .. " px changed)") or "Diff",
        asset = diff_asset,
        label = (left.label or "old") .. " vs " .. (right.label or "new"),
      })
    end

    local idx = 1
    local float_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[float_buf].buftype = "nofile"
    vim.bo[float_buf].bufhidden = "wipe"
    vim.bo[float_buf].swapfile = false
    vim.bo[float_buf].modifiable = false

    local width = math.max(20, math.floor(vim.o.columns * 0.8))
    local height = math.max(10, math.floor(vim.o.lines * 0.8))
    local win = vim.api.nvim_open_win(float_buf, true, {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((vim.o.lines - height) / 2),
      col = math.floor((vim.o.columns - width) / 2),
      border = "rounded",
      title = " tiny-image diff ",
      title_pos = "center",
      footer = " <Tab>/<Space>: switch  q: close ",
      footer_pos = "center",
    })

    local function show_current()
      if not vim.api.nvim_buf_is_valid(float_buf) or not vim.api.nvim_win_is_valid(win) then
        return
      end
      local entry = modes[idx]
      vim.api.nvim_win_set_config(win, {
        title = string.format(" %s [%d/%d] ", entry.name, idx, #modes),
        title_pos = "center",
      })
      Renderer.clean_buf(float_buf)
      Renderer.place(float_buf, entry.asset, {
        label = entry.label,
        show_info = true,
      })
    end

    local function cycle(step)
      idx = ((idx - 1 + step) % #modes) + 1
      show_current()
    end

    local function close()
      Renderer.clean_buf(float_buf)
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end
    end

    vim.keymap.set("n", "<Tab>", function()
      cycle(1)
    end, { buffer = float_buf, silent = true, desc = "Next diff view" })
    vim.keymap.set("n", "<Space>", function()
      cycle(1)
    end, { buffer = float_buf, silent = true, desc = "Next diff view" })
    vim.keymap.set("n", "<S-Tab>", function()
      cycle(-1)
    end, { buffer = float_buf, silent = true, desc = "Previous diff view" })
    vim.keymap.set("n", "q", close, { buffer = float_buf, silent = true, desc = "Close diff view" })
    vim.keymap.set("n", "<Esc>", close, { buffer = float_buf, silent = true, desc = "Close diff view" })

    show_current()
  end

  local cache_dir = Config.options.cache
  vim.fn.mkdir(cache_dir, "p")
  local digest = vim.fn.sha256((left.asset.png or "") .. "|" .. (right.asset.png or "")):sub(1, 20)
  local diff_png = vim.fs.joinpath(cache_dir, "diff-" .. digest .. ".png")

  local cli_bin = Cli.find()
  if cli_bin then
    local cmd = { cli_bin, "diff", left.asset.png, right.asset.png, diff_png }
    vim.system(cmd, { text = true }, function(res)
      vim.schedule(function()
        if res.code == 0 then
          local info = Format.inspect(diff_png)
          if info and info.format == "png" and info.width and info.height then
            local ok, meta = pcall(vim.json.decode, vim.trim(res.stdout or ""))
            local metric = ok and meta and meta.diff_pixels and tostring(meta.diff_pixels) or nil
            open_compare_float({
              png = diff_png,
              width = info.width,
              height = info.height,
              format = "png",
              source_format = "diff",
              size = info.size or 0,
              cache_key = "diff:" .. digest .. ":" .. tostring(uv.hrtime()),
            }, metric)
            return
          end
        end
        open_compare_float(nil, nil)
      end)
    end)
    return
  end

  local compare_cmd
  if vim.fn.executable("magick") == 1 then
    compare_cmd = { "magick", "compare", "-metric", "AE" }
  elseif vim.fn.executable("compare") == 1 then
    compare_cmd = { "compare", "-metric", "AE" }
  end

  if not compare_cmd then
    open_compare_float(nil, nil)
    return
  end

  local cmd = vim.list_extend(vim.deepcopy(compare_cmd), { left.asset.png, right.asset.png, diff_png })

  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      -- ImageMagick `compare` exits 0 when identical, 1 when images differ, 2 on error.
      if res.code == 0 or res.code == 1 then
        local info = Format.inspect(diff_png)
        if info and info.format == "png" and info.width and info.height then
          local metric = vim.trim((res.stderr or "") .. " " .. (res.stdout or "")):match("^(%d+)")
          open_compare_float({
            png = diff_png,
            width = info.width,
            height = info.height,
            format = "png",
            source_format = "diff",
            size = info.size or 0,
            cache_key = "diff:" .. digest .. ":" .. tostring(uv.hrtime()),
          }, metric)
          return
        end
      end
      open_compare_float(nil, nil)
    end)
  end)
end

local function bind_keys(buf)
  local keys = Config.options.keys
  if not keys or keys == false then
    return
  end

  local function map(lhs, fn, desc)
    if type(lhs) == "string" and lhs ~= "" then
      vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc })
    end
  end

  local function primary_placement()
    local list = Renderer.get_for_buf(buf)
    return list[1]
  end

  map(keys.zoom_in, function()
    local p = primary_placement()
    if p then
      p:zoom_by(1.25)
    end
  end, "Zoom in image")

  map("=", function()
    local p = primary_placement()
    if p then
      p:zoom_by(1.25)
    end
  end, "Zoom in image")

  map(keys.zoom_out, function()
    local p = primary_placement()
    if p then
      p:zoom_by(0.8)
    end
  end, "Zoom out image")

  map(keys.zoom_reset, function()
    local p = primary_placement()
    if p then
      p:set_zoom("fit")
    end
  end, "Fit image to window")

  map(keys.zoom_actual, function()
    local p = primary_placement()
    if p then
      p:set_zoom("actual")
    end
  end, "Actual 1:1 pixel size")

  map(keys.info, function()
    local p = primary_placement()
    if p then
      p:toggle_info()
    end
  end, "Toggle image info")

  map(keys.open_external, function()
    M.open_external(buf)
  end, "Open image in external viewer")

  map(keys.reload, function()
    local state = buf_state[buf]
    M.attach(buf, {
      src = state and state.src or nil,
      force = true,
      virtual = state and state.virtual or false,
      allow_http = state and state.allow_http or false,
      keys = state and state.keys ~= false,
    })
  end, "Reload image")

  map(keys.diff_compare, function()
    M.diff_images(buf)
  end, "Compare side-by-side images")
end

function M.attach(buf, opts)
  opts = opts or {}
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end

  local src = opts.src or vim.api.nvim_buf_get_name(buf)
  local info = Source.classify(src)
  if info.kind == "unknown" then
    return false
  end

  local gen = next_gen(buf)
  local keep_existing = opts.keep_existing == true and #Renderer.get_for_buf(buf) > 0
  if not keep_existing then
    Renderer.clean_buf(buf)
  end

  buf_state[buf] = {
    src = src,
    kind = info.kind,
    label = opts.label or info.label,
    virtual = opts.virtual == true,
    allow_http = opts.allow_http == true,
    keys = opts.keys ~= false,
  }

  if opts.virtual then
    -- Clear raw binary lines immediately (before codediff's scheduled diff pass)
    -- without triggering W10 or marking the buffer modified.
    safe_clear_lines(buf)
  elseif not opts.scratch then
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "unload"
    vim.bo[buf].swapfile = false
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = false
    vim.bo[buf].modified = false
    vim.bo[buf].filetype = "tiny-image"
    vim.b[buf].tiny_image = true
  end

  if opts.keys ~= false then
    bind_keys(buf)
  end

  if not keep_existing then
    Renderer.set_status(buf, { "Loading " .. (info.label or "image") .. "…" }, "Comment")
  end

  Terminal.detect(function()
    if not vim.api.nvim_buf_is_valid(buf) or attach_gen[buf] ~= gen then
      return
    end

    Source.resolve(src, { allow_http = opts.allow_http == true, force = opts.force == true }, function(resolved)
      if not vim.api.nvim_buf_is_valid(buf) or attach_gen[buf] ~= gen then
        return
      end

      if resolved.ignored then
        Renderer.clear_status(buf)
        return
      end

      if resolved.missing then
        Renderer.set_status(buf, { resolved.err or "Image not found" }, "Comment")
        return
      end

      if resolved.err then
        Renderer.set_status(buf, { "tiny-image: " .. resolved.err }, "ErrorMsg")
        return
      end

      buf_state[buf].resolved_path = resolved.path
      buf_state[buf].label = opts.label or resolved.label or info.label

      Format.ensure_png(resolved, { force = opts.force == true, page = opts.page }, function(err, asset)
        if not vim.api.nvim_buf_is_valid(buf) or attach_gen[buf] ~= gen then
          return
        end

        if err then
          if keep_existing then
            return
          end
          local lines = { "tiny-image: " .. err }
          if asset and asset.width and asset.height then
            lines[#lines + 1] = string.format(
              "Dimensions: %dx%d · Format: %s · Size: %s",
              asset.width,
              asset.height,
              (asset.source_format or "unknown"):upper(),
              Format.format_bytes(asset.size)
            )
          end
          if Config.resolve_viewer() then
            lines[#lines + 1] = "Press `o` to open in external viewer."
          end
          Renderer.set_status(buf, lines, "WarningMsg")
          return
        end

        if keep_existing then
          Renderer.clean_buf(buf)
        end
        buf_state[buf].png_path = asset.png
        buf_state[buf].asset = asset
        Renderer.place(buf, asset, {
          label = buf_state[buf].label,
          max_width = opts.max_width,
          max_height = opts.max_height,
          show_info = opts.show_info,
          zoom = opts.zoom,
          auto_resize = opts.auto_resize,
        })
      end)
    end)
  end)

  return true
end

function M.preview(opts)
  if type(opts) == "string" then
    opts = { src = opts }
  end
  opts = opts or {}

  local source_buf = opts.buf or vim.api.nvim_get_current_buf()
  local explicit_src = opts.src and opts.src ~= "" and opts.src or nil

  -- Toggle closed if a live preview for this source buffer is already open.
  if not explicit_src and live_previews[source_buf] then
    live_previews[source_buf].close()
    return nil
  end

  local src = explicit_src or vim.api.nvim_buf_get_name(source_buf)
  if src == "" then
    vim.notify("tiny-image: current buffer has no file path to preview", vim.log.levels.WARN)
    return nil
  end
  if not Config.supports_format(src) then
    vim.notify("tiny-image: unsupported image format: " .. vim.fs.basename(src), vim.log.levels.WARN)
    return nil
  end

  local source_win = vim.api.nvim_get_current_win()
  local preview_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[preview_buf].buftype = "nofile"
  vim.bo[preview_buf].bufhidden = "wipe"
  vim.bo[preview_buf].swapfile = false
  vim.bo[preview_buf].modifiable = false
  vim.bo[preview_buf].filetype = "tiny-image"

  local preview_win
  if opts.layout == "float" then
    local width = math.max(20, math.floor(vim.o.columns * 0.75))
    local height = math.max(10, math.floor(vim.o.lines * 0.75))
    preview_win = vim.api.nvim_open_win(preview_buf, true, {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((vim.o.lines - height) / 2),
      col = math.floor((vim.o.columns - width) / 2),
      border = "rounded",
      title = " " .. vim.fs.basename(src) .. " ",
      title_pos = "center",
    })
  else
    vim.cmd("botright vsplit")
    preview_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(preview_win, preview_buf)
    if not explicit_src and vim.api.nvim_win_is_valid(source_win) then
      vim.api.nvim_set_current_win(source_win)
    end
  end

  local live_timer = nil
  local live_tmp = nil

  local function cleanup_live_resources()
    if live_timer and not live_timer:is_closing() then
      live_timer:stop()
      live_timer:close()
    end
    live_timer = nil
    if live_tmp then
      pcall(uv.fs_unlink, live_tmp)
      live_tmp = nil
    end
  end

  local function close_preview()
    if live_previews[source_buf] and live_previews[source_buf].buf == preview_buf then
      local entry = live_previews[source_buf]
      live_previews[source_buf] = nil
      if entry.augroup then
        pcall(vim.api.nvim_del_augroup_by_id, entry.augroup)
      end
    end
    cleanup_live_resources()
    if vim.api.nvim_buf_is_valid(preview_buf) then
      Renderer.clean_buf(preview_buf)
    end
    if vim.api.nvim_win_is_valid(preview_win) then
      pcall(vim.api.nvim_win_close, preview_win, true)
    end
  end

  vim.keymap.set("n", "q", close_preview, { buffer = preview_buf, silent = true, nowait = true, desc = "Close image preview" })
  if opts.layout == "float" then
    vim.keymap.set("n", "<Esc>", close_preview, { buffer = preview_buf, silent = true, nowait = true, desc = "Close image preview" })
  end

  local is_text_live = not explicit_src and Config.is_text_format(src)

  local function render_preview(force, from_buffer)
    if not vim.api.nvim_buf_is_valid(preview_buf) then
      return
    end
    local target_src = src
    local label = vim.fs.basename(src)

    if from_buffer and is_text_live and vim.api.nvim_buf_is_valid(source_buf) and vim.bo[source_buf].modified then
      local ext = src:match("%.([^./\\]+)$") or "svg"
      local cache_dir = Config.options.cache
      vim.fn.mkdir(cache_dir, "p")
      live_tmp = vim.fs.joinpath(cache_dir, string.format("live-%d.%s", source_buf, ext:lower()))
      local content = table.concat(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), "\n")
      local fd = uv.fs_open(live_tmp, "w", 384)
      if fd then
        uv.fs_write(fd, content, 0)
        uv.fs_close(fd)
        target_src = live_tmp
        label = label .. " [live]"
      end
    end

    M.attach(preview_buf, {
      src = target_src,
      label = label,
      scratch = true,
      force = force == true,
      keep_existing = force == true,
      show_info = opts.show_info ~= false,
    })
  end

  if not explicit_src and vim.api.nvim_buf_is_valid(source_buf) then
    local augroup = vim.api.nvim_create_augroup("tiny-image.preview." .. preview_buf, { clear = true })
    if is_text_live then
      live_timer = assert(uv.new_timer())
      vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "InsertLeave" }, {
        group = augroup,
        buffer = source_buf,
        callback = function()
          if not live_timer or live_timer:is_closing() then
            return
          end
          live_timer:stop()
          live_timer:start(200, 0, function()
            vim.schedule(function()
              render_preview(true, true)
            end)
          end)
        end,
      })
    end

    live_previews[source_buf] = {
      buf = preview_buf,
      win = preview_win,
      augroup = augroup,
      close = close_preview,
    }
    vim.api.nvim_create_autocmd("BufWritePost", {
      group = augroup,
      buffer = source_buf,
      callback = function()
        render_preview(true, false)
      end,
    })
    vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
      group = augroup,
      buffer = preview_buf,
      callback = function()
        if live_previews[source_buf] and live_previews[source_buf].buf == preview_buf then
          live_previews[source_buf] = nil
        end
        cleanup_live_resources()
        pcall(vim.api.nvim_del_augroup_by_id, augroup)
      end,
    })
    vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
      group = augroup,
      buffer = source_buf,
      callback = close_preview,
    })
  end

  render_preview(false, is_text_live)
  return { buf = preview_buf, win = preview_win }
end

function M.get_state(buf)
  return buf_state[buf]
end

local function is_empty_buffer(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return true
  end
  if vim.api.nvim_buf_line_count(buf) > 1 then
    return false
  end
  local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
  return line == nil or line == ""
end

local function handle_virtual_buffer(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local info = Source.classify(name)
  if info.kind ~= "codediff" and info.kind ~= "fugitive" and info.kind ~= "gitsigns" then
    return
  end
  if not Config.supports_format(info.filepath or name) or Config.is_text_format(info.filepath or name) then
    return
  end
  if is_empty_buffer(buf) then
    Renderer.clean_buf(buf)
    Renderer.set_status(buf, { string.format("Image not present in %s", info.rev or "this revision") }, "Comment")
    return
  end
  M.attach(buf, { src = name, virtual = true })
end

function M.setup()
  local group = vim.api.nvim_create_augroup("tiny-image.buffer", { clear = true })

  local formats = Config.options.formats or {}
  if #formats > 0 then
    local patterns = {}
    for _, fmt in ipairs(formats) do
      if not Config.is_text_format("x." .. fmt) then
        patterns[#patterns + 1] = "*." .. fmt
        local upper = fmt:upper()
        if upper ~= fmt then
          patterns[#patterns + 1] = "*." .. upper
        end
      end
    end

    if #patterns > 0 then
      vim.api.nvim_create_autocmd("BufReadCmd", {
        group = group,
        pattern = patterns,
        callback = function(ev)
          local name = vim.api.nvim_buf_get_name(ev.buf)
          -- Never hijack virtual URI schemes (codediff://, fugitive://, gitsigns://, oil://, etc.).
          if Source.is_virtual(name) then
            return
          end
          M.attach(ev.buf)
        end,
      })

      vim.api.nvim_create_autocmd("BufWriteCmd", {
        group = group,
        pattern = patterns,
        callback = function(ev)
          if not vim.b[ev.buf].tiny_image then
            return
          end
          vim.bo[ev.buf].modified = false
          vim.notify("tiny-image: image buffers are read-only", vim.log.levels.INFO)
        end,
      })
    end
  end

  local integrations = Config.options.integrations or {}
  if integrations.codediff ~= false then
    vim.api.nvim_create_autocmd("User", {
      group = group,
      pattern = "CodeDiffVirtualFileLoaded",
      callback = function(ev)
        local buf = ev.data and ev.data.buf
        if buf then
          handle_virtual_buffer(buf)
        end
      end,
    })
  end

  if integrations.fugitive ~= false then
    vim.api.nvim_create_autocmd("BufReadPost", {
      group = group,
      pattern = "fugitive://*",
      callback = function(ev)
        handle_virtual_buffer(ev.buf)
      end,
    })
  end

  if integrations.gitsigns ~= false then
    vim.api.nvim_create_autocmd("BufReadPost", {
      group = group,
      pattern = "gitsigns://*",
      callback = function(ev)
        handle_virtual_buffer(ev.buf)
      end,
    })
  end

  vim.api.nvim_create_autocmd({ "BufWipeout", "BufDelete" }, {
    group = group,
    callback = function(ev)
      buf_state[ev.buf] = nil
      attach_gen[ev.buf] = nil
    end,
  })
end

return M
