lib LibGC
  fun set_finalize_on_demand = GC_set_finalize_on_demand(value : LibC::Int) : Void
end

# GTK wrappers must be released on the GTK thread, outside widget operations.
# Otherwise allocations in isolated background workers can run a wrapper's
# finalizer while GTK is using the same object's internal state.
LibGC.set_finalize_on_demand(1)
GLib.timeout(100.milliseconds) do
  LibGC.invoke_finalizers
  true
end

module DiskView::GtkRuntime
  def self.run(application : Gio::Application) : Int32
    # The generated Application#run moves the loop to an isolated thread.
    # GTK must instead stay on the original thread that initialized the toolkit.
    LibGio.g_application_run(application, 0, Pointer(Pointer(LibC::Char)).null)
  end
end
