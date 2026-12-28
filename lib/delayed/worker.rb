require 'timeout'
require 'active_support/dependencies'
require 'active_support/core_ext/numeric/time'
require 'active_support/core_ext/class/attribute_accessors'
require 'active_support/hash_with_indifferent_access'
require 'active_support/core_ext/hash/indifferent_access'
require 'benchmark'
require 'concurrent'

module Delayed
  class Worker
    include Runnable

    cattr_accessor :sleep_delay, instance_writer: false, default: 5
    cattr_accessor :min_reserve_interval, instance_writer: false, default: 0
    cattr_accessor :max_attempts, instance_writer: false, default: 25
    cattr_accessor :max_claims, instance_writer: false, default: 5, instance_accessor: false
    cattr_accessor :replenish_threads, instance_writer: false, default: true
    cattr_accessor :max_run_time, instance_writer: false, default: 20.minutes
    cattr_accessor :default_priority, instance_writer: false, default: 10
    cattr_accessor :delay_jobs, instance_writer: false, default: true
    cattr_accessor :queues, instance_writer: false, default: [].freeze
    cattr_accessor :read_ahead, instance_writer: false, default: 5
    cattr_accessor :destroy_failed_jobs, instance_writer: false, default: false

    cattr_accessor :deny_stale_enqueues, instance_writer: false, default: false

    cattr_accessor :min_priority, :max_priority, instance_writer: false

    # TODO: Remove this and rely on ActiveJob.queue_name when no queue is specified
    cattr_accessor :default_queue_name, instance_writer: false, default: 'default'

    # name_prefix is ignored if name is set directly
    attr_accessor :name_prefix

    class << self
      delegate :lifecycle, :plugins, :plugins=, :logger, :logger=,
               :default_log_level, :default_log_level=, to: Delayed
    end

    def initialize
      @failed_reserve_count = 0
      @running = {}
      @reserved_at = -Float::INFINITY
      @success_count = Concurrent::AtomicFixnum.new(0)
      @failure_count = Concurrent::AtomicFixnum.new(0)

      # Reset lifecycle on the offhand chance that something lazily
      # triggered its creation before all plugins had been registered.
      Delayed.setup_lifecycle
    end

    # Every worker has a unique name which by default is the pid of the process. There are some
    # advantages to overriding this with something which survives worker restarts:  Workers can
    # safely resume working on tasks which are locked by themselves. The worker will assume that
    # it crashed before.
    def name
      return @name unless @name.nil?

      begin
        "#{@name_prefix}host:#{Socket.gethostname} pid:#{Process.pid}"
      rescue StandardError
        "#{@name_prefix}pid:#{Process.pid}"
      end
    end

    # Sets the name of the worker.
    # Setting the name to nil will reset the default worker name
    attr_writer :name

    def run!
      @realtime = Benchmark.realtime do
        @result = replenish_threads ? count_jobs { reserve_and_run(100) } : work_off
      end

      count = @result[0] + @result[1]

      say format("#{count} jobs processed at %.4f j/s, %d failed", count / @realtime, @result.last) if count.positive?

      instrument_sleep { interruptable_sleep(sleep_delay) } if !replenish_threads && count < self.class.max_claims

      reload! unless stop?
    end

    def on_stop!
      wait_for_threads!
    end

    def on_exit!
      wait_for_threads! # avoid clearing locks until threads have finished
      Delayed::Job.clear_locks!(self)
    end

    # Do num jobs and return stats on success/failure.
    # Exit early if interrupted.
    def work_off(num = 100)
      @reserved_at = -Float::INFINITY # (start reserving right away)
      count_jobs do
        reserve_and_run(num)
      ensure
        wait_for_threads!
      end
    end

    def current_job_ids
      @running.keys
    end

    def max_claims
      self.class.max_claims - @running.size
    end

    def perform(job)
      self.class.lifecycle.run_callbacks(:perform, self, job) do
        metadata = {
          status: 'RUNNING',
          name: job.name,
          run_at: job.run_at,
          created_at: job.created_at,
          priority: job.priority,
          queue: job.queue,
          attempts: job.attempts,
          enqueued_for: (Time.current - job.created_at).round,
        }
        job_say job, metadata.to_json
        run_time = Benchmark.realtime do
          Timeout.timeout(max_run_time(job).to_i, WorkerTimeout) do
            job.invoke_job
          end
          job.destroy
        end
        job_say job, format('COMPLETED after %.4f seconds', run_time)
      end
      true # did work
    rescue DeserializationError => e
      handle_unrecoverable_error(job, e)
      false # work failed
    rescue Exception => e # rubocop:disable Lint/RescueException
      handle_erroring_job(job, e)
      false # work failed
    end

    # Reschedule the job in the future (when a job fails).
    # Uses an exponential scale depending on the number of failed attempts.
    def reschedule(job, time = nil)
      if (job.attempts += 1) < max_attempts(job)
        time ||= job.reschedule_at
        job.run_at = time
        job.unlock
        job.save!
      else
        job_say job, "FAILED permanently because of #{job.attempts} consecutive failures", 'error'
        failed(job)
      end
    end

    def failed(job)
      self.class.lifecycle.run_callbacks(:failure, self, job) do
        job.hook(:failure)
      end
    rescue StandardError => e
      say "Error when running failure callback: #{e}", 'error'
      say e.backtrace.join("\n"), 'error'
    ensure
      job.destroy_failed_jobs? ? job.destroy : job.fail!
    end

    def job_say(job, text, level = Delayed.default_log_level)
      text = "Job #{job.name} (id=#{job.id})#{say_queue(job.queue)} #{text}"
      say text, level
    end

    def say(text, level = Delayed.default_log_level)
      text = "[Worker(#{name})] #{text}"
      Delayed.say("#{Time.now.strftime('%FT%T%z')}: #{text}", level)
    end

    def max_attempts(job)
      job.max_attempts || self.class.max_attempts
    end

    def max_run_time(job)
      job.max_run_time || self.class.max_run_time
    end

    protected

    def say_queue(queue)
      " (queue=#{queue})" if queue
    end

    def handle_erroring_job(job, error)
      self.class.lifecycle.run_callbacks(:error, self, job) do
        job.error = error
        job_say job, "FAILED (#{job.attempts} prior attempts) with #{error.class.name}: #{error.message}", 'error'
        reschedule(job)
      end
    rescue Exception => e # rubocop:disable Lint/RescueException
      handle_unrecoverable_error(job, e)
    end

    def handle_unrecoverable_error(job, error)
      job_say job, "FAILED permanently with #{error.class.name}: #{error.message}", 'error'

      job.error = error
      failed(job)
    end

    # The backend adapter may return either a list or a single job
    # In some backends, this can be controlled with the `max_claims` config
    # Either way, we map this to an array of job instances
    def reserve_jobs
      jobs = [Delayed::Job.reserve(self)].compact.flatten(1)
      @failed_reserve_count = 0
      jobs
    rescue ::Exception => e # rubocop:disable Lint/RescueException
      say "Error while reserving job(s): #{e}"
      Delayed::Job.recover_from(e)
      @failed_reserve_count += 1
      raise FatalBackendError if @failed_reserve_count >= 10

      []
    end

    # Reserves (and starts running) up to num jobs, returning early once the queue comes up empty or the
    # worker is stopping. Jobs that are still running when it returns keep running (for the next call to wait on).
    def reserve_and_run(num)
      reserved = 0
      while reserved < num && await_reserve
        @reserved_at = clock_time
        jobs = reserve_jobs
        @found_work = jobs.any?
        break unless @found_work

        reserved += jobs.length
        jobs.each { |job| @running[job.id] = run_thread(job) }
      end
    end

    # Waits until the worker may reserve more jobs (returning true), or is stopping (returning false).
    def await_reserve
      until stop?
        clear_wakeups
        @running.reject! { |_, future| future.resolved? }
        wait = seconds_until_reserve
        return true if wait && wait <= 0

        await_running(wait)
      end
      false
    end

    def wait_for_threads!
      @running.each_value(&:wait)
      @running.clear
    end

    # Returns the [success, failure] counts of the jobs that finished while the block ran.
    def count_jobs
      before = [@success_count.value, @failure_count.value]
      yield
      [@success_count.value - before[0], @failure_count.value - before[1]]
    end

    # A worker waits out the min_reserve_interval after a reserve that found jobs, and the sleep_delay
    # after one that found none. (Returns nil while it has no free threads to reserve jobs for.)
    def seconds_until_reserve
      in_flight = @running.size
      free = self.class.max_claims - in_flight
      return if free <= 0 || (in_flight.positive? && !replenish_threads)

      interval = min_reserve_interval
      # A replenishing worker that keeps finding work waits longer the more of its threads are busy: just the
      # min_reserve_interval with all of its threads free, plus a share of the sleep_delay for each busy thread.
      if replenish_threads && @found_work
        interval += [sleep_delay - interval, 0].max * in_flight.fdiv(self.class.max_claims)
      end
      interval = [sleep_delay, interval].max unless @found_work
      @reserved_at + interval - clock_time
    end

    # Waits until a running job finishes, the worker is stopped, or the given number of seconds elapses.
    # (Without any seconds, it is waiting for a busy worker's threads to free up, which isn't counted as a sleep.)
    def await_running(seconds)
      return await_wakeup unless seconds

      instrument_sleep do
        @running.empty? ? interruptable_sleep(seconds) : await_wakeup(seconds)
      end
    end

    def await_wakeup(seconds = nil)
      IO.select([pipe[0], finished_pipe[0]], nil, nil, seconds)
    end

    # Each job writes a byte to this pipe once its future has resolved, which wakes the worker if it is waiting (or
    # else will wake it as soon as it next waits). Like the `pipe` that `stop` closes, it can be waited on without a
    # lock, since `stop` is called from within a signal trap (where locking a Mutex would raise a ThreadError).
    def finished_pipe
      @finished_pipe ||= IO.pipe
    end

    # Must be called before (never after) checking which futures have resolved. That way, a job that finishes in
    # between the two is still noticed by the check, and a job that finishes after the check still wakes the worker.
    def clear_wakeups
      nil while finished_pipe[0].read_nonblock(4096, exception: false).is_a?(String)
    end

    def instrument_sleep(&block)
      tags = Delayed::Job.worker_tags(self).merge(reason: @found_work ? :pacing : :idle)
      ActiveSupport::Notifications.instrument('delayed.worker.sleep', tags, &block)
    end

    def run_thread(job)
      finished = finished_pipe[1]
      future = Concurrent::Promises.future_on(Concurrent::SimpleExecutorService.new) do # a fresh thread per job
        succeeded = false
        self.class.lifecycle.run_callbacks(:thread, self) do
          succeeded = perform(job)
        rescue DeserializationError => e
          handle_unrecoverable_error(job, e)
        rescue Exception => e # rubocop:disable Lint/RescueException
          handle_erroring_job(job, e)
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        say "Job thread crashed with #{e.class.name}: #{e.message}", 'error'
      ensure
        (succeeded ? @success_count : @failure_count).increment
      end
      # (If the pipe is full, then there is no need to write to it, because the worker is already due to wake up.)
      future.on_resolution! { finished.write_nonblock('.', exception: false) }
    end

    def reload!
      Rails.application.reloader.reload! if defined?(Rails.application.reloader) && Rails.application.reloader.check!
    end

    def clock_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
