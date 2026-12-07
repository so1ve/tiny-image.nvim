vim.opt.runtimepath:prepend(vim.fn.getcwd())

local bit = require("bit")
local uv = vim.uv

local TinyImage = require("tiny-image")
local Cli = require("tiny-image.cli")
local Config = require("tiny-image.config")
local Doc = require("tiny-image.doc")
local Format = require("tiny-image.format")
local Picker = require("tiny-image.picker")
local Renderer = require("tiny-image.renderer")
local Source = require("tiny-image.source")
local Terminal = require("tiny-image.terminal")

local function assert_equal(actual, expected, message)
  if not vim.deep_equal(actual, expected) then
    error(("%s\nexpected: %s\nactual: %s"):format(message, vim.inspect(expected), vim.inspect(actual)))
  end
end

local function assert_true(cond, message)
  if not cond then
    error("assertion failed: " .. tostring(message))
  end
end

local function wait_for(pred, message, timeout)
  local ok = vim.wait(timeout or 3000, pred, 10)
  if not ok then
    error("timed out waiting for: " .. tostring(message))
  end
end

local function be32(n)
  return string.char(
    bit.band(bit.rshift(n, 24), 0xFF),
    bit.band(bit.rshift(n, 16), 0xFF),
    bit.band(bit.rshift(n, 8), 0xFF),
    bit.band(n, 0xFF)
  )
end

local function make_png_bytes(w, h)
  -- Minimal valid PNG signature + IHDR chunk + IEND chunk (enough for header parsing & Kitty tests).
  return "\137PNG\r\n\26\n"
    .. be32(13)
    .. "IHDR"
    .. be32(w)
    .. be32(h)
    .. "\8\6\0\0\0"
    .. "\0\0\0\0"
    .. be32(0)
    .. "IEND\174\66\96\130"
end

local function write_bytes(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, data, 0))
  assert(uv.fs_close(fd))
end

local function run_git(cwd, args)
  local cmd = vim.list_extend({ "git", "-C", cwd }, args)
  local res = vim.system(cmd, { text = true }):wait()
  if res.code ~= 0 then
    error(("git failed (%d): %s\n%s"):format(res.code, table.concat(cmd, " "), res.stderr or ""))
  end
  return vim.trim(res.stdout or "")
end

local root = vim.fn.tempname()
vim.fn.mkdir(root, "p")
local cache_dir = vim.fs.joinpath(root, "cache")

-- Intercept terminal writes so headless tests never emit escape sequences to stdout.
local sent_sequences = {}
Terminal.write = function(data)
  sent_sequences[#sent_sequences + 1] = data
end

TinyImage.setup({
  cache = cache_dir,
  terminal = {
    force = true,
    placeholders = true,
    remote = false,
  },
  integrations = {
    codediff = true,
    fugitive = true,
    gitsigns = true,
    snacks_picker = false,
  },
})

-- 1. Pure-Lua header inspection
do
  local png = Format.inspect_bytes(make_png_bytes(640, 480))
  assert_equal(png, { format = "png", width = 640, height = 480 }, "PNG IHDR dimensions")

  local gif = Format.inspect_bytes("GIF89a" .. string.char(0x20, 0x01, 0x90, 0x00))
  assert_equal(gif, { format = "gif", width = 288, height = 144 }, "GIF89a dimensions")

  local jpeg = Format.inspect_bytes("\255\216\255\192\0\11\8" .. string.char(0x01, 0xE0, 0x02, 0x80) .. "\1")
  assert_equal(jpeg, { format = "jpeg", width = 640, height = 480 }, "JPEG SOF0 dimensions")

  local webp_vp8x = Format.inspect_bytes(
    "RIFF\0\0\0\0WEBPVP8X\10\0\0\0\0\0\0\0" .. string.char(0xFF, 0x01, 0x00, 0xEF, 0x00, 0x00)
  )
  assert_equal(webp_vp8x, { format = "webp", width = 512, height = 240 }, "WebP VP8X dimensions")

  local bmp = Format.inspect_bytes("BM" .. string.rep("\0", 16) .. string.char(0x40, 0x01, 0x00, 0x00, 0xC8, 0x00, 0x00, 0x00))
  assert_equal(bmp, { format = "bmp", width = 320, height = 200 }, "BMP dimensions")

  assert_equal(Format.inspect_bytes("<svg xmlns='http://www.w3.org/2000/svg'></svg>"), { format = "svg" }, "SVG sniff")
  assert_equal(Format.inspect_bytes("%PDF-1.7\n"), { format = "pdf" }, "PDF sniff")
end

-- 2. Aspect-ratio fitting and zoom math
do
  local cols, rows, pct = Format.fit_cells(90, 90, 80, 40, "fit")
  assert_equal(cols, 10, "small image width fits 1:1 (90/9)")
  assert_equal(rows, 5, "small image height fits 1:1 (90/18)")
  assert_equal(pct, 100, "small image percentage is 100%")

  local w2, h2 = Format.fit_cells(1800, 900, 80, 40, "fit")
  assert_equal(w2, 80, "wide image clamped to max_cols")
  assert_equal(h2, 20, "wide image keeps aspect ratio")

  local w3, h3 = Format.fit_cells(180, 180, 80, 40, 2.0)
  assert_equal(w3, 40, "2x zoom doubles width")
  assert_equal(h3, 20, "2x zoom doubles height")
end

-- 3. Kitty protocol encoding & Unicode Placeholder grid
do
  local req = Terminal.encode_request({ t = "f", f = 100, i = 42, data = "YWJj" })
  assert_equal(req, "\27_Gf=100,i=42,t=f,q=2;YWJj\27\\", "Kitty APC encoding")

  local grid = Renderer.build_grid(3, 2)
  assert_equal(#grid, 2, "grid row count")
  assert_true(grid[1]:find(vim.fn.nr2char(0x10EEEE), 1, true) ~= nil, "grid contains U+10EEEE placeholder")
end

-- 4. Source classification & git revision resolution
local repo = vim.fs.joinpath(root, "repo")
vim.fn.mkdir(repo, "p")
run_git(repo, { "init", "-b", "main" })
run_git(repo, { "config", "user.email", "test@example.com" })
run_git(repo, { "config", "user.name", "Test" })

local img_rel = "assets/logo.png"
local img_abs = vim.fs.joinpath(repo, img_rel)
write_bytes(img_abs, make_png_bytes(100, 50))
run_git(repo, { "add", img_rel })
run_git(repo, { "commit", "-m", "add v1 logo" })
local v1_sha = run_git(repo, { "rev-parse", "HEAD" })

-- Stage a modified v2 logo in index (:0)
write_bytes(img_abs, make_png_bytes(200, 100))
run_git(repo, { "add", img_rel })

do
  local unk = Source.classify("oil:///tmp/photo.png")
  assert_equal(unk.kind, "unknown", "unknown scheme classified as unknown")

  local ignored_res
  Source.resolve("oil:///tmp/photo.png", {}, function(r)
    ignored_res = r
  end)
  assert_true(ignored_res and ignored_res.ignored, "unknown scheme is ignored without curl")

  local http_ignored
  Source.resolve("https://example.com/a.png", { allow_http = false }, function(r)
    http_ignored = r
  end)
  assert_true(http_ignored and http_ignored.ignored, "http ignored unless explicitly allowed")

  local codediff_uri = string.format("codediff:///%s///%s/%s", repo, v1_sha, img_rel)
  local parsed = Source.classify(codediff_uri)
  assert_equal(parsed.kind, "codediff", "codediff scheme parsed")
  assert_equal(parsed.rev, v1_sha, "codediff sha parsed")
  assert_equal(parsed.filepath, img_rel, "codediff filepath parsed")

  local resolved_v1
  Source.resolve(codediff_uri, {}, function(r)
    resolved_v1 = r
  end)
  wait_for(function()
    return resolved_v1 ~= nil
  end, "codediff v1 resolve")
  assert_true(resolved_v1.path ~= nil, "codediff v1 extracted to cache")
  assert_equal(Format.inspect(resolved_v1.path).width, 100, "codediff v1 PNG width is 100")

  local staged_uri = string.format("codediff:///%s///:0/%s", repo, img_rel)
  local resolved_staged
  Source.resolve(staged_uri, {}, function(r)
    resolved_staged = r
  end)
  wait_for(function()
    return resolved_staged ~= nil
  end, "codediff :0 resolve")
  assert_equal(Format.inspect(resolved_staged.path).width, 200, "codediff :0 PNG width is 200")

  local missing_uri = string.format("codediff:///%s///%s/assets/missing.png", repo, v1_sha)
  local resolved_missing
  Source.resolve(missing_uri, {}, function(r)
    resolved_missing = r
  end)
  wait_for(function()
    return resolved_missing ~= nil
  end, "codediff missing resolve")
  assert_true(resolved_missing.missing == true, "missing revision image returns missing=true")
end

-- 5. Local PNG buffer open (zero external tools, clean buffer state, zoom & info, cache invalidation)
do
  local local_png = vim.fs.joinpath(root, "sample.png")
  write_bytes(local_png, make_png_bytes(180, 90))

  sent_sequences = {}
  vim.cmd.edit(vim.fn.fnameescape(local_png))
  local buf = vim.api.nvim_get_current_buf()

  wait_for(function()
    return #Renderer.get_for_buf(buf) == 1
  end, "local PNG placement")

  assert_equal(vim.bo[buf].buftype, "nofile", "image buffer buftype is nofile")
  assert_equal(vim.bo[buf].modifiable, false, "image buffer is nomodifiable")
  assert_equal(vim.bo[buf].modified, false, "image buffer is not marked modified")
  assert_equal(vim.bo[buf].readonly, false, "image buffer is not readonly")
  assert_equal(vim.bo[buf].filetype, "tiny-image", "image buffer filetype")

  local p = Renderer.get_for_buf(buf)[1]
  assert_equal(p.img.width, 180, "rendered PNG width")
  assert_equal(p.img.height, 90, "rendered PNG height")
  assert_true(#sent_sequences >= 2, "transmitted image and virtual placement")

  local marks = vim.api.nvim_buf_get_extmarks(buf, Renderer.ns, 0, -1, { details = true })
  assert_equal(#marks, 1, "one extmark renders placeholder grid")

  p:toggle_info()
  assert_equal(vim.bo[buf].modified, false, "toggling info keeps modified=false")

  -- Overwrite file with different dimensions and verify cache key invalidates.
  local old_key = p.img.key
  write_bytes(local_png, make_png_bytes(360, 180))
  uv.fs_utime(local_png, os.time() + 10, os.time() + 10)
  TinyImage.attach(buf, { force = false })
  wait_for(function()
    local list = Renderer.get_for_buf(buf)
    return list[1] and list[1].img.width == 360
  end, "updated PNG cache invalidation")
  assert_true(Renderer.get_for_buf(buf)[1].img.key ~= old_key, "mtime+size change invalidates cache key")

  -- Close buffer and verify deletion targets exact placement id.
  local closed_pid = Renderer.get_for_buf(buf)[1].id
  local closed_iid = Renderer.get_for_buf(buf)[1].img.id
  sent_sequences = {}
  vim.api.nvim_buf_delete(buf, { force = true })
  local expected_del = Terminal.encode_request({ a = "d", d = "i", i = closed_iid, p = closed_pid })
  assert_true(vim.tbl_contains(sent_sequences, expected_del), "exact placement id deleted on buf delete")
end

-- 6. codediff:// virtual buffer integration (no BufReadCmd hijack, no W10, no [+])
do
  local codediff_uri = string.format("codediff:///%s///%s/%s", repo, v1_sha, img_rel)
  local vbuf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(vbuf, codediff_uri)
  vim.api.nvim_win_set_buf(0, vbuf)

  -- Simulate codediff.nvim populating raw PNG bytes and setting readonly+nomodifiable.
  vim.bo[vbuf].buftype = "nowrite"
  vim.api.nvim_buf_set_lines(vbuf, 0, -1, false, { "\137PNG binary garbage line 1", "garbage line 2" })
  vim.bo[vbuf].modified = false
  vim.bo[vbuf].modifiable = false
  vim.bo[vbuf].readonly = true

  vim.api.nvim_exec_autocmds("User", {
    pattern = "CodeDiffVirtualFileLoaded",
    data = { buf = vbuf },
  })

  wait_for(function()
    return #Renderer.get_for_buf(vbuf) == 1
  end, "codediff virtual buffer image render")

  assert_equal(vim.api.nvim_buf_get_lines(vbuf, 0, -1, false), { "" }, "binary garbage cleared cleanly")
  assert_equal(vim.bo[vbuf].modified, false, "codediff buffer stays unmodified")
  assert_equal(vim.bo[vbuf].readonly, true, "codediff readonly preserved")
  assert_equal(vim.bo[vbuf].modifiable, false, "codediff nomodifiable preserved")
  assert_equal(Renderer.get_for_buf(vbuf)[1].img.width, 100, "codediff rendered v1 git blob (100px)")

  vim.api.nvim_buf_delete(vbuf, { force = true })
end

-- 7. Document parsing, inline rendering, and hover float
do
  local doc_dir = vim.fs.joinpath(root, "docs")
  local doc_png = vim.fs.joinpath(doc_dir, "assets", "diagram.png")
  write_bytes(doc_png, make_png_bytes(180, 90))

  local md_path = vim.fs.joinpath(doc_dir, "notes.md")
  local md_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(md_buf, md_path)
  vim.bo[md_buf].filetype = "markdown"
  vim.api.nvim_buf_set_lines(md_buf, 0, -1, false, {
    "# Notes",
    "Here is a diagram: ![arch](diagram.png)",
    "```markdown",
    "![ignored inside code fence](fake.png)",
    "```",
    '<img src="assets/diagram.png" alt="html" />',
    "```mermaid",
    "graph TD; A-->B;",
    "```",
    "$$",
    "E = mc^2",
    "$$",
  })

  local items = Doc.find_items(md_buf)
  assert_equal(#items, 4, "found 2 images + 1 mermaid + 1 latex block (ignored fenced markdown)")
  assert_equal(items[1].kind, "image", "item 1 is markdown image")
  assert_equal(items[2].kind, "image", "item 2 is html image")
  assert_equal(items[3].kind, "mermaid", "item 3 is mermaid block")
  assert_equal(items[4].kind, "latex", "item 4 is latex math block")

  local resolved_doc = Doc.resolve_doc_path(md_buf, "diagram.png")
  assert_equal(resolved_doc, vim.fs.normalize(doc_png), "resolved image via doc.img_dirs")

  vim.api.nvim_win_set_buf(0, md_buf)
  Doc.attach_buf(md_buf, { inline = true })
  wait_for(function()
    return #Renderer.get_for_buf(md_buf) == 2
  end, "inline markdown images rendered")
  assert_equal(vim.api.nvim_buf_line_count(md_buf), 12, "inline render never mutates document lines")

  vim.api.nvim_win_set_cursor(0, { 2, 22 })
  assert_true(TinyImage.hover(md_buf), "hover opens floating preview on markdown image")
  Doc.close_hover()
  Doc.detach_buf(md_buf)
  vim.api.nvim_buf_delete(md_buf, { force = true })
end

-- 8. snacks.picker preview integration
do
  local picker_png = vim.fs.joinpath(root, "pick.png")
  write_bytes(picker_png, make_png_bytes(120, 60))

  local scratch_buf = vim.api.nvim_create_buf(false, true)
  local orig_called = false
  local title_set = nil
  local fake_preview_mod = {
    file = function()
      orig_called = true
    end,
    image = function() end,
  }

  Picker.patch_snacks(fake_preview_mod)

  local ctx_img = {
    item = { file = picker_png },
    buf = scratch_buf,
    preview = {
      scratch = function()
        return scratch_buf
      end,
      set_title = function(_, t)
        title_set = t
      end,
    },
  }
  fake_preview_mod.file(ctx_img)
  wait_for(function()
    return #Renderer.get_for_buf(scratch_buf) == 1
  end, "snacks.picker image preview attached")
  assert_equal(title_set, "pick.png", "picker title set")
  assert_equal(orig_called, false, "original file previewer skipped for images")

  -- Switching to a non-image file cleans up placement and calls original previewer.
  fake_preview_mod.file({
    item = { file = vim.fs.joinpath(root, "main.lua") },
    buf = scratch_buf,
    preview = ctx_img.preview,
  })
  assert_equal(orig_called, true, "original file previewer called for non-image")
  assert_equal(#Renderer.get_for_buf(scratch_buf), 0, "picker image placement cleaned up on non-image")

  vim.api.nvim_buf_delete(scratch_buf, { force = true })
end

-- 9. Zig CLI discovery, BMP/SVG conversion through Format.ensure_png, and pixel diff
do
  local target = Cli.target()
  assert_true(target ~= nil and target.asset:find("^tiny%-image%-cli%-") ~= nil, "CLI target asset resolved")
  assert_equal(Cli.release_tag(), "nightly", "untagged checkout resolves to nightly rolling release")
  Config.options.cli.version = "0.1.0"
  assert_equal(Cli.release_tag(), "v0.1.0", "explicit version resolves to v-prefixed tag")
  Config.options.cli.version = nil

  local cli_bin = Cli.find()
  if cli_bin then
    local svg_path = vim.fs.joinpath(root, "icon.svg")
    write_bytes(
      svg_path,
      '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="#22aa66"/></svg>'
    )
    local svg_asset, svg_err
    Source.resolve(svg_path, {}, function(resolved)
      Format.ensure_png(resolved, {}, function(err, asset)
        svg_err = err
        svg_asset = asset
      end)
    end)
    wait_for(function()
      return svg_asset ~= nil or svg_err ~= nil
    end, "Zig CLI SVG conversion")
    assert_equal(svg_err, nil, "Zig CLI SVG conversion succeeded")
    assert_equal(svg_asset.format, "png", "converted output is PNG")
    assert_true(svg_asset.width >= 40 and svg_asset.height >= 20, "converted SVG dimensions valid")

    -- SVG opens as normal editable text buffer (not hijacked by BufReadCmd),
    -- and TinyImage.preview() opens a live split preview and toggles closed.
    vim.cmd.edit(vim.fn.fnameescape(svg_path))
    local svg_buf = vim.api.nvim_get_current_buf()
    assert_equal(vim.bo[svg_buf].buftype, "", "SVG opens as normal editable buffer")
    assert_equal(vim.bo[svg_buf].modifiable, true, "SVG buffer is modifiable")
    assert_equal(#Renderer.get_for_buf(svg_buf), 0, "SVG buffer is not auto-hijacked")

    local prev = TinyImage.preview()
    assert_true(prev ~= nil and vim.api.nvim_win_is_valid(prev.win), "preview split opened for SVG")
    wait_for(function()
      return #Renderer.get_for_buf(prev.buf) == 1
    end, "SVG live preview rendered")
    assert_equal(Renderer.get_for_buf(prev.buf)[1].img.width, 80, "initial SVG width (40*2)")

    -- Edit unsaved SVG dimensions and trigger TextChanged: preview updates live without :w!
    vim.api.nvim_buf_set_lines(svg_buf, 0, -1, false, {
      '<svg xmlns="http://www.w3.org/2000/svg" width="60" height="30"><rect width="60" height="30" fill="#ff0000"/></svg>',
    })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = svg_buf })
    wait_for(function()
      local list = Renderer.get_for_buf(prev.buf)
      return list[1] and list[1].img.width == 120
    end, "SVG live preview updated from unsaved buffer edit")

    -- Broken mid-typing SVG keeps previous valid image without flickering/clearing!
    vim.api.nvim_buf_set_lines(svg_buf, 0, -1, false, { "<svg broken" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = svg_buf })
    vim.wait(350)
    assert_equal(Renderer.get_for_buf(prev.buf)[1].img.width, 120, "invalid mid-edit SVG preserves previous preview")

    assert_equal(TinyImage.preview(), nil, "calling preview again toggles it closed")
    assert_true(not vim.api.nvim_win_is_valid(prev.win), "preview window closed on toggle")
    vim.api.nvim_buf_delete(svg_buf, { force = true })

    -- Create two 2x1 BMPs (24-bit) differing by 1 pixel and run `tiny-image-cli diff`.
    local function make_bmp_2x1(r1, g1, b1, r2, g2, b2)
      -- 14-byte BITMAPFILEHEADER + 40-byte BITMAPINFOHEADER + 8 bytes pixel data (2 pixels BGR + 2 pad bytes)
      local function le16(n)
        return string.char(n % 256, math.floor(n / 256) % 256)
      end
      local function le32(n)
        return string.char(
          n % 256,
          math.floor(n / 256) % 256,
          math.floor(n / 65536) % 256,
          math.floor(n / 16777216) % 256
        )
      end
      return "BM"
        .. le32(62)
        .. le32(0)
        .. le32(54)
        .. le32(40)
        .. le32(2)
        .. le32(1)
        .. le16(1)
        .. le16(24)
        .. le32(0)
        .. le32(8)
        .. le32(2835)
        .. le32(2835)
        .. le32(0)
        .. le32(0)
        .. string.char(b1, g1, r1, b2, g2, r2, 0, 0)
    end

    local bmp1 = vim.fs.joinpath(root, "a.bmp")
    local bmp2 = vim.fs.joinpath(root, "b.bmp")
    local diff_out = vim.fs.joinpath(root, "diff.png")
    write_bytes(bmp1, make_bmp_2x1(10, 20, 30, 10, 20, 30))
    write_bytes(bmp2, make_bmp_2x1(10, 20, 30, 200, 10, 10))

    -- End-to-end BMP buffer open via Zig CLI
    vim.cmd.edit(vim.fn.fnameescape(bmp1))
    local bmp_buf = vim.api.nvim_get_current_buf()
    wait_for(function()
      return #Renderer.get_for_buf(bmp_buf) == 1
    end, "BMP rendered via Zig CLI")
    assert_equal(Renderer.get_for_buf(bmp_buf)[1].img.width, 2, "BMP width is 2")
    assert_equal(Renderer.get_for_buf(bmp_buf)[1].img.height, 1, "BMP height is 1")
    assert_equal(vim.bo[bmp_buf].modified, false, "BMP buffer not modified")
    vim.api.nvim_buf_delete(bmp_buf, { force = true })

    local diff_res = vim.system({ cli_bin, "diff", bmp1, bmp2, diff_out }, { text = true }):wait()
    assert_equal(diff_res.code, 0, "tiny-image-cli diff exited 0")
    local meta = vim.json.decode(vim.trim(diff_res.stdout))
    assert_equal(meta.diff_pixels, 1, "diff_pixels count is 1")
    assert_equal(meta.total_pixels, 2, "total_pixels count is 2")
    assert_equal(Format.inspect(diff_out).format, "png", "diff output is valid PNG")
  end
end

TinyImage.clean()
vim.fs.rm(root, { recursive = true, force = true })
print("tiny-image.nvim: all tests passed!")
