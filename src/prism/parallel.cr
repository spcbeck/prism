module Prism
  # Bounded multi-core worker pool helper for parallel baking and shader processing.
  module Parallel
    {% if flag?(:execution_context) %}
      @@pool : Fiber::ExecutionContext::Parallel? = nil
      @@pool_mutex = Mutex.new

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

    # Maps `items` across up to `jobs` parallel workers when compiled with `-Dexecution_context`.
    def self.map(items : Array(T), jobs : Int32 = default_jobs, &block : T -> U) : Array(U) forall T, U
      return [] of U if items.empty?

      worker_count = Math.max(1, Math.min(jobs, items.size))

      {% if flag?(:execution_context) %}
        if worker_count > 1
          results = Array(U?).new(items.size, nil)
          errors = Array(Exception?).new(items.size, nil)
          pool = acquire_pool(worker_count)
          next_idx = Atomic(Int32).new(0)
          done = Channel(Nil).new(worker_count)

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
                done.send(nil)
              end
            end
          end

          worker_count.times { done.receive }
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

      {% if flag?(:execution_context) %}
        if worker_count > 1
          errors = Array(Exception?).new(worker_count, nil)
          pool = acquire_pool(worker_count)
          next_idx = Atomic(Int32).new(0)
          done = Channel(Nil).new(worker_count)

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
                done.send(nil)
              end
            end
          end

          worker_count.times { done.receive }
          errors.each { |err| raise err if err }
          return
        end
      {% end %}

      count.times { |idx| block.call(idx) }
    end
  end
end
