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
    def count(bytes = WORTHWHILE)
      return 1 if !Process.respond_to?(:fork) || (!ENV.key?("DECLSCOPE_WORKERS") && bytes < WORTHWHILE)

      Integer(ENV.fetch("DECLSCOPE_WORKERS") { [Etc.nprocessors, 4].min })
    rescue ArgumentError
      raise ArgumentError, "DECLSCOPE_WORKERS must be a number of processes"
    end

    # Each element of arguments is what Source.new takes. Returns readings or errors in the same order.
    def read(arguments, workers: count(arguments.sum { |args| args[2].bytesize }))
      share(arguments, workers) { |batch| batch.map { |args| attempt(args) } }.flatten(1)
    end

    # What the block gives for each batch of the items, in order.
    def share(items, workers = count, &work)
      return [work.call(items)] if workers < 2

      # Small batches in turn keep every process busy, whatever the sizes of the files.
      batches = items.each_slice([items.size / (workers * 8), 1].max).to_a
      loaded = Array.new(batches.size)
      # Else each process sweeps the garbage of this one, and with that copies the memory they share.
      GC.start
      pipes = Array.new(workers) { |worker| fork_reader(batches, worker, workers, &work) }
      open = pipes.to_h { |reader, _| [reader, nil] }
      until open.empty?
        IO.select(open.keys).first.each do |reader|
          index, size = reader.read(16)&.unpack("QQ")
          data = reader.read(size) if size
          next open.delete(reader) unless data && data.bytesize == size

          # Frozen loading also shares equal strings between files.
          loaded[index] = Marshal.load(data, freeze: true)
        end
      end
      pipes.each do |reader, pid|
        reader.close
        Process.wait(pid)
      end
      # A process that the system or a fault in Ruby stopped leaves its files to this one.
      loaded.each_with_index.map { |results, index| results || work.call(batches[index]) }
    end

    def fork_reader(batches, worker, workers, &work)
      reader, writer = IO.pipe(binmode: true)
      pid = fork do
        reader.close
        (worker...batches.size).step(workers) do |index|
          data = Marshal.dump(work.call(batches[index]))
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
