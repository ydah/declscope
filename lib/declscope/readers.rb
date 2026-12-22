# frozen_string_literal: true

require "etc"
require_relative "source"

module Declscope
  # Reads many files at once in forked processes. The result does not depend on their number.
  module Readers
    # Below this many bytes, forking and copying results back costs more than it saves.
    WORTHWHILE = 4_000_000

    module_function

    # Four processes at most: beyond that, loading the results in the parent is the limit.
    def count
      return 1 unless Process.respond_to?(:fork)

      Integer(ENV.fetch("DECLSCOPE_WORKERS") { [Etc.nprocessors, 4].min })
    rescue ArgumentError
      raise ArgumentError, "DECLSCOPE_WORKERS must be a number of processes"
    end

    # Each element of arguments is what Source.new takes. Returns readings or errors in the same order.
    def read(arguments, workers: count)
      if workers < 2 || (!ENV.key?("DECLSCOPE_WORKERS") && arguments.sum { |args| args[2].bytesize } < WORTHWHILE)
        return arguments.map { |args| attempt(args) }
      end

      # Small batches in turn keep every process busy, whatever the sizes of the files.
      batches = arguments.each_slice([arguments.size / (workers * 8), 1].max).to_a
      loaded = Array.new(batches.size)
      pipes = Array.new(workers) { |worker| fork_reader(batches, worker, workers) }
      open = pipes.to_h { |reader, _| [reader, nil] }
      until open.empty?
        IO.select(open.keys).first.each do |reader|
          index = reader.read(8)&.unpack1("Q")
          next open.delete(reader) unless index

          # Frozen loading also shares equal strings between files.
          loaded[index] = Marshal.load(reader.read(reader.read(8).unpack1("Q")), freeze: true)
        end
      end
      pipes.each do |reader, pid|
        reader.close
        Process.wait(pid)
        raise Error, "a reader process stopped early" unless Process.last_status.success?
      end
      loaded.flatten(1)
    end

    def fork_reader(batches, worker, workers)
      reader, writer = IO.pipe(binmode: true)
      pid = fork do
        reader.close
        (worker...batches.size).step(workers) do |index|
          data = Marshal.dump(batches[index].map { |args| attempt(args) })
          writer.write([index, data.bytesize].pack("QQ"), data)
        end
        writer.close
        exit!(0)
      rescue SystemCallError
        exit!(1)
      end
      writer.close
      [reader, pid]
    end

    def attempt(arguments)
      Source.read(*arguments)
    rescue Error => e
      e
    end
  end
end
