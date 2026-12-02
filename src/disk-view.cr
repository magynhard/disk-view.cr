require "libadwaita"
require "./i18n"
require "./metadata"
require "./disks"
require "./mount_service"
require "./styles"
require "./gtk_runtime"
require "./window"
require "./cli"

module DiskView
  # Adwaita's default color scheme follows the system, including live changes.
  class App < Adw::Application
    def initialize
      I18n.setup
      super(application_id: APP_ID, flags: Gio::ApplicationFlags::None)
      RESOURCE._register
    end

    @[GObject::Virtual]
    def activate
      I18n.bind_toolkit_domains
      Gtk::IconTheme.for_display(Gdk::Display.default.not_nil!).add_resource_path("/de/magynhard/DiskView/icons")
      Gtk::Window.default_icon_name = APP_ID
      window = active_window || Window.new(self)
      window.present
    end
  end
end

if ARGV.empty?
  exit(DiskView::GtkRuntime.run(DiskView::App.new))
else
  exit(DiskView::CLI.run(ARGV, STDOUT, STDERR))
end
