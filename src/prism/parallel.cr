require "wait_group"

module Prism
  # Bounded multi-core worker pool helper for parallel baking and shader processing.
  module Parallel
    {% unless flag?(:without_mt) %}
      @@pool : Fiber::ExecutionContext::Parallel? = nil
      @@pool_mutex = Sync::Mutex.new

      private def self.acquire_pool(worker_count : Int32) : Fiber::ExecutionContext::Parallel
        @@pool_mutex.synchronize do
          if pool = @@pool
            pool.resize(worker_count) if pool.capacity < worker_count
            pool
          else
            Fiber::ExecutionContext::Parallel.new("prism-workers", maximum: worker_count).tap do |pool|
              @@pool = pool
            end
          end
        end
      end
    {% end %}

    def self.default_jobs : Int32
      Math.max(1, System.cpu_count.to_i32)
    end

    # Maps `items` across up to `jobs` parallel workers (`-Dwithout_mt` disables multi-threading).
    def self.map(items : Array(T), jobs : Int32 = default_jobs, &block : T -> U) : Array(U) forall T, U
      return [] of U if items.empty?

      worker_count = Math.max(1, Math.min(jobs, items.size))

      {% unless flag?(:without_mt) %}
        if worker_count > 1
          results = Array(U?).new(items.size, nil)
          errors = Array(Exception?).new(items.size, nil)
          pool = acquire_pool(worker_count)
          next_idx = Atomic(Int32).new(0)
          wg = WaitGroup.new(worker_count)

          worker_count.times do
            pool.spawn do
              begin
                loop do
                  pos = next_idx.add(1)
                  break if pos >= items.size
                  begin
                    results[pos] = block.call(items[pos])
                  rescue ex : Exception
                    errors[pos] = ex
                  end
                end
              ensure
                wg.done
              end
            end
          end

          wg.wait
          errors.each { |err| raise err if err }
          return results.map(&.as(U))
        end
      {% end %}

      items.map { |item| block.call(item) }
    end

    # Executes `block` for indices `0...count` across up to `jobs` parallel workers.
    def self.each_index(count : Int32, jobs : Int32 = default_jobs, &block : Int32 -> Nil) : Nil
      return if count <= 0

      worker_count = Math.max(1, Math.min(jobs, count))

      {% unless flag?(:without_mt) %}
        if worker_count > 1
          errors = Array(Exception?).new(worker_count, nil)
          pool = acquire_pool(worker_count)
          next_idx = Atomic(Int32).new(0)
          wg = WaitGroup.new(worker_count)

          worker_count.times do |worker_id|
            pool.spawn do
              begin
                loop do
                  pos = next_idx.add(1)
                  break if pos >= count
                  block.call(pos)
                end
              rescue ex : Exception
                errors[worker_id] = ex
              ensure
                wg.done
              end
            end
          end

          wg.wait
          errors.each { |err| raise err if err }
          return
        end
      {% end %}

      count.times { |idx| block.call(idx) }
    end
  end
end
