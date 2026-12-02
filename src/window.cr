require "./gtk_async"
require "./preferences"
require "./updater"

module DiskView
  class Window < Adw::ApplicationWindow
    include I18n
    @rows = Gtk::Box.new(:vertical, 10)
    @status = Gtk::Label.new("")
    @cancellable = Gio::Cancellable.new
    @closed = false
    @drive_rows = {} of String => Adw::ExpanderRow
    @mount_buttons = [] of Gtk::Button
    @mount_busy = false
    @mount_cancellable = Gio::Cancellable.new
    @toasts = Adw::ToastOverlay.new
    @update_banner = Adw::Banner.new("")
    @size_unit = Preferences.load_size_unit
    @size_updates = [] of Proc(Nil)
    @update_state : UpdateState
    @update_runtime : RuntimeKind
    @software_center : SoftwareCenterInfo?
    @auto_check_updates : Bool
    @checking_updates = false
    @pending_update : UpdateCheckResult?
    @update_check_cancellable : Gio::Cancellable?
    @update_install_cancellable : Gio::Cancellable?
    @update_checker : Proc(Gio::Cancellable?, UpdateCheckResult)
    @update_installer : Proc(UpdateReleaseInfo, String, Gio::Cancellable?, Proc(UpdateProgress, Nil), String)
    @software_center_launcher : Proc(SoftwareCenterInfo, Bool)
    @app_relauncher : Proc(String, Bool)

    def initialize(
      app : Gtk::Application,
      @update_state : UpdateState = UpdateState.new,
      update_runtime : RuntimeKind? = nil,
      software_center : SoftwareCenterInfo? = nil,
      @auto_check_updates : Bool = true,
      update_checker : Proc(Gio::Cancellable?, UpdateCheckResult)? = nil,
      update_installer : Proc(UpdateReleaseInfo, String, Gio::Cancellable?, Proc(UpdateProgress, Nil), String)? = nil,
      software_center_launcher : Proc(SoftwareCenterInfo, Bool)? = nil,
      app_relauncher : Proc(String, Bool)? = nil,
    )
      super(application: app, title: "Disk View", default_width: 800, default_height: 540)
      @update_runtime = update_runtime || Updater.detect_runtime
      @software_center = software_center || (@update_runtime.flatpak? ? Updater.detect_software_center : nil)
      rt = @update_runtime
      @update_checker = update_checker || ->(cancel : Gio::Cancellable?) {
        Updater.check_for_update(runtime: rt, cancellable: cancel)
      }
      @update_installer = update_installer || ->(rel : UpdateReleaseInfo, target : String, cancel : Gio::Cancellable?, on_prog : Proc(UpdateProgress, Nil)) {
        Updater.install_appimage_update(rel, target, cancellable: cancel) do |prog|
          on_prog.call(prog)
        end
      }
      @software_center_launcher = software_center_launcher || ->(info : SoftwareCenterInfo) {
        Updater.launch_software_center(info)
      }
      @app_relauncher = app_relauncher || ->(path : String) {
        Updater.relaunch_appimage(path)
      }
      Styles.install(Gdk::Display.default.not_nil!)
      set_size_request(700, 400)
      setup_actions(app)

      header = Adw::HeaderBar.new
      refresh = Gtk::Button.new_from_icon_name("view-refresh-symbolic")
      refresh.tooltip_text = translate("Refresh")
      refresh.action_name = "win.refresh"
      menu = Gtk::MenuButton.new
      menu.icon_name = "open-menu-symbolic"
      menu.primary = true
      menu.tooltip_text = translate("Main menu")
      model = Gio::Menu.new
      model.append(translate("Refresh"), "win.refresh")
      if !@update_runtime.flatpak? || !@software_center.nil?
        model.append(translate("Check for Updates"), "win.check-updates")
      end
      model.append(translate("About Disk View"), "win.about")
      model.append(translate("Close"), "win.close")
      menu.menu_model = model
      header.pack_end(menu)
      header.pack_end(refresh)

      content = Gtk::Box.new(:vertical, 10)
      content.margin_top = 12
      content.margin_bottom = 12
      content.margin_start = 16
      content.margin_end = 16
      heading = Gtk::Box.new(:horizontal, 10)
      title = label(translate("Drives & Partitions"), "title-2")
      title.hexpand = true
      title.valign = :center
      heading.append(title)
      units = Gtk::Box.new(:horizontal, 0)
      units.add_css_class("linked")
      units.tooltip_text = translate("Size units")
      units.valign = :center
      binary = Gtk::ToggleButton.new_with_label("GiB")
      binary.tooltip_text = translate("Gibibytes (GiB)")
      decimal = Gtk::ToggleButton.new_with_label("GB")
      decimal.tooltip_text = translate("Gigabytes (GB)")
      decimal.group = binary
      binary.active = @size_unit.binary?
      decimal.active = @size_unit.decimal?
      { {binary, SizeUnit::Binary}, {decimal, SizeUnit::Decimal} }.each do |button, size_unit|
        button.toggled_signal.connect do
          if button.active?
            @size_unit = size_unit
            @size_updates.each(&.call)
            Preferences.save_size_unit(size_unit)
          end
        end
        units.append(button)
      end
      heading.append(units)
      content.append(heading)
      explanation = label(translate("Used space · refreshes automatically every 15 seconds"), "dim-label")
      explanation.wrap = true
      content.append(explanation)
      content.append(@rows)
      @status.xalign = 0.0
      @status.wrap = true
      @status.add_css_class("dim-label")
      @status.add_css_class("caption")
      content.append(@status)

      scroll = Gtk::ScrolledWindow.new
      scroll.hscrollbar_policy = :never
      scroll.vexpand = true
      scroll.child = content

      @update_banner.name = "update-banner"
      @update_banner.use_markup = false
      @update_banner.revealed = false
      @update_banner.button_clicked_signal.connect do
        if pending = @pending_update
          open_update_dialog(pending)
        end
      end
      style_banner_button(@update_banner, "suggested-action")

      page = Gtk::Box.new(:vertical, 0)
      page.append(@update_banner)
      page.append(scroll)

      toolbar = Adw::ToolbarView.new
      toolbar.add_top_bar(header)
      toolbar.content = page
      @toasts.child = toolbar
      self.content = @toasts

      close_request_signal.connect do
        @closed = true
        @cancellable.cancel
        @mount_cancellable.cancel
        @update_check_cancellable.try(&.cancel)
        @update_install_cancellable.try(&.cancel)
        false
      end
      GLib.timeout(15.seconds) do
        unless @closed
          reload
          true
        else
          false
        end
      end
      reload
      schedule_daily_update_check
    end

    private def setup_actions(app : Gtk::Application)
      refresh = Gio::SimpleAction.new("refresh", nil)
      refresh.activate_signal.connect { reload }
      add_action(refresh)
      check_updates = Gio::SimpleAction.new("check-updates", nil)
      check_updates.activate_signal.connect { handle_check_updates_action }
      add_action(check_updates)
      about = Gio::SimpleAction.new("about", nil)
      about.activate_signal.connect { show_about }
      add_action(about)
      close = Gio::SimpleAction.new("close", nil)
      close.activate_signal.connect { self.close }
      add_action(close)
      app.set_accels_for_action("win.refresh", ["<Primary>r"])
      app.set_accels_for_action("win.about", ["F1"])
      app.set_accels_for_action("win.close", ["<Primary>w"])
    end

    private def show_about
      about = Adw::AboutDialog.new(
        application_name: "Disk View",
        application_icon: APP_ID,
        version: VERSION,
        developer_name: AUTHOR,
        developers: ["#{AUTHOR} <#{AUTHOR_EMAIL}>"],
        website: "https://github.com/magynhard/disk-view.cr",
        issue_url: "https://github.com/magynhard/disk-view.cr/issues",
        comments: translate("Drives, partitions and disk usage at a glance.\nBuilt with Crystal, GTK4 and libadwaita."),
        license_type: Gtk::License::MitX11,
        copyright: "© 2026 #{AUTHOR}"
      )
      about.present(self)
    end

    private def label(text : String, style : String? = nil) : Gtk::Label
      widget = Gtk::Label.new(text)
      widget.xalign = 0.0
      widget.add_css_class(style) if style
      widget
    end

    private def reload
      return if @mount_busy || @closed
      @cancellable.cancel
      @cancellable = Gio::Cancellable.new
      begin
        inventory = Disks.scan
        expanded = @drive_rows.transform_values(&.expanded?)
        @drive_rows.clear
        @mount_buttons.clear
        @size_updates.clear
        while child = @rows.first_child
          @rows.remove(child)
        end
        inventory.drives.each { |drive| add_drive(drive, @cancellable, expanded[drive.name]? || false) }
        unless inventory.other_filesystems.empty?
          @rows.append(label(translate("Other filesystems / Network"), "heading"))
          inventory.other_filesystems.each do |disk|
            group = Gtk::Box.new(:vertical, 0)
            add_filesystem(group, disk, @cancellable) { |_usage| }
            append_frame(group)
          end
        end
        count = inventory.drives.size
        @status.text = translate("%{drives} · Updated %{time}", drives: translate_count("%{count} drive", "%{count} drives", count), time: Time.local.to_s("%H:%M:%S"))
      rescue ex : File::Error
        @status.text = translate("Could not read drives: %{error}", error: ex.message || "")
      end
    end

    private def append_frame(child : Gtk::Widget)
      frame = Gtk::Frame.new(nil)
      frame.child = child
      @rows.append(frame)
    end

    private def usage_row(title : String, metadata : String, indented = false)
      box = Gtk::Box.new(:vertical, 5)
      box.margin_top = 10
      box.margin_bottom = 10
      box.margin_start = indented ? 32 : 12
      box.margin_end = 12

      line = Gtk::Box.new(:horizontal, 10)
      name = label(title, "heading")
      name.hexpand = true
      name.ellipsize = :end
      name.tooltip_text = title
      line.append(name)
      details = label(metadata, "dim-label")
      details.add_css_class("caption")
      line.append(details)
      box.append(line)

      bar = Gtk::ProgressBar.new
      box.append(bar)
      info = label(translate("Reading …"), "caption")
      info.wrap = true
      box.append(info)
      {box, bar, info, line, details}
    end

    private def format_bytes(bytes : UInt64) : String
      DiskView.format_bytes(bytes, @size_unit)
    end

    # Keep the measured bytes and widgets intact when only the unit changes.
    private def track_size_update(&update : -> Nil)
      @size_updates << update
      update.call
    end

    private def mount_button(requests : Array(MountRequest), collective = false, system_filesystem = false, mounted = false) : Gtk::Button
      unmount = if request = requests.first?
                  request.action.unmount?
                else
                  mounted
                end
      button = Gtk::Button.new_from_icon_name(unmount ? "media-eject-symbolic" : "media-playback-start-symbolic")
      button.add_css_class("flat")
      button.valign = :center
      button.sensitive = !requests.empty? && !@mount_busy
      button.tooltip_text = if system_filesystem
                              translate("System filesystems cannot be unmounted here.")
                            elsif requests.empty?
                              translate("No mountable filesystem")
                            elsif collective
                              unmount ? translate("Unmount all filesystems") : translate("Mount all filesystems")
                            else
                              unmount ? translate("Unmount filesystem") : translate("Mount filesystem")
                            end
      button.clicked_signal.connect { start_mount(requests, button) }
      @mount_buttons << button
      button
    end

    private def start_mount(requests : Array(MountRequest), button : Gtk::Button)
      return if @mount_busy || @closed || requests.empty?
      @mount_busy = true
      @mount_buttons.each { |widget| widget.sensitive = false }
      spinner = Gtk::Spinner.new
      spinner.start
      button.child = spinner
      @status.text = requests.first.action.mount? ? translate("Mounting filesystems …") : translate("Unmounting filesystems …")
      MountService.new.run(requests, @mount_cancellable) do |errors|
        @mount_busy = false
        next if @closed
        reload
        if errors.empty?
          @toasts.add_toast(Adw::Toast.new(translate("Filesystem operation completed")))
        else
          dialog = Adw::AlertDialog.new(translate("Filesystem operation failed"), translate("The following operations failed:\n%{errors}", errors: errors.join("\n")))
          dialog.add_response("close", translate("Close"))
          dialog.default_response = "close"
          dialog.close_response = "close"
          dialog.present(self)
        end
      end
    end

    private def set_bar(bar : Gtk::ProgressBar, fraction : Float64)
      bar.fraction = fraction
      if fraction >= 0.9
        bar.add_css_class("disk-usage-critical")
      else
        bar.remove_css_class("disk-usage-critical")
      end
    end

    private def add_drive(drive : Drive, cancellable : Gio::Cancellable, expanded : Bool)
      title = drive.model.empty? ? drive.name : "#{drive.name} · #{drive.model}"
      media = drive.media_description
      title += " · #{media}" unless media.empty?
      filesystems = drive.filesystems.map { |disk| Disks.filesystem_name(disk.filesystem) }.reject(&.empty?).uniq
      title += " · " + filesystems.join(", ") unless filesystems.empty?
      title += " · #{drive.filesystems.first.paths.join(", ")}" unless drive.partitioned || drive.filesystems.first.paths.empty?
      row = Adw::ExpanderRow.new
      row.title = title
      row.use_markup = false
      row.subtitle_lines = 3
      row.title_lines = 1
      icon = case drive.connection
             when "USB", "SD/MMC"
               "drive-removable-media-symbolic"
             else
               drive.rotational == false ? "drive-harddisk-solidstate-symbolic" : "drive-harddisk-symbolic"
             end
      row.add_prefix(Gtk::Image.new_from_icon_name(icon))
      bar = Gtk::ProgressBar.new
      bar.width_request = 90
      bar.valign = :center
      row.add_suffix(bar)
      requests = MountLogic.for_drive(drive)
      system_filesystem = requests.empty? && drive.filesystems.any? { |disk| MountLogic.protected?(disk.paths) }
      row.add_suffix(mount_button(requests, collective: true, system_filesystem: system_filesystem, mounted: drive.filesystems.any? { |disk| !disk.paths.empty? }))
      @drive_rows[drive.name] = row
      usages = Array(Usage?).new(drive.filesystems.size, nil)
      track_size_update do
        update_summary(drive, usages, bar, row)
      end

      drive.filesystems.each_with_index do |disk, index|
        if drive.partitioned
          partition = Gtk::Box.new(:vertical, 0)
          add_filesystem(partition, disk, cancellable, indented: true) do |usage|
            usages[index] = usage
            update_summary(drive, usages, bar, row)
          end
          row.add_row(partition)
        elsif disk.paths.empty?
          track_size_update do
            capacity = translate("%{size} total", size: format_bytes(drive.capacity))
            status = translate("%{state} · Usage unknown", state: disk_status(disk))
            row.subtitle = "#{capacity}\n#{status}"
          end
        else
          # A filesystem directly on a disk does not need a duplicate child row.
          query_usage(disk, cancellable) do |usage, error|
            usages[index] = usage
            update_summary(drive, usages, bar, row)
            track_size_update do
              row.tooltip_text = [disk.paths.join(", "), disk.filesystem, error, row.subtitle].reject(&.empty?).join(" · ")
            end
          end
        end
      end
      row.enable_expansion = drive.partitioned
      row.expanded = expanded && drive.partitioned
      group = Adw::PreferencesGroup.new
      group.add(row)
      @rows.append(group)
    end

    private def update_summary(drive : Drive, usages : Array(Usage?), bar : Gtk::ProgressBar, row : Adw::ExpanderRow)
      summary = Summary.for_drive(drive, usages)
      set_bar(bar, summary.fraction)
      if summary.known_count == 0
        text = if drive.filesystems.all?(&.paths.empty?) && drive.filesystems.any? { |disk| disk.state.not_mounted? && !disk.filesystem.empty? }
                 translate("Not mounted · usage unavailable")
               else
                 translate("Usage unknown · no measurable filesystems")
               end
      else
        text = if summary.complete?
                 translate("%{size} used (%{percent} %%)", size: format_bytes(summary.used), percent: (summary.fraction * 100).round(1))
               else
                 translate("At least %{size} used (%{percent} %%)", size: format_bytes(summary.used), percent: (summary.fraction * 100).round(1))
               end
        text += "\n" + translate("%{size} available", size: format_bytes(summary.available))
        text += " · " + translate("%{size} reserved", size: format_bytes(summary.reserved)) if summary.reserved > 0
        text += " · " + translate("%{known}/%{total} measured", known: summary.known_count, total: summary.filesystem_count) unless summary.complete?
      end
      capacity = translate("%{size} total", size: format_bytes(drive.capacity))
      row.subtitle = "#{capacity} · #{text}"
      tooltip = row.subtitle + "\n" + translate("Usage is relative to the full drive capacity. Unmounted or multi-device filesystems are excluded from the total. Unpartitioned space is not available filesystem space.")
      tooltip += "\n" + translate("Microsoft reserved partitions have no filesystem and are excluded from usage totals.") if drive.filesystems.any? { |disk| !disk.measurable? }
      row.tooltip_text = tooltip
      bar.tooltip_text = tooltip
    end

    private def add_filesystem(group : Gtk::Box, disk : Disk, cancellable : Gio::Cancellable, indented = false, &on_usage : Usage? ->)
      name = disk.source.starts_with?("/dev/") ? File.basename(disk.source) : disk.source
      role = partition_role(disk.metadata.role)
      description = [disk.metadata.label, role].reject(&.empty?).uniq.join(" · ")
      description = disk.metadata.partition_name if description.empty?
      title = [name, description, disk.paths.join(", ")].reject(&.empty?).join(" · ")
      box, bar, info, line, details = usage_row(title, "", indented)
      track_size_update do
        details.text = [Disks.filesystem_name(disk.filesystem), disk.capacity.try { |bytes| format_bytes(bytes) } || ""].reject(&.empty?).join(" · ")
      end
      line.append(mount_button(MountLogic.for_disk(disk), system_filesystem: MountLogic.protected?(disk.paths), mounted: !disk.paths.empty?))
      box.tooltip_text = [title, disk.source, role, disk.metadata.partition_name, disk.metadata.partition_type].reject(&.empty?).uniq.join("\n")
      group.append(box)
      if disk.paths.empty?
        bar.visible = false
        info.text = if !disk.measurable?
                      translate("Reserved partition · no filesystem")
                    else
                      translate("%{state} · Usage unknown", state: disk_status(disk))
                    end
        info.tooltip_text = translate("Mount this filesystem to read its disk usage.") if disk.measurable? && disk.state.not_mounted?
        return
      end

      query_usage(disk, cancellable) do |usage, error|
        if usage
          measured = usage
          track_size_update do
            set_bar(bar, measured.fraction)
            info.text = translate("%{size} used (%{percent} %%)", size: format_bytes(measured.used), percent: (measured.fraction * 100).round(1))
            info.text += " · " + translate("%{size} available", size: format_bytes(measured.available))
            info.text += " · " + translate("%{size} total", size: format_bytes(measured.total)) unless disk.capacity
            info.text += " · " + translate("%{size} reserved", size: format_bytes(measured.reserved)) if measured.reserved > 0
            size = translate("%{size} filesystem size", size: format_bytes(measured.total))
            info.tooltip_text = "#{disk.source} · #{size}\n#{info.text}"
          end
        else
          bar.visible = false
          info.text = translate("Usage unavailable")
          info.tooltip_text = error
        end
        on_usage.call(usage)
      end
    end

    private def disk_status(disk : Disk) : String
      case disk.state
      in .not_mounted?
        translate("Not mounted")
      in .mapped?
        translate("Used by %{devices}", devices: disk.holders.join(", "))
      in .swap?
        translate("Swap (active)")
      in .locked?
        translate("Encrypted (locked)")
      end
    end

    private def partition_role(role : PartitionRole) : String
      case role
      in .unknown?            then ""
      in .microsoft_reserved? then translate("Microsoft reserved (MSR)")
      in .microsoft_data?     then translate("Microsoft basic data")
      in .windows_recovery?   then translate("Windows recovery")
      in .efi_system?         then translate("EFI system partition")
      end
    end

    private def query_usage(disk : Disk, cancellable : Gio::Cancellable, &on_result : Usage?, String ->)
      file = Gio::File.new_for_path(PlatformPaths.host_path(disk.paths.first))
      AsyncCallbacks.query_filesystem_info(file, "filesystem::size,filesystem::free,filesystem::used", cancellable) do |result|
        usage = nil
        error = ""
        begin
          attributes = file.query_filesystem_info_finish(result)
          next if cancellable.is_cancelled
          unless attributes.has_attribute("filesystem::size") && attributes.has_attribute("filesystem::free")
            raise translate("The filesystem does not report disk usage.")
          end
          total = attributes.attribute_uint64("filesystem::size")
          available = attributes.attribute_uint64("filesystem::free").clamp(0_u64, total)
          # GIO reports available space as free; used excludes reserved blocks.
          free = if attributes.has_attribute("filesystem::used")
                   total - attributes.attribute_uint64("filesystem::used").clamp(0_u64, total)
                 else
                   available
                 end
          usage = Usage.new(total, free, available)
        rescue ex
          next if cancellable.is_cancelled
          error = ex.message || translate("Could not read filesystem.")
        end
        on_result.call(usage, error)
      end
    end

    private def style_banner_button(widget : Gtk::Widget, css_class : String)
      widget.add_css_class(css_class) if widget.is_a?(Gtk::Button)
      child = widget.first_child
      while child
        style_banner_button(child, css_class)
        child = child.next_sibling
      end
    end

    private def show_toast(message : String) : Nil
      toast = Adw::Toast.new(message)
      toast.timeout = 4_u32
      @toasts.add_toast(toast)
    end

    private def schedule_daily_update_check : Nil
      return unless @auto_check_updates && @update_runtime.app_image?
      return unless Updater.check_due?(@update_state.last_update_check_at)
      trigger_update_check(manual: false)
    end

    def handle_check_updates_action : Nil
      if @update_runtime.flatpak?
        if sc = @software_center
          unless @software_center_launcher.call(sc)
            show_toast(translate("Could not open %{app}.", app: sc.name))
          end
        end
        return
      end

      trigger_update_check(manual: true)
    end

    def trigger_update_check(manual : Bool) : Nil
      if @checking_updates
        show_toast(translate("Checking for updates…")) if manual
        return
      end

      @checking_updates = true
      @update_check_cancellable.try(&.cancel)
      cancellable = Gio::Cancellable.new
      @update_check_cancellable = cancellable
      show_toast(translate("Checking for updates…")) if manual

      checker = @update_checker
      ch = Channel(UpdateCheckResult | Exception).new(1)
      Fiber::ExecutionContext::Isolated.new("check-updates") do
        outcome : UpdateCheckResult | Exception = begin
          checker.call(cancellable)
        rescue ex : Exception
          ex
        end
        ch.send(outcome)
      end

      GLib.timeout(40.milliseconds) do
        next false if @closed
        select
        when outcome = ch.receive
          @checking_updates = false
          @update_check_cancellable = nil
          case outcome
          when UpdateCheckResult
            @update_state.record_update_check
            if outcome.update_available && (rel = outcome.release)
              @pending_update = outcome
              @update_banner.title = translate("Version %{version} is available", version: rel.version)
              @update_banner.button_label = translate("Update…")
              style_banner_button(@update_banner, "suggested-action")
              @update_banner.revealed = true
              open_update_dialog(outcome) if manual
            else
              @pending_update = nil
              @update_banner.revealed = false
              if manual
                show_toast(translate("Disk View is up to date (%{version}).", version: outcome.current_version))
              end
            end
          when Exception
            if manual && !cancellable.is_cancelled
              show_toast(translate("Could not check for updates: %{reason}", reason: outcome.message || ""))
            end
          end
          false
        else
          true
        end
      end
    end

    private def open_update_dialog(result : UpdateCheckResult) : Nil
      rel = result.release
      return unless rel

      dialog = Adw::Dialog.new
      dialog.title = translate("Update Available")
      dialog.content_width = 500
      dialog.content_height = 440

      toolbar = Adw::ToolbarView.new
      header = Adw::HeaderBar.new
      toolbar.add_top_bar(header)

      body = Gtk::Box.new(:vertical, 14)
      body.margin_top = 12
      body.margin_bottom = 18
      body.margin_start = 18
      body.margin_end = 18

      info_group = Adw::PreferencesGroup.new
      ver_row = Adw::ActionRow.new(use_markup: false)
      ver_row.title = translate("New Version")
      ver_row.subtitle = "#{result.current_version} → #{rel.version}"
      info_group.add(ver_row)

      if result.can_self_update? && (asset_name = rel.asset_name)
        pkg_row = Adw::ActionRow.new(use_markup: false)
        pkg_row.title = translate("Package")
        pkg_row.subtitle = rel.asset_size > 0 ? "#{asset_name} (#{Updater.format_bytes(rel.asset_size)})" : asset_name
        info_group.add(pkg_row)
      end
      body.append(info_group)

      unless rel.notes.empty?
        notes_heading = Gtk::Label.new(translate("What's New"))
        notes_heading.halign = :start
        notes_heading.add_css_class("heading")
        body.append(notes_heading)

        notes_scroll = Gtk::ScrolledWindow.new
        notes_scroll.hscrollbar_policy = :never
        notes_scroll.vexpand = true
        notes_scroll.min_content_height = 130

        notes_view = Gtk::TextView.new
        notes_view.editable = false
        notes_view.cursor_visible = false
        notes_view.wrap_mode = :word_char
        notes_view.add_css_class("update-notes-view")
        notes_view.buffer.text = rel.notes
        notes_scroll.child = notes_view
        body.append(notes_scroll)
      end

      progress_box = Gtk::Box.new(:vertical, 6)
      progress_box.visible = false

      status_lbl = Gtk::Label.new("")
      status_lbl.name = "update-status-label"
      status_lbl.halign = :start
      status_lbl.wrap = true
      status_lbl.add_css_class("dim-label")
      progress_box.append(status_lbl)

      progress_bar = Gtk::ProgressBar.new
      progress_bar.name = "update-progress-bar"
      progress_bar.show_text = true
      progress_box.append(progress_bar)
      body.append(progress_box)

      err_card = Gtk::Box.new(:vertical, 4)
      err_card.name = "update-error-card"
      err_card.add_css_class("update-error-card")
      err_card.visible = false
      err_lbl = Gtk::Label.new("")
      err_lbl.halign = :start
      err_lbl.wrap = true
      err_lbl.selectable = true
      err_card.append(err_lbl)
      body.append(err_card)

      btn_box = Gtk::Box.new(:horizontal, 10)
      btn_box.halign = :end
      btn_box.margin_top = 4

      if result.can_self_update? && result.appimage_path
        resolved_appimage = result.appimage_path.not_nil!
        updating = false
        updated_path : String? = nil

        cancel_btn = Gtk::Button.new(label: translate("Later"))
        cancel_btn.name = "update-cancel-button"
        cancel_btn.add_css_class("pill")

        install_btn = Gtk::Button.new(label: translate("Download & Install"))
        install_btn.name = "update-install-button"
        install_btn.add_css_class("suggested-action")
        install_btn.add_css_class("pill")

        restart_btn = Gtk::Button.new(label: translate("Restart Now"))
        restart_btn.name = "update-restart-button"
        restart_btn.add_css_class("suggested-action")
        restart_btn.add_css_class("pill")
        restart_btn.visible = false

        cancel_btn.clicked_signal.connect do
          if updating
            @update_install_cancellable.try(&.cancel)
            status_lbl.text = translate("Cancelling update…")
            cancel_btn.sensitive = false
          else
            dialog.close
          end
        end

        restart_btn.clicked_signal.connect do
          path_to_launch = (up = updated_path) ? up : resolved_appimage
          dialog.close
          @app_relauncher.call(path_to_launch)
          self.close
        end

        install_btn.clicked_signal.connect do
          next if updating
          updating = true
          dialog.can_close = false
          err_card.visible = false
          progress_box.visible = true
          progress_bar.fraction = 0.0
          progress_bar.text = "0%"
          status_lbl.text = translate("Downloading update…")
          install_btn.sensitive = false
          cancel_btn.label = translate("Cancel")

          cancellable = Gio::Cancellable.new
          @update_install_cancellable = cancellable
          installer_fn = @update_installer
          prog_ch = Channel(UpdateProgress).new(32)
          done_ch = Channel(String | Exception).new(1)

          Fiber::ExecutionContext::Isolated.new("install-appimage-update") do
            res : String | Exception = begin
              installer_fn.call(
                rel,
                resolved_appimage,
                cancellable,
                ->(prog : UpdateProgress) { prog_ch.send(prog) }
              )
            rescue ex : Exception
              ex
            end
            done_ch.send(res)
          end

          GLib.timeout(40.milliseconds) do
            next false if @closed

            loop do
              select
              when prog = prog_ch.receive
                progress_bar.fraction = prog.fraction.clamp(0.0, 1.0)
                progress_bar.text = "#{(prog.fraction.clamp(0.0, 1.0) * 100.0).round(0).to_i}%"
                status_lbl.text = case prog.stage
                                  when "downloading" then translate("Downloading update…")
                                  when "verifying"   then translate("Verifying SHA-256 checksum…")
                                  when "installing"  then translate("Installing update…")
                                  else                    prog.detail
                                  end
              else
                break
              end
            end

            select
            when outcome = done_ch.receive
              updating = false
              dialog.can_close = true
              @update_install_cancellable = nil
              cancel_btn.sensitive = true
              cancel_btn.label = translate("Later")

              case outcome
              when String
                updated_path = outcome
                @pending_update = nil
                @update_banner.revealed = false
                progress_bar.fraction = 1.0
                progress_bar.text = "100%"
                status_lbl.text = translate("Update installed. Restart Disk View to use version %{version}.", version: rel.version)
                install_btn.visible = false
                restart_btn.visible = true
              when Exception
                if cancellable.is_cancelled
                  progress_box.visible = false
                  install_btn.sensitive = true
                else
                  progress_box.visible = false
                  err_lbl.text = outcome.message || translate("Update failed.")
                  err_card.visible = true
                  install_btn.sensitive = true
                end
              end
              false
            else
              true
            end
          end
        end

        btn_box.append(cancel_btn)
        btn_box.append(install_btn)
        btn_box.append(restart_btn)
      else
        hint_lbl = Gtk::Label.new(translate("In-app updates are only available for the AppImage package."))
        hint_lbl.halign = :start
        hint_lbl.wrap = true
        hint_lbl.add_css_class("dim-label")
        body.append(hint_lbl)

        close_btn = Gtk::Button.new(label: translate("Close"))
        close_btn.add_css_class("pill")
        close_btn.clicked_signal.connect { dialog.close }

        open_btn = Gtk::Button.new(label: translate("Open Release Page"))
        open_btn.name = "update-open-release-button"
        open_btn.add_css_class("suggested-action")
        open_btn.add_css_class("pill")
        open_btn.clicked_signal.connect do
          open_release_uri(rel.release_url)
          dialog.close
        end

        btn_box.append(close_btn)
        btn_box.append(open_btn)
      end

      body.append(btn_box)
      toolbar.content = body
      dialog.child = toolbar
      dialog.present(self)
    end

    private def open_release_uri(url : String) : Nil
      launcher = Gtk::UriLauncher.new(url)
      GtkAsync.launch_uri(launcher, self) do |_source, result|
        begin
          launcher.launch_finish(result)
        rescue
          show_toast(translate("Could not open release page."))
        end
      end
    end
  end
end
