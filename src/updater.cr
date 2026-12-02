require "file_utils"
require "json"
require "uri"
require "./subprocess_output"
require "./version"

module DiskView
  class UpdateError < Exception
  end

  enum RuntimeKind
    AppImage
    Flatpak
    Native
  end

  record SoftwareCenterInfo,
    name : String,
    command : Array(String)

  record UpdateReleaseInfo,
    version : String,
    tag_name : String,
    release_url : String,
    notes : String,
    asset_name : String?,
    asset_url : String?,
    sha256_url : String?,
    asset_size : UInt64 = 0_u64 do
    def can_self_update? : Bool
      !asset_url.nil? && !sha256_url.nil?
    end
  end

  record UpdateCheckResult,
    current_version : String,
    update_available : Bool,
    release : UpdateReleaseInfo?,
    runtime : RuntimeKind,
    appimage_path : String? do
    def can_self_update? : Bool
      runtime.app_image? && update_available && !appimage_path.nil? && (release.try(&.can_self_update?) == true)
    end
  end

  record UpdateProgress,
    stage : String,
    fraction : Float64,
    detail : String = ""

  # Lightweight atomic persistence for the 24-hour startup update check cooldown.
  class UpdateState
    getter path : String

    def self.default_path : String
      base = ENV["XDG_CACHE_HOME"]?
      base = File.join(Path.home.to_s, ".cache") if base.nil? || base.empty?
      File.join(base, "de.magynhard.DiskView", "update-check.json")
    end

    def initialize(@path : String = UpdateState.default_path)
    end

    def last_update_check_at : String?
      return nil unless File.file?(@path)
      parsed = JSON.parse(File.read(@path))
      parsed["last_update_check_at"]?.try(&.as_s?)
    rescue
      nil
    end

    def record_update_check(now : Time = Time.utc) : Nil
      Dir.mkdir_p(File.dirname(@path))
      tmp = "#{@path}.tmp.#{Process.pid}"
      File.write(tmp, {"last_update_check_at" => now.to_rfc3339}.to_json + "\n")
      File.rename(tmp, @path)
    rescue
      nil
    end
  end

  module Updater
    extend self

    APP_ID                 = "de.magynhard.DiskView"
    GITHUB_REPO            = "magynhard/disk-view.cr"
    LATEST_RELEASE_API_URL = "https://api.github.com/repos/#{GITHUB_REPO}/releases/latest"
    RELEASES_PAGE_URL      = "https://github.com/#{GITHUB_REPO}/releases"
    AUTO_CHECK_INTERVAL    = 24.hours
    USER_AGENT             = "Disk-View/#{VERSION}"

    REPLACE_APPIMAGE_SCRIPT = <<-SH
      set -eu
      src_file="$1"
      target_file="$2"
      mode="$3"

      case "$src_file" in
        /*) ;;
        *) echo "Source path must be absolute: $src_file" >&2; exit 2 ;;
      esac
      case "$target_file" in
        /*) ;;
        *) echo "Target path must be absolute: $target_file" >&2; exit 2 ;;
      esac
      case "$src_file" in
        */../*|*/..|../*|..) echo "Refusing traversal path: $src_file" >&2; exit 2 ;;
      esac
      case "$target_file" in
        */../*|*/..|../*|..) echo "Refusing traversal path: $target_file" >&2; exit 2 ;;
      esac
      case "$mode" in
        [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
        *) echo "Invalid file mode: $mode" >&2; exit 2 ;;
      esac

      if [ ! -f "$src_file" ] || [ -L "$src_file" ]; then
        echo "Source file is missing or invalid: $src_file" >&2
        exit 3
      fi
      if [ ! -f "$target_file" ] || [ -L "$target_file" ]; then
        echo "Target AppImage does not exist as a regular file: $target_file" >&2
        exit 3
      fi

      target_dir="$(dirname "$target_file")"
      staged="$target_dir/.$(basename "$target_file").updating.$$"
      cleanup_staged() {
        rm -f "$staged"
      }
      trap cleanup_staged EXIT
      cp -f "$src_file" "$staged"
      chmod "$mode" "$staged"
      mv -f "$staged" "$target_file"
      trap - EXIT
      rm -f "$src_file"
    SH

    def current_arch : String
      {% if flag?(:aarch64) %}
        "aarch64"
      {% else %}
        "x86_64"
      {% end %}
    end

    def sandboxed? : Bool
      File.file?("/.flatpak-info")
    end

    def host_spawn_available? : Bool
      return false unless sandboxed?
      return false if Process.find_executable("flatpak-spawn").nil?
      return false if ENV["FLATPAK_BUILDER_BUILDDIR"]?
      info = File.read("/.flatpak-info")
      info.matches?(/^org\.freedesktop\.Flatpak=(?!none\b)/m)
    rescue
      false
    end

    def detect_runtime(
      appimage_env : String? = ENV["APPIMAGE"]?,
      sandboxed : Bool = sandboxed?,
    ) : RuntimeKind
      return RuntimeKind::Flatpak if sandboxed
      return RuntimeKind::AppImage if resolve_appimage_path(appimage_env)
      RuntimeKind::Native
    end

    def resolve_appimage_path(appimage_env : String? = ENV["APPIMAGE"]?) : String?
      raw = appimage_env.try(&.strip)
      return nil if raw.nil? || raw.empty?
      return nil unless File.file?(raw)
      File.realpath(raw)
    rescue
      File.file?(raw.not_nil!) ? File.expand_path(raw.not_nil!) : nil
    end

    def detect_software_center(
      sandboxed : Bool = sandboxed?,
      host_spawn : Bool = host_spawn_available?,
      host_root_prefix : String = "/run/host/root",
    ) : SoftwareCenterInfo?
      candidates = [
        {"GNOME Software", "gnome-software", ["--details=#{APP_ID}"]},
        {"Discover", "plasma-discover", ["appstream://#{APP_ID}"]},
      ]

      candidates.each do |label, bin, args|
        if sandboxed
          next unless host_spawn
          found = ["/usr/bin/#{bin}", "/usr/local/bin/#{bin}", "/run/current-system/sw/bin/#{bin}"].any? do |host_path|
            candidate = "#{host_root_prefix}#{host_path}"
            File.file?(candidate) && File::Info.executable?(candidate)
          end
          unless found
            res = SubprocessOutput.run(
              ["flatpak-spawn", "--host", "/bin/sh", "-c", "command -v \"$1\" >/dev/null 2>&1", "--", bin],
              {"LC_ALL" => "C", "LANG" => "C"}
            )
            found = res.success?
          end
          if found
            return SoftwareCenterInfo.new(label, ["flatpak-spawn", "--host", bin] + args)
          end
        else
          if path = Process.find_executable(bin)
            return SoftwareCenterInfo.new(label, [path] + args)
          end
        end
      end

      nil
    rescue
      nil
    end

    def launch_software_center(info : SoftwareCenterInfo) : Bool
      return false if info.command.empty?
      Process.new(
        info.command.first,
        info.command[1..],
        input: Process::Redirect::Close,
        output: Process::Redirect::Close,
        error: Process::Redirect::Close
      )
      true
    rescue
      false
    end

    def check_due?(
      last_checked_at : String?,
      now : Time = Time.utc,
      interval : Time::Span = AUTO_CHECK_INTERVAL,
    ) : Bool
      raw = last_checked_at.try(&.strip)
      return true if raw.nil? || raw.empty?
      last = Time.parse_rfc3339(raw)
      (now - last) >= interval
    rescue
      true
    end

    def format_bytes(bytes : UInt64) : String
      units = ["B", "KiB", "MiB", "GiB", "TiB"]
      value = bytes.to_f64
      unit_idx = 0
      while value >= 1024.0 && unit_idx < units.size - 1
        value /= 1024.0
        unit_idx += 1
      end
      unit_idx == 0 ? "#{bytes} B" : sprintf("%.1f %s", value, units[unit_idx])
    end

    def parse_version_tuple(raw : String) : Array(Int32)
      cleaned = raw.strip.lstrip("vV")
      core = cleaned.split('-', 2).first.split('+', 2).first
      parts = core.split('.').compact_map do |segment|
        if m = segment.match(/\A(\d+)/)
          m[1].to_i?
        else
          nil
        end
      end
      parts.empty? ? [0] : parts
    end

    def version_newer?(candidate : String, current : String) : Bool
      cand_clean = candidate.strip.lstrip("vV")
      curr_clean = current.strip.lstrip("vV")
      return false if cand_clean.empty? || cand_clean == curr_clean

      a = parse_version_tuple(cand_clean)
      b = parse_version_tuple(curr_clean)
      max_len = Math.max(a.size, b.size)
      max_len.times do |i|
        va = i < a.size ? a[i] : 0
        vb = i < b.size ? b[i] : 0
        return true if va > vb
        return false if va < vb
      end

      cand_pre = cand_clean.includes?('-')
      curr_pre = curr_clean.includes?('-')
      !cand_pre && curr_pre
    end

    def allowed_download_url?(url : String) : Bool
      uri = URI.parse(url)
      return false unless uri.scheme == "https"
      host = uri.host.try(&.downcase)
      return false unless host
      host == "github.com" || host == "api.github.com" || host.ends_with?(".githubusercontent.com")
    rescue
      false
    end

    def parse_github_release(
      json_text : String,
      arch : String = current_arch,
      allow_any_https : Bool = false,
    ) : UpdateReleaseInfo?
      parsed = JSON.parse(json_text)
      return nil if parsed["draft"]?.try(&.as_bool?) == true
      return nil if parsed["prerelease"]?.try(&.as_bool?) == true

      tag = parsed["tag_name"]?.try(&.as_s?).try(&.strip)
      return nil if tag.nil? || tag.empty?

      version = tag.lstrip("vV").strip
      return nil if version.empty?

      raw_html = parsed["html_url"]?.try(&.as_s?).try(&.strip)
      release_url = if raw_html && (allow_any_https ? raw_html.starts_with?("https://") : allowed_download_url?(raw_html))
                      raw_html
                    else
                      "#{RELEASES_PAGE_URL}/tag/#{tag}"
                    end
      notes = (parsed["body"]?.try(&.as_s?) || "").strip

      asset_name : String? = nil
      asset_url : String? = nil
      sha256_url : String? = nil
      asset_size = 0_u64

      if assets = parsed["assets"]?.try(&.as_a?)
        expected_suffix = "-#{arch}.appimage"
        chosen = assets.find do |item|
          name = (item["name"]?.try(&.as_s?) || "").downcase
          name.ends_with?(expected_suffix)
        end

        if chosen
          cand_name = chosen["name"]?.try(&.as_s?)
          cand_url = chosen["browser_download_url"]?.try(&.as_s?)
          url_ok = cand_url && (allow_any_https ? cand_url.starts_with?("https://") || cand_url.starts_with?("http://") : allowed_download_url?(cand_url))
          if cand_name && cand_url && url_ok
            asset_name = cand_name
            asset_url = cand_url
            asset_size = (chosen["size"]?.try(&.as_i64?) || 0_i64).to_u64

            sha_asset = assets.find do |item|
              name = (item["name"]?.try(&.as_s?) || "")
              name.downcase == "#{cand_name.downcase}.sha256"
            end
            if sha_asset
              cand_sha_url = sha_asset["browser_download_url"]?.try(&.as_s?)
              sha_ok = cand_sha_url && (allow_any_https ? cand_sha_url.starts_with?("https://") || cand_sha_url.starts_with?("http://") : allowed_download_url?(cand_sha_url))
              sha256_url = cand_sha_url if sha_ok
            end
          end
        end
      end

      UpdateReleaseInfo.new(
        version: version,
        tag_name: tag,
        release_url: release_url,
        notes: notes,
        asset_name: asset_name,
        asset_url: asset_url,
        sha256_url: sha256_url,
        asset_size: asset_size
      )
    rescue ex
      raise UpdateError.new("Failed to parse release metadata: #{ex.message}")
    end

    def parse_sha256_file(content : String, expected_filename : String? = nil) : String?
      entries = [] of {String, String?}
      content.each_line do |raw|
        line = raw.strip
        next if line.empty? || line.starts_with?('#')
        if m = line.match(/\A([0-9a-fA-F]{64})(?:\s+[*]?(.+))?\z/)
          hex = m[1].downcase
          fname = m[2]?.try(&.strip)
          entries << {hex, fname}
        end
      end
      return nil if entries.empty?

      if expected_filename
        target_base = File.basename(expected_filename).downcase
        if matched = entries.find { |_, fname| fname && File.basename(fname).downcase == target_base }
          return matched[0]
        end
      end

      entries.first[0]
    end

    # G_CHECKSUM_SHA256 from glib/gchecksum.h (avoids linking OpenSSL/libcrypto).
    private G_CHECKSUM_SHA256 = 2_u32

    def compute_sha256(file_path : String) : String
      checksum = LibGLib.g_checksum_new(G_CHECKSUM_SHA256)
      raise UpdateError.new("Failed to initialize SHA-256 checksum.") if checksum.null?
      begin
        buf = Bytes.new(65_536)
        File.open(file_path, "rb") do |io|
          while (n = io.read(buf)) > 0
            LibGLib.g_checksum_update(checksum, buf.to_unsafe, n.to_i64)
          end
        end
        ptr = LibGLib.g_checksum_get_string(checksum)
        raise UpdateError.new("Failed to read SHA-256 checksum.") if ptr.null?
        String.new(ptr)
      ensure
        LibGLib.g_checksum_free(checksum)
      end
    end

    def verify_sha256(file_path : String, expected_hex : String) : Bool
      expected = expected_hex.strip.downcase
      return false unless expected.matches?(/\A[0-9a-f]{64}\z/)
      compute_sha256(file_path) == expected
    rescue
      false
    end

    def check_for_update(
      current_version : String = VERSION,
      api_url : String = LATEST_RELEASE_API_URL,
      arch : String = current_arch,
      runtime : RuntimeKind = detect_runtime,
      appimage_path : String? = resolve_appimage_path,
      cancellable : Gio::Cancellable? = nil,
      timeout_seconds : Int32 = 8,
      fetcher : Proc(String, String)? = nil,
    ) : UpdateCheckResult
      json_text = if fetcher
                    fetcher.call(api_url)
                  else
                    fetch_text(api_url, timeout_seconds: timeout_seconds, cancellable: cancellable)
                  end

      release = parse_github_release(json_text, arch: arch, allow_any_https: !fetcher.nil?)
      available = release ? version_newer?(release.version, current_version) : false

      UpdateCheckResult.new(
        current_version: current_version,
        update_available: available,
        release: release,
        runtime: runtime,
        appimage_path: appimage_path
      )
    end

    def install_appimage_update(
      release : UpdateReleaseInfo,
      target_appimage : String,
      cancellable : Gio::Cancellable? = nil,
      downloader : Proc(String, String, Nil)? = nil,
      text_fetcher : Proc(String, String)? = nil,
      &on_progress : UpdateProgress ->
    ) : String
      asset_url = release.asset_url
      sha256_url = release.sha256_url
      raise UpdateError.new("This release does not provide an AppImage package for #{current_arch}.") unless asset_url
      raise UpdateError.new("This release is missing the SHA-256 checksum file required for verification.") unless sha256_url

      resolved_target = resolve_appimage_path(target_appimage)
      raise UpdateError.new("Current AppImage file was not found: #{target_appimage}") unless resolved_target

      unless downloader
        raise UpdateError.new("Refusing untrusted download URL: #{asset_url}") unless allowed_download_url?(asset_url)
        raise UpdateError.new("Refusing untrusted checksum URL: #{sha256_url}") unless allowed_download_url?(sha256_url)
      end

      on_progress.call(UpdateProgress.new("downloading", 0.02, "Fetching SHA-256 checksum..."))
      sha_text = if text_fetcher
                   text_fetcher.call(sha256_url)
                 else
                   fetch_text(sha256_url, timeout_seconds: 15, cancellable: cancellable)
                 end
      expected_sha = parse_sha256_file(sha_text, release.asset_name)
      raise UpdateError.new("Could not parse SHA-256 checksum from release metadata.") unless expected_sha

      raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)

      target_dir = File.dirname(resolved_target)
      staging_dir = (Dir.exists?(target_dir) && File::Info.writable?(target_dir)) ? target_dir : Dir.tempdir
      tmp_file = File.join(staging_dir, ".disk-view-update-#{Process.pid}-#{Random.rand(100_000)}.AppImage")

      begin
        on_progress.call(UpdateProgress.new("downloading", 0.05, "Downloading #{release.asset_name || "AppImage"}..."))
        if downloader
          downloader.call(asset_url, tmp_file)
          on_progress.call(UpdateProgress.new("downloading", 0.85, "Download complete."))
        else
          download_file(asset_url, tmp_file, cancellable: cancellable) do |pct|
            frac = 0.05 + (pct / 100.0) * 0.80
            on_progress.call(UpdateProgress.new("downloading", frac.clamp(0.05, 0.85), "#{pct.round(0).to_i}%"))
          end
        end

        raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)
        raise UpdateError.new("Downloaded AppImage file is missing or empty.") unless File.file?(tmp_file) && File.size(tmp_file) > 0

        on_progress.call(UpdateProgress.new("verifying", 0.88, "Verifying SHA-256 checksum..."))
        unless verify_sha256(tmp_file, expected_sha)
          raise UpdateError.new("SHA-256 checksum verification failed. The downloaded file was discarded.")
        end

        on_progress.call(UpdateProgress.new("installing", 0.95, "Replacing AppImage..."))
        existing_mode = begin
          (File.info(resolved_target).permissions.value.to_i & 0o7777) | 0o755
        rescue
          0o755
        end
        replace_appimage(tmp_file, resolved_target, existing_mode)

        on_progress.call(UpdateProgress.new("done", 1.0, "Updated to #{release.version}."))
        resolved_target
      ensure
        File.delete(tmp_file) if File.exists?(tmp_file)
      end
    end

    def find_pkexec : String?
      if found = Process.find_executable("pkexec")
        return found
      end
      {"/usr/bin/pkexec", "/usr/local/bin/pkexec"}.find do |candidate|
        File.file?(candidate) && File::Info.executable?(candidate)
      end
    end

    def replace_appimage(source_file : String, target_file : String, mode : Int32 = 0o755) : Nil
      raise UpdateError.new("Source file does not exist: #{source_file}") unless File.file?(source_file) && !File.symlink?(source_file)
      raise UpdateError.new("Target AppImage does not exist: #{target_file}") unless File.file?(target_file) && !File.symlink?(target_file)

      target_dir = File.dirname(target_file)
      if Dir.exists?(target_dir) && File::Info.writable?(target_dir)
        staged = File.join(target_dir, ".#{File.basename(target_file)}.updating.#{Process.pid}")
        begin
          if File.dirname(source_file) == target_dir
            File.rename(source_file, staged)
          else
            FileUtils.cp(source_file, staged)
            File.delete(source_file) rescue nil
          end
          File.chmod(staged, mode)
          File.rename(staged, target_file)
        ensure
          File.delete(staged) if File.exists?(staged)
        end
      else
        pkexec = find_pkexec
        raise UpdateError.new("Polkit (pkexec) is required to update #{target_file}.") unless pkexec
        result = SubprocessOutput.run(
          [pkexec, "--disable-internal-agent", "/bin/sh", "-s", "--", source_file, target_file, mode.to_s(8)],
          {"LC_ALL" => "C", "LANG" => "C"},
          stdin_data: REPLACE_APPIMAGE_SCRIPT
        )
        return if result.success?
        if result.exit_status == 126 || result.exit_status == 127
          raise UpdateError.new("Authorization was cancelled.")
        end
        detail = result.stderr.strip
        detail = result.stdout.strip if detail.empty?
        raise UpdateError.new(detail.empty? ? "AppImage replacement failed (exit #{result.exit_status})." : detail)
      end
    end

    def relaunch_appimage(path : String) : Bool
      resolved = resolve_appimage_path(path)
      return false unless resolved
      Process.new(
        resolved,
        input: Process::Redirect::Close,
        output: Process::Redirect::Close,
        error: Process::Redirect::Close
      )
      true
    rescue
      false
    end

    def fetch_text(
      url : String,
      timeout_seconds : Int32 = 10,
      cancellable : Gio::Cancellable? = nil,
    ) : String
      env = {"LC_ALL" => "C", "LANG" => "C"}
      if curl = Process.find_executable("curl")
        res = SubprocessOutput.run(
          [
            curl, "-fsSL",
            "--connect-timeout", timeout_seconds.to_s,
            "--max-time", (timeout_seconds * 2).to_s,
            "-H", "Accept: application/vnd.github+json",
            "-H", "User-Agent: #{USER_AGENT}",
            url,
          ],
          env,
          cancellable: cancellable
        )
        raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)
        unless res.success?
          detail = res.stderr.strip
          raise UpdateError.new(detail.empty? ? "Network request failed (exit #{res.exit_status})." : detail)
        end
        return res.stdout
      elsif wget = Process.find_executable("wget")
        res = SubprocessOutput.run(
          [
            wget, "-qO-",
            "--timeout=#{timeout_seconds}",
            "--header=Accept: application/vnd.github+json",
            "--user-agent=#{USER_AGENT}",
            url,
          ],
          env,
          cancellable: cancellable
        )
        raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)
        unless res.success?
          detail = res.stderr.strip
          raise UpdateError.new(detail.empty? ? "Network request failed (exit #{res.exit_status})." : detail)
        end
        return res.stdout
      elsif python3 = Process.find_executable("python3")
        script = <<-PY
        import sys, urllib.request
        req = urllib.request.Request(sys.argv[1], headers={"Accept": "application/vnd.github+json", "User-Agent": sys.argv[2]})
        with urllib.request.urlopen(req, timeout=int(sys.argv[3])) as resp:
          sys.stdout.write(resp.read().decode("utf-8", "replace"))
        PY
        res = SubprocessOutput.run([python3, "-c", script, url, USER_AGENT, timeout_seconds.to_s], env, cancellable: cancellable)
        raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)
        unless res.success?
          detail = res.stderr.strip
          raise UpdateError.new(detail.empty? ? "Network request failed (exit #{res.exit_status})." : detail)
        end
        return res.stdout
      else
        raise UpdateError.new("Checking for updates requires curl, wget, or python3.")
      end
    end

    def download_file(
      url : String,
      dest_path : String,
      cancellable : Gio::Cancellable? = nil,
      &on_percent : Float64 ->
    ) : Nil
      env = {"LC_ALL" => "C", "LANG" => "C"}
      if curl = Process.find_executable("curl")
        last_pct = -1.0
        res = SubprocessOutput.stream(
          [
            curl, "-fL", "-#",
            "--connect-timeout", "15",
            "--max-time", "600",
            "-H", "User-Agent: #{USER_AGENT}",
            "-o", dest_path,
            url,
          ],
          env,
          cancellable: cancellable
        ) do |chunk|
          chunk.scan(/(\d+(?:\.\d+)?)%/) do |m|
            if pct = m[1].to_f?
              clamped = pct.clamp(0.0, 100.0)
              if clamped > last_pct
                last_pct = clamped
                on_percent.call(clamped)
              end
            end
          end
        end
        raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)
        unless res.success?
          detail = res.stdout.lines.map(&.strip).reject(&.empty?).last? || "Download failed (exit #{res.exit_status})."
          raise UpdateError.new(detail)
        end
        on_percent.call(100.0) if last_pct < 100.0
      elsif wget = Process.find_executable("wget")
        res = SubprocessOutput.run(
          [wget, "-q", "--timeout=30", "--user-agent=#{USER_AGENT}", "-O", dest_path, url],
          env,
          cancellable: cancellable
        )
        raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)
        unless res.success?
          detail = res.stderr.strip
          raise UpdateError.new(detail.empty? ? "Download failed (exit #{res.exit_status})." : detail)
        end
        on_percent.call(100.0)
      elsif python3 = Process.find_executable("python3")
        script = <<-PY
        import sys, urllib.request
        req = urllib.request.Request(sys.argv[1], headers={"User-Agent": sys.argv[3]})
        with urllib.request.urlopen(req, timeout=60) as resp, open(sys.argv[2], "wb") as out:
          while True:
            chunk = resp.read(65536)
            if not chunk:
              break
            out.write(chunk)
        PY
        res = SubprocessOutput.run([python3, "-c", script, url, dest_path, USER_AGENT], env, cancellable: cancellable)
        raise UpdateError.new("Update cancelled.") if cancellable.try(&.is_cancelled)
        unless res.success?
          detail = res.stderr.strip
          raise UpdateError.new(detail.empty? ? "Download failed (exit #{res.exit_status})." : detail)
        end
        on_percent.call(100.0)
      else
        raise UpdateError.new("Downloading updates requires curl, wget, or python3.")
      end
    end
  end
end
