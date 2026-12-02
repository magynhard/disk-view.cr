require "spec"
require "../src/cli"

describe DiskView::CLI do
  it "prints help and version" do
    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--help"], output, err).should eq(0)
    output.to_s.should contain("--check-update")
    output.to_s.should contain("--self-update")
    err.to_s.should be_empty

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--version"], output, err).should eq(0)
    output.to_s.strip.should eq(DiskView::VERSION)
    err.to_s.should be_empty
  end

  it "checks for updates in text and json format" do
    rel = DiskView::UpdateReleaseInfo.new(
      version: "0.2.0",
      tag_name: "0.2.0",
      release_url: "https://github.com/magynhard/disk-view.cr/releases/tag/0.2.0",
      notes: "Improvements",
      asset_name: "Disk_View-0.2.0-x86_64.AppImage",
      asset_url: "https://github.com/magynhard/disk-view.cr/releases/download/0.2.0/Disk_View-0.2.0-x86_64.AppImage",
      sha256_url: "https://github.com/magynhard/disk-view.cr/releases/download/0.2.0/Disk_View-0.2.0-x86_64.AppImage.sha256",
      asset_size: 12_000_000_u64
    )
    checker = -> do
      DiskView::UpdateCheckResult.new(
        current_version: "0.1.4",
        update_available: true,
        release: rel,
        runtime: DiskView::RuntimeKind::AppImage,
        appimage_path: "/tmp/Disk_View.AppImage"
      )
    end

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--check-update"], output, err, update_checker: checker).should eq(0)
    output.to_s.should contain("0.1.4 -> 0.2.0")
    output.to_s.should contain("--self-update --yes")
    err.to_s.should be_empty

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--check-update", "--format=json"], output, err, update_checker: checker).should eq(0)
    parsed = JSON.parse(output.to_s)
    parsed["update_available"].as_bool.should be_true
    parsed["latest_version"].as_s.should eq("0.2.0")
    parsed["can_self_update"].as_bool.should be_true
  end

  it "requires --yes for --self-update and executes non-interactively with --yes" do
    rel = DiskView::UpdateReleaseInfo.new(
      version: "0.2.0",
      tag_name: "0.2.0",
      release_url: "https://github.com/magynhard/disk-view.cr/releases/tag/0.2.0",
      notes: "Improvements",
      asset_name: "Disk_View-0.2.0-x86_64.AppImage",
      asset_url: "https://github.com/magynhard/disk-view.cr/releases/download/0.2.0/Disk_View-0.2.0-x86_64.AppImage",
      sha256_url: "https://github.com/magynhard/disk-view.cr/releases/download/0.2.0/Disk_View-0.2.0-x86_64.AppImage.sha256"
    )
    checker = -> do
      DiskView::UpdateCheckResult.new(
        current_version: "0.1.4",
        update_available: true,
        release: rel,
        runtime: DiskView::RuntimeKind::AppImage,
        appimage_path: "/tmp/Disk_View.AppImage"
      )
    end
    installed = false
    installer = ->(_r : DiskView::UpdateReleaseInfo, target : String, on_prog : Proc(DiskView::UpdateProgress, Nil)) do
      installed = true
      on_prog.call(DiskView::UpdateProgress.new("done", 1.0, "Updated."))
      target
    end

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--self-update"], output, err, update_checker: checker, update_installer: installer).should eq(2)
    installed.should be_false
    err.to_s.should contain("--yes")

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--self-update", "--yes", "--format=json"], output, err, update_checker: checker, update_installer: installer).should eq(0)
    installed.should be_true
    parsed = JSON.parse(output.to_s)
    parsed["updated"].as_bool.should be_true
    parsed["new_version"].as_s.should eq("0.2.0")
  end

  it "rejects --self-update in Flatpak mode with a helpful hint" do
    rel = DiskView::UpdateReleaseInfo.new(
      version: "0.2.0",
      tag_name: "0.2.0",
      release_url: "https://github.com/magynhard/disk-view.cr/releases/tag/0.2.0",
      notes: "",
      asset_name: nil,
      asset_url: nil,
      sha256_url: nil
    )
    checker = -> do
      DiskView::UpdateCheckResult.new(
        current_version: "0.1.4",
        update_available: true,
        release: rel,
        runtime: DiskView::RuntimeKind::Flatpak,
        appimage_path: nil
      )
    end

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--self-update", "--yes"], output, err, update_checker: checker).should eq(1)
    err.to_s.should contain("flatpak update de.magynhard.DiskView")
  end

  it "rejects invalid flag combinations" do
    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--check-update", "--yes"], output, err).should eq(2)
    err.to_s.should contain("--yes")

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--unknown"], output, err).should eq(2)
    err.to_s.should contain("Unknown option")
  end
end
