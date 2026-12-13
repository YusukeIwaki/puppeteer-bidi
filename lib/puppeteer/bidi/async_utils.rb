# frozen_string_literal: true
# rbs_inline: enabled

require 'async'
require 'async/promise'
require 'async/barrier'

module Puppeteer
  module Bidi
    # Non-exception abort reasons (including nil and false) remain available to callers.
    class AbortError < Error
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super("This operation was aborted")
      end
    end

    # Cooperative cancellation shared by operations in the current Async reactor.
    class AbortSignal
      attr_reader :reason

      def initialize
        @aborted = false
        @waiters = []
      end

      # @rbs milliseconds: Numeric -- Deadline in milliseconds
      # @rbs return: AbortSignal
      def self.timeout(milliseconds)
        signal = new
        Async do
          sleep(milliseconds / 1000.0)
          signal.abort(TimeoutError.new("The operation was aborted due to timeout"))
        end
        signal
      end

      def aborted?
        @aborted
      end

      # @rbs reason: untyped -- Exception or arbitrary cancellation reason
      # @rbs return: void
      def abort(reason = nil)
        return if @aborted

        @reason = reason
        @aborted = true
        @waiters.dup.each { |waiter| waiter.reject(abort_error) unless waiter.resolved? }
      end

      # @api private
      def run(&operation)
        raise abort_error if aborted?

        result = Async::Promise.new
        @waiters << result
        task = Async do
          value = operation.call
          result.resolve(value) unless result.resolved?
        rescue StandardError => error
          result.reject(error) unless result.resolved?
        end
        result.wait
      ensure
        @waiters.delete(result) if result
        task&.stop
      end

      private

      def abort_error
        reason.is_a?(Exception) ? reason : AbortError.new(reason)
      end
    end

    # Utility methods for working with Async tasks
    # Provides Promise.all and Promise.race equivalents using Async::Barrier
    module AsyncUtils
      extend self

      def await(task)
        if task.is_a?(Proc)
          task.call
        elsif task.respond_to?(:wait)
          task.wait
        else
          task
        end
      end

      # Execute a task with a timeout using Async::Task#with_timeout
      # @param timeout_ms [Numeric] Timeout duration in milliseconds
      # @param task [Proc, Async::Promise, nil] Task to execute; falls back to block
      # @yield [async_task] Execute a task within the timeout, optionally receiving Async::Task
      # @return [Async::Task] Async task that resolves/rejects once the operation completes
      def async_timeout(timeout_ms, task = nil, &block)
        if task
          return Async do |async_task|
            if timeout_ms == 0
              if task.is_a?(Proc)
                args = task.arity.positive? ? [async_task] : []
                task.call(*args)
              else
                await(task)
              end
            else
              timeout_seconds = timeout_ms / 1000.0
              async_task.with_timeout(timeout_seconds) do
                if task.is_a?(Proc)
                  args = task.arity.positive? ? [async_task] : []
                  task.call(*args)
                else
                  await(task)
                end
              end
            end
          end
        end

        if block
          return Async do |async_task|
            if timeout_ms == 0
              args = block.arity.positive? ? [async_task] : []
              await(block.call(*args))
            else
              timeout_seconds = timeout_ms / 1000.0
              async_task.with_timeout(timeout_seconds) do
                args = block.arity.positive? ? [async_task] : []
                await(block.call(*args))
              end
            end
          end
        end

        raise ArgumentError, 'AsyncUtils.async_timeout requires a task or block'
      end

      def promise_all(*tasks)
        Async { zip(*tasks) }
      end

      # Wait for all async tasks to complete and return results
      # Similar to Promise.all in JavaScript
      # @param tasks [Array<Proc, Async::Promise>] Array of procs or promises
      # @return [Array] Array of results in the same order as the input tasks
      # @raise If any task raises an exception, it will be propagated
      # @example With procs
      #   results = AsyncUtils.await_promise_all(
      #     -> { sleep 0.1; "first" },
      #     -> { sleep 0.2; "second" },
      #     -> { sleep 0.05; "third" }
      #   )
      #   # => ["first", "second", "third"]
      # @example With promises
      #   promise1 = Async::Promise.new
      #   promise2 = Async::Promise.new
      #   Thread.new { sleep 0.1; promise1.resolve("first") }
      #   Thread.new { sleep 0.2; promise2.resolve("second") }
      #   results = AsyncUtils.await_promise_all(promise1, promise2)
      #   # => ["first", "second"]
      def await_promise_all(*tasks)
        Sync { zip(*tasks) }
      end


      def promise_race(*tasks)
        Async { first(*tasks) }
      end

      # Race multiple async tasks and return the result of the first one to complete
      # Similar to Promise.race in JavaScript
      # @param tasks [Array<Proc, Async::Promise>] Array of procs or promises
      # @return The result of the first task to complete
      # @example With procs
      #   result = AsyncUtils.await_promise_race(
      #     -> { sleep 1; "slow" },
      #     -> { sleep 0.1; "fast" }
      #   )
      #   # => "fast"
      # @example With promises
      #   promise1 = Async::Promise.new
      #   promise2 = Async::Promise.new
      #   Thread.new { sleep 0.3; promise1.resolve("slow") }
      #   Thread.new { sleep 0.1; promise2.resolve("fast") }
      #   result = AsyncUtils.await_promise_race(promise1, promise2)
      #   # => "fast"
      def await_promise_race(*tasks)
        Sync { first(*tasks) }
      end

      private

      def zip(*tasks)
        barrier = Async::Barrier.new
        results = Array.new(tasks.size)

        tasks.each_with_index do |task, index|
          barrier.async do
            results[index] = await(task)
          end
        end

        begin
          # Wait for all tasks to complete
          barrier.wait
          results
        ensure
          # Promise.all rejects as soon as a task fails. Stop pending siblings so
          # callers that time out do not leave fibers waiting on unresolved promises.
          barrier.stop
        end
      end

      def first(*tasks)
        barrier = Async::Barrier.new
        result = nil

        begin
          tasks.each do |task|
            barrier.async do
              await(task)
            end
          end

          # Wait for the first task to complete
          barrier.wait do |completed_task|
            result = completed_task.wait
            break # Stop waiting after the first task completes
          end

          result
        ensure
          # Cancel all remaining tasks
          barrier.stop
        end
      end
    end
  end
end
