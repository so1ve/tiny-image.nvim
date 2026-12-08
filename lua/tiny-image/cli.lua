local Config = require("tiny-image.config")
local uv = vim.uv

local M = {}

M.VERSION = "0.1.0"

local cached_path = nil
local cached_git_tag = false
local download_in_flight = nil
local download_failed = false

function M.plugin_root()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then
    src = src:sub(2)
  end
  -- lua/tiny-image/cli.lua -> plugin root
  return vim.fs.normalize(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(src))))
end

function M.target()
  local uname = uv.os_uname()
  local sys = (uname.sysname or ""):lower()
  local mach = (uname.machine or ""):lower()

  local os_name
  if sys:find("linux", 1, true) then
    os_name = "linux"
  elseif sys:find("darwin", 1, true) then
    os_name = "macos"
  elseif sys:find("windows", 1, true) or sys:find("mingw", 1, true) then
    os_name = "windows"
  else
    return nil
  end

  local arch
  if mach == "x86_64" or mach == "amd64" then
    arch = "x86_64"
  elseif mach == "aarch64" or mach == "arm64" then
    arch = "aarch64"
  else
    return nil
  end

  local ext = os_name == "windows" and ".exe" or ""
  return {
    os = os_name,
    arch = arch,
    ext = ext,
    asset = string.format("tiny-image-cli-%s-%s%s", os_name, arch, ext),
  }
end

function M.local_build_path()
  local target = M.target()
  local ext = target and target.ext or ""
  return vim.fs.joinpath(M.plugin_root(), "cli", "target", "release", "tiny-image-cli" .. ext)
end

function M.release_tag()
  local cli_cfg = Config.options.cli or {}
  if type(cli_cfg.version) == "string" and cli_cfg.version ~= "" then
    if cli_cfg.version == "nightly" or cli_cfg.version:sub(1, 1) == "v" then
      return cli_cfg.version
    end
    return "v" .. cli_cfg.version
  end

  if cached_git_tag == false then
    local root = M.plugin_root()
    cached_git_tag = nil
    if uv.fs_stat(vim.fs.joinpath(root, ".git")) and vim.fn.executable("git") == 1 then
      local res = vim.system({ "git", "-C", root, "describe", "--tags", "--exact-match" }, { text = true }):wait()
      if res.code == 0 then
        local tag = vim.trim(res.stdout or "")
        if tag:match("^v%d+%.%d+%.%d+") then
          cached_git_tag = tag
        end
      end
    end
  end

  return cached_git_tag or "nightly"
end

function M.downloaded_path()
  local target = M.target()
  local ext = target and target.ext or ""
  return vim.fs.joinpath(vim.fn.stdpath("data"), "tiny-image", "bin", "tiny-image-cli-" .. M.release_tag() .. ext)
end

local function is_executable_file(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local stat = uv.fs_stat(path)
  return stat ~= nil and stat.type == "file" and vim.fn.executable(path) == 1
end

function M.reset()
  cached_path = nil
  cached_git_tag = false
  download_failed = false
end

function M.find()
  if cached_path and is_executable_file(cached_path) then
    return cached_path
  end

  local cli_cfg = Config.options.cli or {}
  if cli_cfg.enabled == false then
    return nil
  end

  -- 1. Explicit user path
  if is_executable_file(cli_cfg.path) then
    cached_path = cli_cfg.path
    return cached_path
  end

  -- 2. System PATH (e.g. Nix package)
  local in_path = vim.fn.exepath("tiny-image-cli")
  if is_executable_file(in_path) then
    cached_path = in_path
    return cached_path
  end

  -- 3. Local Zig build inside plugin repo
  local local_bin = M.local_build_path()
  if is_executable_file(local_bin) then
    cached_path = local_bin
    return cached_path
  end

  -- 4. Downloaded prebuilt binary
  local dl_bin = M.downloaded_path()
  if is_executable_file(dl_bin) then
    cached_path = dl_bin
    return cached_path
  end

  return nil
end

function M.build(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}

  local cargo = (Config.options.cli and Config.options.cli.cargo) or vim.fn.exepath("cargo")
  if not cargo or cargo == "" or vim.fn.executable(cargo) ~= 1 then
    local err = "cargo executable not found in PATH (install Rust or use :TinyImageDownload)"
    if not opts.silent then
      vim.notify("tiny-image: " .. err, vim.log.levels.ERROR)
    end
    if cb then
      cb(err)
    end
    return
  end

  local cli_dir = vim.fs.joinpath(M.plugin_root(), "cli")
  if not uv.fs_stat(vim.fs.joinpath(cli_dir, "Cargo.toml")) then
    local err = "cli/Cargo.toml not found in " .. cli_dir
    if not opts.silent then
      vim.notify("tiny-image: " .. err, vim.log.levels.ERROR)
    end
    if cb then
      cb(err)
    end
    return
  end

  if not opts.silent then
    vim.notify("tiny-image: building tiny-image-cli with cargo...", vim.log.levels.INFO)
  end

  vim.system({ cargo, "build", "--release" }, { cwd = cli_dir, text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local err = vim.trim(res.stderr or res.stdout or ("cargo build failed (" .. tostring(res.code) .. ")"))
        if not opts.silent then
          vim.notify("tiny-image: build failed:\n" .. err, vim.log.levels.ERROR)
        end
        if cb then
          cb(err)
        end
        return
      end

      M.reset()
      local bin = M.local_build_path()
      if not is_executable_file(bin) then
        local err = "cargo build succeeded but binary missing at " .. bin
        if cb then
          cb(err)
        end
        return
      end

      cached_path = bin
      if not opts.silent then
        vim.notify("tiny-image: built tiny-image-cli at " .. bin, vim.log.levels.INFO)
      end
      if cb then
        cb(nil, bin)
      end
    end)
  end)
end

local function verify_sha256(bin_path, sha_path)
  local sha_fd = uv.fs_open(sha_path, "r", 438)
  if not sha_fd then
    return true -- checksum file optional if not published
  end
  local sha_stat = uv.fs_fstat(sha_fd)
  local sha_text = sha_stat and uv.fs_read(sha_fd, sha_stat.size, 0) or ""
  uv.fs_close(sha_fd)

  local expected = sha_text:match("^([a-fA-F0-9]+)")
  if not expected or #expected ~= 64 then
    return true
  end

  local fd = uv.fs_open(bin_path, "r", 438)
  if not fd then
    return false, "failed to read downloaded binary for checksum"
  end
  local stat = uv.fs_fstat(fd)
  local data = stat and uv.fs_read(fd, stat.size, 0) or ""
  uv.fs_close(fd)

  local actual = vim.fn.sha256(data):lower()
  if actual ~= expected:lower() then
    return false, string.format("checksum mismatch (expected %s, got %s)", expected, actual)
  end
  return true
end

function M.download(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}

  local target = M.target()
  if not target then
    local err = "unsupported platform for prebuilt tiny-image-cli (use :TinyImageBuild)"
    if cb then
      cb(err)
    end
    return
  end

  if vim.fn.executable("curl") ~= 1 then
    local err = "curl is required to download prebuilt tiny-image-cli"
    if cb then
      cb(err)
    end
    return
  end

  if download_in_flight then
    if cb then
      download_in_flight[#download_in_flight + 1] = cb
    end
    return
  end
  download_in_flight = cb and { cb } or {}

  local function finish(err, bin)
    local waiters = download_in_flight or {}
    download_in_flight = nil
    if err then
      download_failed = true
      if not opts.silent then
        vim.notify("tiny-image: " .. err, vim.log.levels.WARN)
      end
    else
      download_failed = false
      cached_path = bin
      if not opts.silent then
        vim.notify("tiny-image: downloaded tiny-image-cli to " .. bin, vim.log.levels.INFO)
      end
    end
    for _, fn in ipairs(waiters) do
      fn(err, bin)
    end
  end

  local cli_cfg = Config.options.cli or {}
  local repo = cli_cfg.repo or "so1ve/tiny-image.nvim"
  local tag = M.release_tag()
  local base_url = string.format("https://github.com/%s/releases/download/%s/%s", repo, tag, target.asset)
  local sha_url = base_url .. ".sha256"

  local dest = M.downloaded_path()
  vim.fn.mkdir(vim.fs.dirname(dest), "p")
  local tmp = string.format("%s.%d.tmp", dest, vim.fn.getpid())
  local tmp_sha = tmp .. ".sha256"

  if not opts.silent then
    vim.notify("tiny-image: downloading " .. target.asset .. "...", vim.log.levels.INFO)
  end

  vim.system({ "curl", "-fsSL", "--max-time", "30", "-o", tmp, base_url }, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        pcall(uv.fs_unlink, tmp)
        finish("failed to download prebuilt CLI (" .. base_url .. "): " .. vim.trim(res.stderr or ""))
        return
      end

      -- Best-effort checksum download and verification.
      vim.system({ "curl", "-fsSL", "--max-time", "15", "-o", tmp_sha, sha_url }, { text = true }, function()
        vim.schedule(function()
          local ok, verr = verify_sha256(tmp, tmp_sha)
          pcall(uv.fs_unlink, tmp_sha)
          if not ok then
            pcall(uv.fs_unlink, tmp)
            finish(verr)
            return
          end

          pcall(uv.fs_chmod, tmp, 493) -- 0755
          local rok, rerr = uv.fs_rename(tmp, dest)
          if not rok then
            pcall(uv.fs_unlink, tmp)
            finish("failed to install CLI binary: " .. tostring(rerr))
            return
          end

          finish(nil, dest)
        end)
      end)
    end)
  end)
end

function M.ensure(cb)
  local cli_cfg = Config.options.cli or {}
  if cli_cfg.enabled == false then
    cb(nil)
    return
  end

  local bin = M.find()
  if bin then
    cb(bin)
    return
  end

  if cli_cfg.auto_build and vim.fn.executable(cli_cfg.cargo or "cargo") == 1 then
    M.build({ silent = true }, function(_, built)
      cb(built)
    end)
    return
  end

  if cli_cfg.auto_download ~= false and not download_failed then
    M.download({ silent = true }, function(_, downloaded)
      cb(downloaded)
    end)
    return
  end

  cb(nil)
end

return M
