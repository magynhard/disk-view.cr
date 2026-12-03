require "json"
require "gi-crystal/gio"
require "./disks"

module DiskView
  record DiskMeasurement, disk : Disk, usage : Usage? = nil, error : String? = nil

  record DriveMeasurement,
    drive : Drive,
    summary : Summary,
    filesystems : Array(DiskMeasurement)

  record ReportSnapshot,
    drives : Array(DriveMeasurement),
    other_filesystems : Array(DiskMeasurement)

  module CLIReport
    extend self

    SCHEMA_VERSION = 1

    def query_usage(disk : Disk) : {Usage?, String?}
      return {nil, nil} if disk.paths.empty?
      file = Gio::File.new_for_path(PlatformPaths.host_path(disk.paths.first))
      attributes = file.query_filesystem_info("filesystem::size,filesystem::free,filesystem::used", nil)
      unless attributes.has_attribute("filesystem::size") && attributes.has_attribute("filesystem::free")
        return {nil, "The filesystem does not report disk usage."}
      end
      total = attributes.attribute_uint64("filesystem::size")
      available = attributes.attribute_uint64("filesystem::free").clamp(0_u64, total)
      # GIO reports available space as free; used excludes reserved blocks.
      free = if attributes.has_attribute("filesystem::used")
               total - attributes.attribute_uint64("filesystem::used").clamp(0_u64, total)
             else
               available
             end
      {Usage.new(total, free, available), nil}
    rescue ex
      {nil, ex.message || "Could not read filesystem."}
    end

    def measure(
      inventory : Inventory,
      usage_loader : Proc(Disk, {Usage?, String?})? = nil,
    ) : ReportSnapshot
      loader = usage_loader || ->(disk : Disk) { query_usage(disk) }

      drives = inventory.drives.map do |drive|
        measurements = drive.filesystems.map do |disk|
          usage, err = loader.call(disk)
          DiskMeasurement.new(disk, usage, err)
        end
        summary = Summary.for_drive(drive, measurements.map(&.usage))
        DriveMeasurement.new(drive, summary, measurements)
      end

      others = inventory.other_filesystems.map do |disk|
        usage, err = loader.call(disk)
        DiskMeasurement.new(disk, usage, err)
      end

      ReportSnapshot.new(drives, others)
    end

    def plain_text(snapshot : ReportSnapshot, *, details : Bool, size_unit : SizeUnit = SizeUnit::Decimal) : String
      title = details ? "Disk View — Detailed report" : "Disk View — Summary"
      lines = [title, "=" * title.size]

      lines << ""
      lines << "Drives"
      lines << "------"

      if snapshot.drives.empty?
        lines << ""
        lines << "  No drives detected"
      else
        snapshot.drives.each do |entry|
          lines << ""
          if details
            append_drive_details(lines, entry, size_unit)
          else
            append_drive_summary(lines, entry, size_unit)
          end
        end
      end

      unless snapshot.other_filesystems.empty?
        lines << ""
        lines << "Other filesystems / Network"
        lines << "---------------------------"
        snapshot.other_filesystems.each do |entry|
          lines << ""
          if details
            append_filesystem_details(lines, entry, size_unit, indent: "  ")
          else
            append_other_summary(lines, entry, size_unit)
          end
        end
      end

      lines.join("\n").gsub(/[\x00-\x09\x0b-\x1f\x7f-\x{9f}]/, "")
    end

    def json_report(snapshot : ReportSnapshot, *, details : Bool) : String
      if details
        {
          schema_version:    SCHEMA_VERSION,
          report:            "details",
          drives:            snapshot.drives.map { |entry| drive_details_json(entry) },
          other_filesystems: snapshot.other_filesystems.map { |entry| filesystem_details_json(entry) },
        }.to_json
      else
        {
          schema_version:    SCHEMA_VERSION,
          report:            "summary",
          drives:            snapshot.drives.map { |entry| drive_summary_json(entry) },
          other_filesystems: snapshot.other_filesystems.map { |entry| other_summary_json(entry) },
        }.to_json
      end
    end

    private def append_drive_summary(lines : Array(String), entry : DriveMeasurement, size_unit : SizeUnit) : Nil
      drive = entry.drive
      heading_parts = [drive.name]
      heading_parts << drive.model unless drive.model.empty?
      media = drive.media_description
      heading_parts << media unless media.empty?
      lines << "  #{heading_parts.join(" · ")}"
      lines << "    Capacity: #{DiskView.format_bytes(drive.capacity, size_unit)}"
      lines << "    Usage: #{format_drive_summary(entry, size_unit)}"
      fs_list = drive.filesystems.map { |disk| Disks.filesystem_name(disk.filesystem) }.reject(&.empty?).uniq
      lines << "    Filesystems: #{fs_list.join(", ")}" unless fs_list.empty?
      if !drive.partitioned && (first = drive.filesystems.first?) && !first.paths.empty?
        lines << "    Mount points: #{first.paths.join(", ")}"
      end
    end

    private def append_drive_details(lines : Array(String), entry : DriveMeasurement, size_unit : SizeUnit) : Nil
      drive = entry.drive
      heading = drive.model.empty? ? drive.name : "#{drive.name} · #{drive.model}"
      lines << "  #{heading}"
      lines << "    Device: /dev/#{drive.name}"
      media = drive.media_description
      lines << "    Media: #{media}" unless media.empty?
      lines << "    Capacity: #{DiskView.format_bytes(drive.capacity, size_unit)}"
      lines << "    Partitioned: #{drive.partitioned ? "Yes" : "No"}"
      lines << "    Summary: #{format_drive_summary(entry, size_unit)}"

      if drive.partitioned
        lines << "    Partitions:"
        entry.filesystems.each do |fs|
          append_filesystem_details(lines, fs, size_unit, indent: "      ")
        end
      elsif fs = entry.filesystems.first?
        append_single_filesystem_fields(lines, fs, size_unit, indent: "    ")
      end
    end

    private def append_other_summary(lines : Array(String), entry : DiskMeasurement, size_unit : SizeUnit) : Nil
      disk = entry.disk
      fs_name = Disks.filesystem_name(disk.filesystem)
      heading_parts = [disk.source]
      heading_parts << disk.paths.join(", ") unless disk.paths.empty?
      heading_parts << fs_name unless fs_name.empty?
      lines << "  #{heading_parts.join(" · ")}"
      lines << "    Usage: #{format_filesystem_usage(entry, size_unit)}"
    end

    private def append_filesystem_details(lines : Array(String), entry : DiskMeasurement, size_unit : SizeUnit, *, indent : String) : Nil
      disk = entry.disk
      name = disk.source.starts_with?("/dev/") ? File.basename(disk.source) : disk.source
      role = role_label(disk.metadata.role)
      description = [disk.metadata.label, role].reject(&.empty?).uniq.join(" · ")
      description = disk.metadata.partition_name if description.empty?
      title = [name, description, disk.paths.join(", ")].reject(&.empty?).join(" · ")
      lines << "#{indent}#{title}"
      append_single_filesystem_fields(lines, entry, size_unit, indent: "#{indent}  ")
    end

    private def append_single_filesystem_fields(lines : Array(String), entry : DiskMeasurement, size_unit : SizeUnit, *, indent : String) : Nil
      disk = entry.disk
      lines << "#{indent}Source: #{disk.source}"
      fs_name = Disks.filesystem_name(disk.filesystem)
      lines << "#{indent}Filesystem: #{fs_name}" unless fs_name.empty?
      lines << "#{indent}Label: #{disk.metadata.label}" unless disk.metadata.label.empty?
      role = role_label(disk.metadata.role)
      lines << "#{indent}Role: #{role}" unless role.empty?
      if !disk.metadata.partition_name.empty? && disk.metadata.partition_name != disk.metadata.label
        lines << "#{indent}Partition name: #{disk.metadata.partition_name}"
      end
      lines << "#{indent}Partition type: #{disk.metadata.partition_type}" unless disk.metadata.partition_type.empty?
      if cap = disk.capacity
        lines << "#{indent}Capacity: #{DiskView.format_bytes(cap, size_unit)}"
      end
      if disk.paths.empty?
        lines << "#{indent}State: #{disk_state_label(disk)}"
      else
        lines << "#{indent}Mount points: #{disk.paths.join(", ")}"
        lines << "#{indent}Usage: #{format_filesystem_usage(entry, size_unit)}"
      end
    end

    private def format_drive_summary(entry : DriveMeasurement, size_unit : SizeUnit) : String
      drive = entry.drive
      summary = entry.summary
      if summary.known_count == 0
        if drive.filesystems.all?(&.paths.empty?) && drive.filesystems.any? { |disk| disk.state.not_mounted? && !disk.filesystem.empty? }
          return "Not mounted · usage unavailable"
        end
        return "Usage unknown · no measurable filesystems"
      end

      percent = (summary.fraction * 100.0).round(1)
      used_str = DiskView.format_bytes(summary.used, size_unit)
      avail_str = DiskView.format_bytes(summary.available, size_unit)
      parts = [
        summary.complete? ? "#{used_str} used (#{percent} %)" : "At least #{used_str} used (#{percent} %)",
        "#{avail_str} available",
      ]
      parts << "#{DiskView.format_bytes(summary.reserved, size_unit)} reserved" if summary.reserved > 0
      parts << "#{summary.known_count}/#{summary.filesystem_count} measured" unless summary.complete?
      parts.join(" · ")
    end

    private def format_filesystem_usage(entry : DiskMeasurement, size_unit : SizeUnit) : String
      if usage = entry.usage
        percent = (usage.fraction * 100.0).round(1)
        parts = [
          "#{DiskView.format_bytes(usage.used, size_unit)} used (#{percent} %)",
          "#{DiskView.format_bytes(usage.available, size_unit)} available",
        ]
        parts << "#{DiskView.format_bytes(usage.total, size_unit)} total" unless entry.disk.capacity
        parts << "#{DiskView.format_bytes(usage.reserved, size_unit)} reserved" if usage.reserved > 0
        parts.join(" · ")
      elsif err = entry.error
        "Usage unavailable (#{err})"
      else
        "Usage unavailable"
      end
    end

    private def disk_state_label(disk : Disk) : String
      return "Reserved partition · no filesystem" unless disk.measurable?
      case disk.state
      in .not_mounted? then "Not mounted"
      in .mapped?      then "Used by #{disk.holders.join(", ")}"
      in .swap?        then "Swap (active)"
      in .locked?      then "Encrypted (locked)"
      end
    end

    private def disk_state_id(disk : Disk) : String
      return "mounted" unless disk.paths.empty?
      return "reserved" unless disk.measurable?
      case disk.state
      in .not_mounted? then "not_mounted"
      in .mapped?      then "mapped"
      in .swap?        then "swap"
      in .locked?      then "locked"
      end
    end

    private def role_label(role : PartitionRole) : String
      case role
      in .unknown?            then ""
      in .microsoft_reserved? then "Microsoft reserved (MSR)"
      in .microsoft_data?     then "Microsoft basic data"
      in .windows_recovery?   then "Windows recovery"
      in .efi_system?         then "EFI system partition"
      end
    end

    private def role_id(role : PartitionRole) : String?
      case role
      in .unknown?            then nil
      in .microsoft_reserved? then "microsoft_reserved"
      in .microsoft_data?     then "microsoft_data"
      in .windows_recovery?   then "windows_recovery"
      in .efi_system?         then "efi_system"
      end
    end

    private def usage_json(usage : Usage?)
      return nil unless usage
      {
        total_bytes:     usage.total,
        used_bytes:      usage.used,
        free_bytes:      usage.free,
        available_bytes: usage.available,
        reserved_bytes:  usage.reserved,
        used_percent:    (usage.fraction * 100.0).round(1),
      }
    end

    private def summary_json(summary : Summary)
      {
        capacity_bytes:         summary.capacity,
        used_bytes:             summary.used,
        available_bytes:        summary.available,
        reserved_bytes:         summary.reserved,
        used_percent:           (summary.fraction * 100.0).round(1),
        known_filesystems:      summary.known_count,
        measurable_filesystems: summary.filesystem_count,
        complete:               summary.complete?,
      }
    end

    private def drive_summary_json(entry : DriveMeasurement)
      drive = entry.drive
      {
        name:           drive.name,
        device:         "/dev/#{drive.name}",
        model:          drive.model,
        connection:     drive.connection,
        media:          drive.media_description,
        rotational:     drive.rotational,
        partitioned:    drive.partitioned,
        capacity_bytes: drive.capacity,
        filesystems:    drive.filesystems.map { |disk| Disks.filesystem_name(disk.filesystem) }.reject(&.empty?).uniq,
        summary:        summary_json(entry.summary),
      }
    end

    private def drive_details_json(entry : DriveMeasurement)
      drive_summary_json(entry).merge({
        partitions: entry.filesystems.map { |fs| filesystem_details_json(fs) },
      })
    end

    private def other_summary_json(entry : DiskMeasurement)
      disk = entry.disk
      {
        source:       disk.source,
        filesystem:   Disks.filesystem_name(disk.filesystem),
        mount_points: disk.paths,
        usage:        usage_json(entry.usage),
      }
    end

    private def filesystem_details_json(entry : DiskMeasurement)
      disk = entry.disk
      name = disk.source.starts_with?("/dev/") ? File.basename(disk.source) : disk.source
      {
        name:           name,
        source:         disk.source,
        device_id:      disk.device_id,
        filesystem:     Disks.filesystem_name(disk.filesystem),
        raw_filesystem: disk.filesystem,
        label:          disk.metadata.label,
        partition_name: disk.metadata.partition_name,
        partition_type: disk.metadata.partition_type,
        role:           role_id(disk.metadata.role),
        state:          disk_state_id(disk),
        mounted:        !disk.paths.empty?,
        measurable:     disk.measurable?,
        mount_points:   disk.paths,
        holders:        disk.holders,
        capacity_bytes: disk.capacity,
        usage:          usage_json(entry.usage),
        usage_error:    entry.error,
      }
    end
  end
end
