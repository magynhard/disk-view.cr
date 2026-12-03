require "json"
require "./version"
require "./cli_report"
require "./updater"

module DiskView::CLI
  extend self

  HELP = <<-TEXT
    Usage: disk-view [OPTION]

    With no options, open the graphical application.

      --help                       Show this help.
      --version                    Print the version number.
      --summary                    Print a compact overview of drives and filesystems.
      --details                    Print a detailed report including all partitions,
                                   volume labels, mount points, and usage figures.
      --format=text|json           Set the output format (default: text).
      --units=gb|gib               Set size units for text output (default: gb).
      --check-update               Check GitHub Releases for a newer Disk View version.
      --self-update                Download, SHA-256 verify, and replace the running AppImage.
      --yes                        Confirm --self-update without interactive prompts.

    Disk View does not mount, unmount, or request elevated privileges on the command line.

    Examples:
      disk-view --summary
      disk-view --details
      disk-view --details --format=json
      disk-view --details --units=gib
      disk-view --check-update --format=json
      disk-view --self-update --yes
    TEXT

  def run(
    args : Array(String),
    output : IO,
    error : IO,
    *,
    inventory_loader : Proc(Inventory)? = nil,
    usage_loader : Proc(Disk, {Usage?, String?})? = nil,
    update_checker : Proc(UpdateCheckResult)? = nil,
    update_installer : Proc(UpdateReleaseInfo, String, Proc(UpdateProgress, Nil), String)? = nil,
  ) : Int32
    case args
    when ["--help"]
      output.puts HELP
      return 0
    when ["--version"]
      output.puts VERSION
      return 0
    end

    report : String? = nil
    format : String? = nil
    units : SizeUnit? = nil
    update_mode : String? = nil
    assume_yes = false
    args.each do |arg|
      case arg
      when "--summary", "--details"
        return usage_error(error, "Choose exactly one of --summary and --details.") if report
        report = arg
      when "--check-update", "--self-update"
        return usage_error(error, "Choose only one of --check-update and --self-update.") if update_mode
        update_mode = arg
      when "--yes"
        assume_yes = true
      when "--format=text", "--format=json"
        return usage_error(error, "Specify --format only once.") if format
        format = arg
      when "--units=gb", "--units=gib"
        return usage_error(error, "Specify --units only once.") if units
        units = arg == "--units=gib" ? SizeUnit::Binary : SizeUnit::Decimal
      when "--help", "--version"
        return usage_error(error, "#{arg} must be used on its own.")
      else
        message = if arg.starts_with?("--format")
                    "Expected --format=text or --format=json."
                  elsif arg.starts_with?("--units")
                    "Expected --units=gb or --units=gib."
                  else
                    "Unknown option or argument: #{arg.inspect}."
                  end
        return usage_error(error, message)
      end
    end

    if update_mode
      return usage_error(error, "#{update_mode} cannot be combined with #{report}.") if report
      return usage_error(error, "--units cannot be combined with #{update_mode}.") if units
      return usage_error(error, "--yes is only valid with --self-update.") if assume_yes && update_mode != "--self-update"
      json_mode = format == "--format=json"
      return handle_update_command(
        update_mode == "--self-update",
        assume_yes,
        json_mode,
        output,
        error,
        update_checker,
        update_installer
      )
    end

    return usage_error(error, "--yes is only valid with --self-update.") if assume_yes
    return usage_error(error, "Choose --summary, --details, --check-update, or --self-update.") unless report

    details = report == "--details"
    inventory = inventory_loader ? inventory_loader.call : Disks.scan
    snapshot = CLIReport.measure(inventory, usage_loader)

    if format == "--format=json"
      output.puts CLIReport.json_report(snapshot, details: details)
    else
      output.puts CLIReport.plain_text(snapshot, details: details, size_unit: units || SizeUnit::Decimal)
    end
    0
  rescue ex : Exception
    error.puts "disk-view: Could not produce the disk report: #{ex.message.to_s.inspect}"
    1
  end

  private def handle_update_command(
    self_update : Bool,
    assume_yes : Bool,
    json_mode : Bool,
    output : IO,
    error : IO,
    update_checker : Proc(UpdateCheckResult)?,
    update_installer : Proc(UpdateReleaseInfo, String, Proc(UpdateProgress, Nil), String)?,
  ) : Int32
    result = update_checker ? update_checker.call : Updater.check_for_update
    UpdateState.new.record_update_check unless update_checker

    unless self_update
      if json_mode
        rel = result.release
        payload = {
          "current_version"  => result.current_version,
          "latest_version"   => rel.try(&.version),
          "update_available" => result.update_available,
          "runtime"          => result.runtime.to_s.downcase,
          "can_self_update"  => result.can_self_update?,
          "release_url"      => rel.try(&.release_url),
          "asset_name"       => rel.try(&.asset_name),
          "notes"            => rel.try(&.notes),
        }
        output.puts payload.to_json
      elsif result.update_available && (rel = result.release)
        output.puts "Update available: #{result.current_version} -> #{rel.version}"
        output.puts "Release: #{rel.release_url}"
        if result.can_self_update?
          output.puts "Run `disk-view --self-update --yes` to download and install the AppImage update."
        elsif result.runtime.flatpak?
          output.puts "Update via GNOME Software / Discover or `flatpak update #{Updater::APP_ID}`."
        end
      else
        output.puts "Disk View is up to date (#{result.current_version})."
      end
      return 0
    end

    unless result.update_available && (rel = result.release)
      if json_mode
        output.puts({"updated" => false, "current_version" => result.current_version, "message" => "Already up to date"}.to_json)
      else
        output.puts "Disk View is already up to date (#{result.current_version})."
      end
      return 0
    end

    unless result.can_self_update? && (appimage_path = result.appimage_path)
      msg = if result.runtime.flatpak?
              "Self-update is only available for AppImage builds. Update Flatpak with `flatpak update #{Updater::APP_ID}`."
            elsif !result.runtime.app_image?
              "Self-update is only available when running the AppImage package. Release URL: #{rel.release_url}"
            else
              "Release #{rel.version} does not provide a matching AppImage and SHA-256 asset."
            end
      error.puts "disk-view: #{msg}"
      return 1
    end

    unless assume_yes
      error.puts "disk-view: Update #{result.current_version} -> #{rel.version} ready. Re-run with --yes to install non-interactively."
      return 2
    end

    on_progress = ->(prog : UpdateProgress) {
      output.puts "#{prog.stage}: #{prog.detail}" unless json_mode || prog.detail.empty?
    }
    updated_path = if installer = update_installer
                     installer.call(rel, appimage_path, on_progress)
                   else
                     Updater.install_appimage_update(rel, appimage_path) do |prog|
                       on_progress.call(prog)
                     end
                   end

    if json_mode
      output.puts({
        "updated"          => true,
        "previous_version" => result.current_version,
        "new_version"      => rel.version,
        "appimage_path"    => updated_path,
      }.to_json)
    else
      output.puts "Updated Disk View to #{rel.version} (#{updated_path}). Restart to use the new version."
    end
    0
  rescue ex : UpdateError
    error.puts "disk-view: #{ex.message}"
    1
  rescue ex : Exception
    error.puts "disk-view: Update failed: #{ex.message}"
    1
  end

  private def usage_error(error : IO, message : String) : Int32
    error.puts "disk-view: #{message}\nTry 'disk-view --help' for usage."
    2
  end
end
