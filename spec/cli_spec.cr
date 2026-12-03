require "spec"
require "../src/cli"

private def sample_inventory : DiskView::Inventory
  efi = DiskView::Disk.new(
    source: "/dev/nvme0n1p1",
    paths: ["/boot/efi"],
    filesystem: "vfat",
    capacity: 536_870_912_u64,
    device_id: "259:1",
    metadata: DiskView::BlockMetadata.new(
      filesystem: "vfat",
      label: "EFI",
      partition_name: "EFI System",
      partition_type: "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
    )
  )
  msr = DiskView::Disk.new(
    source: "/dev/nvme0n1p2",
    paths: [] of String,
    filesystem: "",
    capacity: 16_777_216_u64,
    state: DiskView::DiskState::NotMounted,
    device_id: "259:2",
    metadata: DiskView::BlockMetadata.new(
      partition_name: "Microsoft reserved partition",
      partition_type: "e3c9e316-0b5c-4db8-817d-f92df00215ae"
    )
  )
  root = DiskView::Disk.new(
    source: "/dev/nvme0n1p3",
    paths: ["/", "/var/home"],
    filesystem: "ext4",
    capacity: 1_000_000_000_000_u64,
    device_id: "259:3",
    metadata: DiskView::BlockMetadata.new(
      filesystem: "ext4",
      label: "LinuxRoot"
    )
  )
  swap = DiskView::Disk.new(
    source: "/dev/nvme0n1p4",
    paths: [] of String,
    filesystem: "swap",
    capacity: 8_589_934_592_u64,
    state: DiskView::DiskState::Swap,
    device_id: "259:4",
    metadata: DiskView::BlockMetadata.new(filesystem: "swap")
  )
  nvme = DiskView::Drive.new(
    name: "nvme0n1",
    model: "Samsung SSD 990 PRO",
    capacity: 1_024_000_000_000_u64,
    filesystems: [efi, msr, root, swap],
    partitioned: true,
    rotational: false,
    connection: "NVMe"
  )

  usb_disk = DiskView::Disk.new(
    source: "/dev/sdb",
    paths: [] of String,
    filesystem: "ntfs3",
    capacity: 64_000_000_000_u64,
    state: DiskView::DiskState::NotMounted,
    device_id: "8:16",
    metadata: DiskView::BlockMetadata.new(filesystem: "ntfs3", label: "BackupUSB")
  )
  usb = DiskView::Drive.new(
    name: "sdb",
    model: "SanDisk Ultra",
    capacity: 64_000_000_000_u64,
    filesystems: [usb_disk],
    partitioned: false,
    rotational: true,
    connection: "USB"
  )

  nas = DiskView::Disk.new(
    source: "//nas.local/media",
    paths: ["/mnt/media"],
    filesystem: "cifs"
  )

  DiskView::Inventory.new([nvme, usb], [nas])
end

private def sample_usage_loader : Proc(DiskView::Disk, {DiskView::Usage?, String?})
  ->(disk : DiskView::Disk) : {DiskView::Usage?, String?} do
    case disk.source
    when "/dev/nvme0n1p1"
      {DiskView::Usage.new(536_870_912_u64, 486_870_912_u64, 486_870_912_u64), nil}
    when "/dev/nvme0n1p3"
      {DiskView::Usage.new(1_000_000_000_000_u64, 600_000_000_000_u64, 550_000_000_000_u64), nil}
    when "//nas.local/media"
      {DiskView::Usage.new(4_000_000_000_000_u64, 2_800_000_000_000_u64, 2_800_000_000_000_u64), nil}
    else
      {nil, nil}
    end
  end
end

describe DiskView::CLI do
  it "prints help and version" do
    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--help"], output, err).should eq(0)
    output.to_s.should contain("--summary")
    output.to_s.should contain("--details")
    output.to_s.should contain("--units=gb|gib")
    output.to_s.should contain("--check-update")
    output.to_s.should contain("--self-update")
    err.to_s.should be_empty

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--version"], output, err).should eq(0)
    output.to_s.strip.should eq(DiskView::VERSION)
    err.to_s.should be_empty
  end

  it "prints plain-text summary and detailed reports with gb and gib units" do
    inv_loader = -> { sample_inventory }
    usage_loader = sample_usage_loader

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--summary"], output, err, inventory_loader: inv_loader, usage_loader: usage_loader).should eq(0)
    err.to_s.should be_empty
    text = output.to_s
    text.should contain("Disk View — Summary")
    text.should contain("nvme0n1 · Samsung SSD 990 PRO · SSD · NVMe")
    text.should contain("Capacity: 1.0 TB")
    text.should contain("Filesystems: FAT, ext4, swap")
    text.should contain("sdb · SanDisk Ultra · USB")
    text.should contain("Not mounted · usage unavailable")
    text.should contain("Other filesystems / Network")
    text.should contain("//nas.local/media · /mnt/media · cifs")

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--details", "--units=gib"], output, err, inventory_loader: inv_loader, usage_loader: usage_loader).should eq(0)
    err.to_s.should be_empty
    details = output.to_s
    details.should contain("Disk View — Detailed report")
    details.should contain("GiB")
    details.should contain("nvme0n1p1 · EFI · EFI system partition · /boot/efi")
    details.should contain("Role: EFI system partition")
    details.should contain("Reserved partition · no filesystem")
    details.should contain("Mount points: /, /var/home")
    details.should contain("State: Swap (active)")
    details.should contain("Label: BackupUSB")
  end

  it "prints machine-readable JSON for --summary and --details" do
    inv_loader = -> { sample_inventory }
    usage_loader = sample_usage_loader

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--summary", "--format=json"], output, err, inventory_loader: inv_loader, usage_loader: usage_loader).should eq(0)
    err.to_s.should be_empty
    summary = JSON.parse(output.to_s)
    summary["schema_version"].as_i.should eq(1)
    summary["report"].as_s.should eq("summary")
    summary["drives"].as_a.size.should eq(2)
    summary["drives"][0]["name"].as_s.should eq("nvme0n1")
    summary["drives"][0]["capacity_bytes"].as_i64.should eq(1_024_000_000_000_i64)
    summary["drives"][0]["summary"]["used_bytes"].as_i64.should eq(400_050_000_000_i64)
    summary["drives"][0]["summary"]["reserved_bytes"].as_i64.should eq(50_000_000_000_i64)
    summary["drives"][0]["summary"]["complete"].as_bool.should be_false
    summary["drives"][0]["partitions"]?.should be_nil
    summary["other_filesystems"].as_a.size.should eq(1)
    summary["other_filesystems"][0]["usage"]["used_percent"].as_f.should eq(30.0)

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--details", "--format=json"], output, err, inventory_loader: inv_loader, usage_loader: usage_loader).should eq(0)
    err.to_s.should be_empty
    details = JSON.parse(output.to_s)
    details["schema_version"].as_i.should eq(1)
    details["report"].as_s.should eq("details")
    parts = details["drives"][0]["partitions"].as_a
    parts.size.should eq(4)
    parts[0]["role"].as_s.should eq("efi_system")
    parts[0]["state"].as_s.should eq("mounted")
    parts[1]["role"].as_s.should eq("microsoft_reserved")
    parts[1]["state"].as_s.should eq("reserved")
    parts[1]["measurable"].as_bool.should be_false
    parts[2]["mount_points"].as_a.map(&.as_s).should eq(["/", "/var/home"])
    parts[2]["usage"]["reserved_bytes"].as_i64.should eq(50_000_000_000_i64)
    parts[3]["state"].as_s.should eq("swap")
  end

  it "handles empty inventories and scan failures cleanly" do
    output = IO::Memory.new
    err = IO::Memory.new
    empty = -> { DiskView::Inventory.new([] of DiskView::Drive, [] of DiskView::Disk) }
    DiskView::CLI.run(["--summary"], output, err, inventory_loader: empty).should eq(0)
    output.to_s.should contain("No drives detected")
    err.to_s.should be_empty

    output = IO::Memory.new
    err = IO::Memory.new
    failing = -> : DiskView::Inventory { raise File::AccessDeniedError.new("Permission denied", file: "/proc/self/mountinfo") }
    DiskView::CLI.run(["--details"], output, err, inventory_loader: failing).should eq(1)
    err.to_s.should contain("Could not produce the disk report")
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
        current_version: "0.1.5",
        update_available: true,
        release: rel,
        runtime: DiskView::RuntimeKind::AppImage,
        appimage_path: "/tmp/Disk_View.AppImage"
      )
    end

    output = IO::Memory.new
    err = IO::Memory.new
    DiskView::CLI.run(["--check-update"], output, err, update_checker: checker).should eq(0)
    output.to_s.should contain("0.1.5 -> 0.2.0")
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
        current_version: "0.1.5",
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
        current_version: "0.1.5",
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
    [
      {["--summary", "--details"], "Choose exactly one"},
      {["--summary", "--check-update"], "cannot be combined"},
      {["--check-update", "--units=gib"], "--units cannot be combined"},
      {["--summary", "--units=tb"], "Expected --units=gb or --units=gib"},
      {["--summary", "--yes"], "--yes"},
      {["--check-update", "--yes"], "--yes"},
      {["--format=json"], "Choose --summary"},
      {["--unknown"], "Unknown option"},
    ].each do |args, expected_err|
      output = IO::Memory.new
      err = IO::Memory.new
      DiskView::CLI.run(args, output, err).should eq(2)
      err.to_s.should contain(expected_err)
    end
  end
end
