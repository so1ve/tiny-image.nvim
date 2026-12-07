local bit = require("bit")
local Cli = require("tiny-image.cli")
local Config = require("tiny-image.config")
local Terminal = require("tiny-image.terminal")
local uv = vim.uv

local M = {}

local job_queue = {}
local active_jobs = 0
local exec_cache = {}

local function has_exec(bin)
  if exec_cache[bin] == nil then
    exec_cache[bin] = vim.fn.executable(bin) == 1
  end
  return exec_cache[bin]
end

function M.reset_exec_cache()
  exec_cache = {}
end

local function pump_queue()
  local limit = Config.options.max_concurrent_jobs or 4
  while active_jobs < limit and #job_queue > 0 do
    local job = table.remove(job_queue, 1)
    active_jobs = active_jobs + 1
    vim.system(job.cmd, job.opts, function(res)
      active_jobs = active_jobs - 1
      vim.schedule(function()
        pump_queue()
        job.cb(res)
      end)
    end)
  end
end

local function enqueue(cmd, opts, cb)
  job_queue[#job_queue + 1] = { cmd = cmd, opts = opts or { text = true }, cb = cb }
  pump_queue()
end

local function u16_be(s, i)
  return s:byte(i) * 256 + s:byte(i + 1)
end

local function u16_le(s, i)
  return s:byte(i) + s:byte(i + 1) * 256
end

local function u24_le(s, i)
  return s:byte(i) + s:byte(i + 1) * 256 + s:byte(i + 2) * 65536
end

local function u32_be(s, i)
  return s:byte(i) * 16777216 + s:byte(i + 1) * 65536 + s:byte(i + 2) * 256 + s:byte(i + 3)
end

local function i32_le(s, i)
  local n = s:byte(i) + s:byte(i + 1) * 256 + s:byte(i + 2) * 65536 + s:byte(i + 3) * 16777216
  if n >= 2147483648 then
    return n - 4294967296
  end
  return n
end

local function parse_jpeg(data)
  local len = #data
  local i = 3
  while i + 4 <= len do
    while i <= len and data:byte(i) ~= 0xFF do
      i = i + 1
    end
    while i <= len and data:byte(i) == 0xFF do
      i = i + 1
    end
    if i > len then
      break
    end
    local marker = data:byte(i)
    i = i + 1
    if marker == 0xD9 or marker == 0xDA then
      break
    end
    if marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
      -- standalone marker without length
    else
      if i + 1 > len then
        break
      end
      local seg_len = u16_be(data, i)
      if seg_len < 2 then
        break
      end
      local is_sof = (marker >= 0xC0 and marker <= 0xCF) and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC
      if is_sof and i + 6 <= len then
        return {
          format = "jpeg",
          height = u16_be(data, i + 3),
          width = u16_be(data, i + 5),
        }
      end
      i = i + seg_len
    end
  end
  return { format = "jpeg" }
end

local function parse_webp(data)
  if #data < 30 then
    return { format = "webp" }
  end
  local chunk = data:sub(13, 16)
  if chunk == "VP8 " and #data >= 30 then
    local w = bit.band(u16_le(data, 27), 0x3FFF)
    local h = bit.band(u16_le(data, 29), 0x3FFF)
    return { format = "webp", width = w, height = h }
  elseif chunk == "VP8L" and #data >= 25 then
    local b0, b1, b2, b3 = data:byte(22, 25)
    local w = bit.bor(b0, bit.lshift(bit.band(b1, 0x3F), 8)) + 1
    local h = bit.bor(bit.rshift(b1, 6), bit.lshift(b2, 2), bit.lshift(bit.band(b3, 0x0F), 10)) + 1
    return { format = "webp", width = w, height = h }
  elseif chunk == "VP8X" and #data >= 30 then
    local w = u24_le(data, 25) + 1
    local h = u24_le(data, 28) + 1
    return { format = "webp", width = w, height = h }
  end
  return { format = "webp" }
end

function M.inspect_bytes(data)
  if type(data) ~= "string" or #data == 0 then
    return nil
  end

  if #data >= 24 and data:sub(1, 8) == "\137PNG\r\n\26\n" then
    return {
      format = "png",
      width = u32_be(data, 17),
      height = u32_be(data, 21),
    }
  end

  if #data >= 10 and (data:sub(1, 6) == "GIF87a" or data:sub(1, 6) == "GIF89a") then
    return {
      format = "gif",
      width = u16_le(data, 7),
      height = u16_le(data, 9),
    }
  end

  if #data >= 4 and data:byte(1) == 0xFF and data:byte(2) == 0xD8 then
    return parse_jpeg(data)
  end

  if #data >= 16 and data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
    return parse_webp(data)
  end

  if #data >= 26 and data:sub(1, 2) == "BM" then
    return {
      format = "bmp",
      width = math.abs(i32_le(data, 19)),
      height = math.abs(i32_le(data, 23)),
    }
  end

  if data:sub(1, 5) == "%PDF-" then
    return { format = "pdf" }
  end

  local head = data:sub(1, 512):lower()
  if head:find("<svg", 1, true) then
    return { format = "svg" }
  end

  return nil
end

function M.inspect(path)
  local fd = uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  local to_read = math.min(stat and stat.size or 65536, 65536)
  local data = to_read > 0 and uv.fs_read(fd, to_read, 0) or ""
  uv.fs_close(fd)
  local info = M.inspect_bytes(data)
  if info and stat then
    info.size = stat.size
  end
  return info
end

local function ensure_cache_dir()
  local dir = Config.options.cache
  vim.fn.mkdir(dir, "p")
  return dir
end

local CLI_FORMATS = {
  jpg = true,
  jpeg = true,
  webp = true,
  gif = true,
  bmp = true,
  ico = true,
  tiff = true,
  tif = true,
  svg = true,
  png = true,
}

local function parse_max_dims()
  local spec = Config.options.max_convert_size or "1920x1080>"
  local w, h = spec:match("(%d+)x(%d+)")
  return tonumber(w) or 1920, tonumber(h) or 1080
end

local function pick_converter(fmt, src, tmp_out, page, cli_bin)
  local max_size = Config.options.max_convert_size or "1920x1080>"
  local max_w, max_h = parse_max_dims()
  local idx = tostring((page or 1) - 1)

  if fmt == "svg" then
    if cli_bin then
      return { cli_bin, "convert", src, tmp_out, "--max-width", tostring(max_w), "--max-height", tostring(max_h) }
    elseif has_exec("resvg") then
      return { "resvg", src, tmp_out }
    elseif has_exec("rsvg-convert") then
      return { "rsvg-convert", "-o", tmp_out, src }
    elseif has_exec("magick") then
      return { "magick", "-density", "192", "-background", "none", src, tmp_out }
    elseif has_exec("convert") then
      return { "convert", "-density", "192", "-background", "none", src, tmp_out }
    end
    return nil, "Missing SVG converter (run :TinyImageDownload / :TinyImageBuild, or install resvg)"
  end

  if fmt == "pdf" then
    if has_exec("pdftoppm") then
      local prefix = tmp_out:gsub("%.png$", "")
      return { "pdftoppm", "-png", "-r", "192", "-f", tostring(page or 1), "-l", tostring(page or 1), "-singlefile", src, prefix },
        nil,
        prefix .. ".png"
    elseif has_exec("magick") then
      return {
        "magick",
        "-density",
        "192",
        src .. "[" .. idx .. "]",
        "-background",
        "white",
        "-alpha",
        "remove",
        "-trim",
        tmp_out,
      }
    elseif has_exec("convert") then
      return {
        "convert",
        "-density",
        "192",
        src .. "[" .. idx .. "]",
        "-background",
        "white",
        "-alpha",
        "remove",
        "-trim",
        tmp_out,
      }
    end
    return nil, "Missing PDF converter (install poppler-utils or imagemagick + ghostscript)"
  end

  if cli_bin and CLI_FORMATS[fmt] then
    return { cli_bin, "convert", src, tmp_out, "--max-width", tostring(max_w), "--max-height", tostring(max_h) }
  end

  if fmt == "webp" then
    if has_exec("dwebp") then
      return { "dwebp", src, "-o", tmp_out }
    elseif has_exec("magick") then
      return { "magick", src .. "[0]", "-scale", max_size, tmp_out }
    elseif has_exec("convert") then
      return { "convert", src .. "[0]", "-scale", max_size, tmp_out }
    elseif has_exec("ffmpeg") then
      return { "ffmpeg", "-y", "-v", "error", "-i", src, "-frames:v", "1", tmp_out }
    end
    return nil, "Missing WebP converter (run :TinyImageBuild / :TinyImageDownload, or install libwebp / imagemagick)"
  end

  if fmt == "icns" and has_exec("sips") then
    return { "sips", "-s", "format", "png", src, "--out", tmp_out }
  end

  if has_exec("magick") then
    return { "magick", src .. "[" .. idx .. "]", "-scale", max_size, tmp_out }
  elseif has_exec("convert") then
    return { "convert", src .. "[" .. idx .. "]", "-scale", max_size, tmp_out }
  elseif has_exec("ffmpeg") then
    return { "ffmpeg", "-y", "-v", "error", "-i", src, "-frames:v", "1", tmp_out }
  end

  return nil,
    string.format("Missing converter for %s (run :TinyImageBuild / :TinyImageDownload, or install imagemagick)", fmt or "image")
end

function M.ensure_png(resolved, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}

  local inspected = M.inspect(resolved.path)
  local fmt = (inspected and inspected.format) or resolved.ext or ""
  local orig_size = (resolved.stat and resolved.stat.size) or (inspected and inspected.size) or 0

  -- Fast path: native PNG needs zero external tools!
  if inspected and inspected.format == "png" and inspected.width and inspected.height then
    cb(nil, {
      png = resolved.path,
      width = inspected.width,
      height = inspected.height,
      format = "png",
      source_format = "png",
      size = orig_size,
      cache_key = resolved.cache_key,
    })
    return
  end

  local page = opts.page or 1
  local cache_dir = ensure_cache_dir()
  local digest = vim.fn
    .sha256(string.format("%s|%s|%d", resolved.cache_key or resolved.path, Config.options.max_convert_size or "", page))
    :sub(1, 20)
  local dest = vim.fs.joinpath(cache_dir, "png-" .. digest .. ".png")

  if not opts.force then
    local cached = M.inspect(dest)
    if cached and cached.format == "png" and cached.width and cached.height then
      cb(nil, {
        png = dest,
        width = cached.width,
        height = cached.height,
        format = "png",
        source_format = fmt ~= "" and fmt or "image",
        size = orig_size,
        cache_key = resolved.cache_key,
      })
      return
    end
  end

  local function run_convert(cli_bin)
    local tmp = string.format("%s.%d.%d.png", dest:gsub("%.png$", ""), vim.fn.getpid(), math.random(100000, 999999))
    local cmd, err, actual_out = pick_converter(fmt, resolved.path, tmp, page, cli_bin)
    if not cmd then
      cb(err, {
        source_format = fmt ~= "" and fmt or "image",
        width = inspected and inspected.width,
        height = inspected and inspected.height,
        size = orig_size,
      })
      return
    end

    local produced = actual_out or tmp
    enqueue(cmd, { text = true }, function(res)
      if res.code ~= 0 then
        pcall(uv.fs_unlink, produced)
        local stderr = vim.trim(res.stderr or res.stdout or "")
        cb(stderr ~= "" and stderr or ("Converter failed (" .. tostring(res.code) .. ")"))
        return
      end

      local ok, rerr = uv.fs_rename(produced, dest)
      if not ok then
        pcall(uv.fs_unlink, produced)
        cb("Failed to store converted PNG: " .. tostring(rerr))
        return
      end

      local final = M.inspect(dest)
      if not final or final.format ~= "png" or not final.width or not final.height then
        pcall(uv.fs_unlink, dest)
        cb("Converted file is not a valid PNG")
        return
      end

      cb(nil, {
        png = dest,
        width = final.width,
        height = final.height,
        format = "png",
        source_format = fmt ~= "" and fmt or "image",
        size = orig_size,
        cache_key = resolved.cache_key,
      })
    end)
  end

  if CLI_FORMATS[fmt] then
    Cli.ensure(run_convert)
  else
    run_convert(nil)
  end
end

local function fg_hex()
  local hl = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  if hl and hl.fg then
    return string.format("%06x", hl.fg)
  end
  return vim.o.background == "light" and "1e1e2e" or "cdd6f4"
end

function M.render_mermaid(content, cb)
  if not has_exec("mmdc") then
    cb("Missing Mermaid CLI (install @mermaid-js/mermaid-cli for `mmdc`)")
    return
  end
  local cache_dir = ensure_cache_dir()
  local theme = vim.o.background == "light" and "neutral" or "dark"
  local scale = tostring(Terminal.size().scale or 1)
  local digest = vim.fn.sha256("mmd|" .. theme .. "|" .. scale .. "|" .. content):sub(1, 20)
  local dest = vim.fs.joinpath(cache_dir, "mmd-" .. digest .. ".png")

  local cached = M.inspect(dest)
  if cached and cached.format == "png" and cached.width and cached.height then
    cb(nil, { png = dest, width = cached.width, height = cached.height, format = "png", source_format = "mermaid", size = cached.size or 0 })
    return
  end

  local src = vim.fs.joinpath(cache_dir, "mmd-" .. digest .. ".mmd")
  local fd = uv.fs_open(src, "w", 384)
  if not fd then
    cb("Failed to write temporary Mermaid file")
    return
  end
  uv.fs_write(fd, content, 0)
  uv.fs_close(fd)

  local tmp = dest:gsub("%.png$", ".tmp.png")
  enqueue({ "mmdc", "-i", src, "-o", tmp, "-b", "transparent", "-t", theme, "-s", scale }, { text = true }, function(res)
    if res.code ~= 0 then
      pcall(uv.fs_unlink, tmp)
      cb(vim.trim(res.stderr or "mmdc failed"))
      return
    end
    uv.fs_rename(tmp, dest)
    local final = M.inspect(dest)
    if not final or not final.width then
      cb("Mermaid output is not a valid PNG")
      return
    end
    cb(nil, { png = dest, width = final.width, height = final.height, format = "png", source_format = "mermaid", size = final.size or 0 })
  end)
end

function M.render_math(kind, content, cb)
  local cache_dir = ensure_cache_dir()
  local color = fg_hex()
  local digest = vim.fn.sha256(kind .. "|" .. color .. "|" .. content):sub(1, 20)
  local dest = vim.fs.joinpath(cache_dir, "math-" .. digest .. ".png")

  local cached = M.inspect(dest)
  if cached and cached.format == "png" and cached.width and cached.height then
    cb(nil, { png = dest, width = cached.width, height = cached.height, format = "png", source_format = kind, size = cached.size or 0 })
    return
  end

  local pdf = vim.fs.joinpath(cache_dir, "math-" .. digest .. ".pdf")

  local function convert_pdf()
    M.ensure_png({ path = pdf, cache_key = "math:" .. digest, ext = "pdf" }, {}, function(err, result)
      if err then
        cb(err)
        return
      end
      pcall(uv.fs_copyfile, result.png, dest)
      result.png = uv.fs_stat(dest) and dest or result.png
      result.source_format = kind
      cb(nil, result)
    end)
  end

  if kind == "typst" then
    if not has_exec("typst") then
      cb("Missing `typst` executable for Typst math rendering")
      return
    end
    local tpl = Config.options.doc.math.typst.template
    local body = tpl:gsub("%${color}", color):gsub("%${content}", function()
      return content
    end)
    local src = vim.fs.joinpath(cache_dir, "math-" .. digest .. ".typ")
    local fd = uv.fs_open(src, "w", 384)
    if not fd then
      cb("Failed to write Typst source")
      return
    end
    uv.fs_write(fd, body, 0)
    uv.fs_close(fd)
    enqueue({ "typst", "compile", "--format", "pdf", "--pages", "1", src, pdf }, { text = true }, function(res)
      if res.code ~= 0 then
        cb(vim.trim(res.stderr or "typst compile failed"))
        return
      end
      convert_pdf()
    end)
    return
  end

  local latex_cfg = Config.options.doc.math.latex
  local pkgs = table.concat(latex_cfg.packages or {}, ",")
  local body = latex_cfg.template
    :gsub("%${packages}", pkgs)
    :gsub("%${font_size}", latex_cfg.font_size or "Large")
    :gsub("%${color}", color)
    :gsub("%${content}", function()
      return content
    end)
  local src = vim.fs.joinpath(cache_dir, "math-" .. digest .. ".tex")
  local fd = uv.fs_open(src, "w", 384)
  if not fd then
    cb("Failed to write LaTeX source")
    return
  end
  uv.fs_write(fd, body, 0)
  uv.fs_close(fd)

  local cmd
  if has_exec("tectonic") then
    cmd = { "tectonic", "-Z", "continue-on-errors", "--outdir", cache_dir, src }
  elseif has_exec("pdflatex") then
    cmd = { "pdflatex", "-output-directory=" .. cache_dir, "-interaction=nonstopmode", src }
  else
    cb("Missing `tectonic` or `pdflatex` for LaTeX math rendering")
    return
  end

  enqueue(cmd, { text = true, cwd = cache_dir }, function(res)
    if res.code ~= 0 and not uv.fs_stat(pdf) then
      cb(vim.trim(res.stderr or res.stdout or "LaTeX compile failed"))
      return
    end
    convert_pdf()
  end)
end

function M.fit_cells(img_w, img_h, max_cols, max_rows, zoom)
  local term = Terminal.size()
  local cw = term.cell_width
  local ch = term.cell_height

  local natural_cols = img_w / cw
  local natural_rows = img_h / ch

  local target_cols, target_rows
  if zoom == "actual" then
    target_cols = natural_cols
    target_rows = natural_rows
  elseif type(zoom) == "number" and zoom > 0 then
    target_cols = natural_cols * zoom
    target_rows = natural_rows * zoom
  else
    -- "fit": never upscale above 1:1 natural pixel size; downscale proportionally to fit container
    local scale = math.min(1, max_cols / natural_cols, max_rows / natural_rows)
    target_cols = natural_cols * scale
    target_rows = natural_rows * scale
  end

  -- Clamp to container bounds while keeping aspect ratio
  if target_cols > max_cols or target_rows > max_rows then
    local clamp = math.min(max_cols / target_cols, max_rows / target_rows)
    target_cols = target_cols * clamp
    target_rows = target_rows * clamp
  end

  local cols = math.max(1, math.floor(target_cols + 0.5))
  local rows = math.max(1, math.floor(target_rows + 0.5))
  local pct = math.floor((cols / natural_cols) * 100 + 0.5)
  return cols, rows, pct
end

function M.format_bytes(bytes)
  if not bytes or bytes <= 0 then
    return "0 B"
  end
  if bytes < 1024 then
    return string.format("%d B", bytes)
  elseif bytes < 1024 * 1024 then
    return string.format("%.1f KB", bytes / 1024)
  end
  return string.format("%.1f MB", bytes / (1024 * 1024))
end

function M.clear_cache()
  local dir = Config.options.cache
  if uv.fs_stat(dir) then
    vim.fs.rm(dir, { recursive = true, force = true })
  end
end

return M
