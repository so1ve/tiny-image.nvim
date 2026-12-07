local Config = require("tiny-image.config")
local uv = vim.uv

local M = {}

local cached_size = nil
local detected_env = nil
local pending_callbacks = nil

vim.api.nvim_create_autocmd("VimResized", {
  group = vim.api.nvim_create_augroup("tiny-image.terminal.resize", { clear = true }),
  callback = function()
    cached_size = nil
  end,
})

local function query_winsize()
  local ok, ffi = pcall(require, "ffi")
  if not ok then
    return nil
  end

  pcall(
    ffi.cdef,
    [[
    typedef struct {
      unsigned short row;
      unsigned short col;
      unsigned short xpixel;
      unsigned short ypixel;
    } tiny_image_winsize;
    int ioctl(int, unsigned long, ...);
  ]]
  )

  local tiocgwinsz
  if vim.fn.has("linux") == 1 then
    tiocgwinsz = 0x5413
  elseif vim.fn.has("mac") == 1 or vim.fn.has("bsd") == 1 then
    tiocgwinsz = 0x40087468
  else
    return nil
  end

  local sz = ffi.new("tiny_image_winsize")
  if ffi.C.ioctl(1, tiocgwinsz, sz) ~= 0 or sz.col == 0 or sz.row == 0 or sz.xpixel == 0 or sz.ypixel == 0 then
    return nil
  end

  return {
    width = sz.xpixel,
    height = sz.ypixel,
    columns = sz.col,
    rows = sz.row,
    cell_width = sz.xpixel / sz.col,
    cell_height = sz.ypixel / sz.row,
    scale = math.max(1, (sz.xpixel / sz.col) / 8),
  }
end

function M.size()
  if cached_size then
    return cached_size
  end

  local queried = query_winsize()
  if queried then
    cached_size = queried
    return cached_size
  end

  local dw, dh = 9, 18
  cached_size = {
    width = vim.o.columns * dw,
    height = vim.o.lines * dh,
    columns = vim.o.columns,
    rows = vim.o.lines,
    cell_width = dw,
    cell_height = dh,
    scale = dw / 8,
  }
  return cached_size
end

function M.reset_size()
  cached_size = nil
end

local function is_tmux()
  return vim.env.TMUX ~= nil and vim.env.TMUX ~= ""
end

local function wrap_passthrough(data)
  if is_tmux() then
    return "\27Ptmux;" .. data:gsub("\27", "\27\27") .. "\27\\"
  end
  return data
end

function M.encode_request(opts)
  local parts = {}
  local keys = {}
  for k in pairs(opts) do
    if k ~= "data" then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)

  local has_q = false
  for _, k in ipairs(keys) do
    local v = opts[k]
    if k == "q" then
      has_q = true
      if v ~= false then
        parts[#parts + 1] = "q=" .. tostring(v)
      end
    elseif v ~= nil then
      parts[#parts + 1] = string.format("%s=%s", k, tostring(v))
    end
  end
  if not has_q then
    parts[#parts + 1] = "q=2"
  end

  local payload = table.concat(parts, ",")
  if opts.data ~= nil then
    payload = payload .. ";" .. tostring(opts.data)
  end
  return "\27_G" .. payload .. "\27\\"
end

function M.write(data)
  local out = wrap_passthrough(data)
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(out)
  else
    io.stdout:write(out)
    io.stdout:flush()
  end
end

function M.request(opts)
  M.write(M.encode_request(opts))
end

local function base_env_from_vars()
  local term_program = (vim.env.TERM_PROGRAM or ""):lower()
  local term = (vim.env.TERM or ""):lower()
  local has_kitty = vim.env.KITTY_WINDOW_ID ~= nil or term:find("kitty", 1, true) ~= nil
  local has_ghostty = vim.env.GHOSTTY_RESOURCES_DIR ~= nil
    or term_program:find("ghostty", 1, true) ~= nil
    or term:find("ghostty", 1, true) ~= nil
  local has_wezterm = term_program:find("wezterm", 1, true) ~= nil
  local has_herdr = vim.env.HERDR_ENV ~= nil and vim.env.HERDR_ENV ~= ""
  local has_zellij = vim.env.ZELLIJ ~= nil or term:find("zellij", 1, true) ~= nil
  local is_remote = (vim.env.SSH_CLIENT ~= nil and vim.env.SSH_CLIENT ~= "")
    or (vim.env.SSH_CONNECTION ~= nil and vim.env.SSH_CONNECTION ~= "")

  local name_parts = {}
  local supported = false
  local placeholders = false

  if has_ghostty then
    name_parts[#name_parts + 1] = "ghostty"
    supported = true
    placeholders = true
  elseif has_kitty then
    name_parts[#name_parts + 1] = "kitty"
    supported = true
    placeholders = true
  elseif has_wezterm then
    name_parts[#name_parts + 1] = "wezterm"
    supported = true
    placeholders = false
  end

  if has_herdr then
    name_parts[#name_parts + 1] = "herdr"
    if not supported then
      supported = true
      placeholders = true
    end
  end

  if is_tmux() then
    name_parts[#name_parts + 1] = "tmux"
  end

  if has_zellij then
    name_parts[#name_parts + 1] = "zellij"
    supported = false
    placeholders = false
  end

  if is_remote then
    name_parts[#name_parts + 1] = "ssh"
  end

  return {
    name = #name_parts > 0 and table.concat(name_parts, "/") or "unknown",
    terminal = nil,
    version = nil,
    supported = supported,
    placeholders = placeholders,
    remote = is_remote,
    kitty_query_ok = false,
  }
end

local function apply_overrides(env)
  local cfg = Config.options.terminal or {}
  if cfg.force then
    env.supported = true
  end
  if cfg.placeholders ~= nil then
    env.placeholders = cfg.placeholders
  end
  if cfg.remote ~= nil then
    env.remote = cfg.remote
  end
  return env
end

function M.env()
  if detected_env then
    return apply_overrides(vim.deepcopy(detected_env))
  end
  return apply_overrides(base_env_from_vars())
end

function M.reset_detection()
  detected_env = nil
  pending_callbacks = nil
end

function M.detect(cb)
  if detected_env then
    local env = apply_overrides(vim.deepcopy(detected_env))
    if cb then
      cb(env)
    end
    return env
  end

  if #vim.api.nvim_list_uis() == 0 then
    detected_env = base_env_from_vars()
    local env = apply_overrides(vim.deepcopy(detected_env))
    if cb then
      cb(env)
    end
    return env
  end

  if pending_callbacks then
    if cb then
      pending_callbacks[#pending_callbacks + 1] = cb
    end
    return nil
  end

  pending_callbacks = cb and { cb } or {}
  local env = base_env_from_vars()

  if is_tmux() then
    pcall(vim.fn.system, { "tmux", "set", "-p", "allow-passthrough", "all" })
  end

  local done = false
  local got_version = false
  local got_kitty = false
  local timer = assert(uv.new_timer())
  local group = vim.api.nvim_create_augroup("tiny-image.terminal.detect", { clear = true })

  local function finish()
    if done then
      return
    end
    done = true
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    pcall(vim.api.nvim_del_augroup_by_id, group)

    detected_env = env
    local final_env = apply_overrides(vim.deepcopy(env))
    local cbs = pending_callbacks or {}
    pending_callbacks = nil
    vim.schedule(function()
      for _, fn in ipairs(cbs) do
        fn(final_env)
      end
    end)
  end

  vim.api.nvim_create_autocmd("TermResponse", {
    group = group,
    callback = function(ev)
      local seq = ev.data and ev.data.sequence or ""
      if seq:find("_Gi=31;OK", 1, true) then
        got_kitty = true
        env.kitty_query_ok = true
        env.supported = true
        if env.terminal ~= "wezterm" then
          env.placeholders = true
        end
      end

      local term_name, term_ver = seq:match("P>|(%S+)%s*(.*)")
      if term_name then
        got_version = true
        local lower = term_name:lower()
        env.terminal = lower
        env.version = term_ver
        if env.name == "unknown" then
          env.name = lower
        elseif not env.name:find(lower, 1, true) then
          env.name = lower .. "/" .. env.name
        end
        if lower:find("ghostty", 1, true) or lower:find("kitty", 1, true) or lower:find("herdr", 1, true) then
          env.supported = true
          env.placeholders = true
        elseif lower:find("wezterm", 1, true) then
          env.supported = true
          env.placeholders = false
        end
      end

      if got_kitty and got_version then
        finish()
      end
    end,
  })

  timer:start(400, 0, function()
    vim.schedule(finish)
  end)

  M.write("\27_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\27\\\27[>q")
  return nil
end

local CHUNK_SIZE = 4096

function M.transmit_png(id, png_path, remote)
  if not remote then
    M.request({
      t = "f",
      f = 100,
      i = id,
      data = vim.base64.encode(png_path),
    })
    return true
  end

  local fd, err = uv.fs_open(png_path, "r", 438)
  if not fd then
    return false, err
  end
  local stat = uv.fs_fstat(fd)
  local raw = stat and uv.fs_read(fd, stat.size, 0) or ""
  uv.fs_close(fd)

  local encoded = vim.base64.encode(raw)
  local offset = 1
  local len = #encoded
  while offset <= len do
    local chunk = encoded:sub(offset, offset + CHUNK_SIZE - 1)
    local first = offset == 1
    offset = offset + CHUNK_SIZE
    local last = offset > len
    if first then
      M.request({
        t = "d",
        f = 100,
        i = id,
        m = last and 0 or 1,
        data = chunk,
      })
    else
      M.request({
        m = last and 0 or 1,
        data = chunk,
      })
    end
  end
  return true
end

function M.place_virtual(id, placement_id, cols, rows)
  M.request({
    a = "p",
    U = 1,
    i = id,
    p = placement_id,
    C = 1,
    c = cols,
    r = rows,
  })
end

function M.place_direct(id, placement_id, row, col, cols, rows)
  M.write(string.format("\27[%d;%dH", row, col))
  M.request({
    a = "p",
    i = id,
    p = placement_id,
    C = 1,
    c = cols,
    r = rows,
  })
end

function M.delete_placement(id, placement_id)
  M.request({
    a = "d",
    d = "i",
    i = id,
    p = placement_id,
  })
end

function M.delete_image(id)
  M.request({
    a = "d",
    d = "i",
    i = id,
  })
end

return M
