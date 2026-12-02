require "gtk4"

module DiskView
  # GC-safe wrapper for GTK4 GAsyncReadyCallback APIs.
  #
  # Upstream `gi-crystal`'s `AsyncPatternArgPlan` boxes the Crystal callback
  # without registering it in `GICrystal::ClosureDataManager`, allowing the GC
  # to collect the closure while an async launcher is active.
  module GtkAsync
    extend self

    def launch_uri(
      launcher : Gtk::UriLauncher,
      parent : Gtk::Window?,
      cancellable : Gio::Cancellable? = nil,
      &callback : Gtk::UriLauncher, Gio::AsyncResult ->
    ) : Nil
      handler = ->(result : Gio::AsyncResult) {
        callback.call(launcher, result)
      }
      box = ::Box.box(handler)
      GICrystal::ClosureDataManager.register(box)
      cb = ->(_gobject : Void*, result : Void*, user_data : Void*) {
        unboxed = ::Box(Proc(Gio::AsyncResult, Nil)).unbox(user_data)
        GICrystal::ClosureDataManager.deregister(user_data)
        unboxed.call(Gio::AbstractAsyncResult.new(result, :none))
      }.pointer

      LibGtk.gtk_uri_launcher_launch(
        launcher.to_unsafe,
        parent ? parent.to_unsafe : Pointer(Void).null,
        cancellable ? cancellable.to_unsafe : Pointer(Void).null,
        cb,
        box
      )
    end
  end
end
