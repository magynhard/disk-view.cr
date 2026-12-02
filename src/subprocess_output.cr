require "gi-crystal/gio"

module DiskView::SubprocessOutput
  extend self

  record CommandResult, exit_status : Int32, stdout : String, stderr : String do
    def success? : Bool
      exit_status == 0
    end
  end

  def run(
    arguments : Array(String),
    environment : Hash(String, String) = {} of String => String,
    stdin_data : String? = nil,
    cancellable : Gio::Cancellable? = nil,
    cwd : String? = nil,
  ) : CommandResult
    flags = Gio::SubprocessFlags::StdoutPipe | Gio::SubprocessFlags::StderrPipe
    flags |= Gio::SubprocessFlags::StdinPipe if stdin_data
    launcher = Gio::SubprocessLauncher.new(flags)
    launcher.cwd = cwd if cwd
    environment.each { |name, value| launcher.setenv(name, value, true) }
    process = launcher.spawnv(arguments)
    communicate(process, stdin_data, cancellable)
  end

  # Runs a subprocess merging stderr into stdout and streams chunks to the
  # callback as they arrive. Safe from `Fiber::ExecutionContext::Isolated`
  # while GTK occupies the main thread.
  def stream(
    arguments : Array(String),
    environment : Hash(String, String) = {} of String => String,
    cwd : String? = nil,
    cancellable : Gio::Cancellable? = nil,
    &on_chunk : String ->
  ) : CommandResult
    flags = Gio::SubprocessFlags::StdoutPipe | Gio::SubprocessFlags::StderrMerge
    launcher = Gio::SubprocessLauncher.new(flags)
    launcher.cwd = cwd if cwd
    environment.each { |name, value| launcher.setenv(name, value, true) }
    process = launcher.spawnv(arguments)

    output = String::Builder.new
    if pipe = process.stdout_pipe
      begin
        loop do
          gbytes = pipe.read_bytes(4096_u64, cancellable)
          chunk = extract_bytes(gbytes.to_unsafe)
          break if chunk.empty?
          output << chunk
          on_chunk.call(chunk)
        end
      rescue ex
        process.force_exit if cancellable.try(&.is_cancelled)
        raise ex
      end
    end

    process.force_exit if cancellable.try(&.is_cancelled)
    process.wait(cancellable)
    status = process.if_exited ? process.exit_status : (process.successful ? 0 : 1)
    CommandResult.new(status, output.to_s, "")
  end

  def communicate(
    process : Gio::Subprocess,
    stdin_data : String? = nil,
    cancellable : Gio::Cancellable? = nil,
  ) : CommandResult
    input_bytes = stdin_data ? GLib::Bytes.new(stdin_data.to_unsafe, stdin_data.bytesize) : nil
    stdout_ptr = Pointer(Void).null
    stderr_ptr = Pointer(Void).null
    error = Pointer(LibGLib::Error).null
    begin
      LibGio.g_subprocess_communicate(
        process,
        input_bytes ? input_bytes.to_unsafe : Pointer(Void).null,
        cancellable.try(&.to_unsafe) || Pointer(Void).null,
        pointerof(stdout_ptr),
        pointerof(stderr_ptr),
        pointerof(error)
      )
      unless error.null?
        process.force_exit if cancellable.try(&.is_cancelled)
        GLib.raise_gerror(error)
      end
      stdout_str = extract_bytes(stdout_ptr)
      stderr_str = extract_bytes(stderr_ptr)
      status = process.if_exited ? process.exit_status : (process.successful ? 0 : 1)
      CommandResult.new(status, stdout_str, stderr_str)
    ensure
      LibGLib.g_bytes_unref(stdout_ptr) unless stdout_ptr.null?
      LibGLib.g_bytes_unref(stderr_ptr) unless stderr_ptr.null?
    end
  end

  private def extract_bytes(ptr : Pointer(Void)) : String
    return "" if ptr.null?
    length = 0_u64
    bytes = LibGLib.g_bytes_get_data(ptr, pointerof(length))
    return "" if bytes.null? || length == 0
    String.new(bytes.as(UInt8*), length.to_i).scrub
  end
end
