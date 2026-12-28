require 'helper'

describe Delayed::Worker do
  describe 'start' do
    it 'runs the :execute lifecycle hook' do
      performances = []
      plugin = Class.new(Delayed::Plugin) do
        callbacks do |lifecycle|
          lifecycle.before(:execute) { performances << true }
          lifecycle.after(:execute) { |arg| performances << arg }
          lifecycle.around(:execute) { |arg, &block| performances << block.call(arg) }
        end
      end
      Delayed.plugins << plugin

      subject.send(:stop) # prevent start from running more than one loop
      allow(Delayed::Job).to receive(:reserve).and_return([])
      subject.start
      expect(performances).to eq [true, nil, nil]
      expect(Delayed::Job).not_to have_received(:reserve) # a stopped worker claims nothing
    end
  end

  # rubocop:disable RSpec/SubjectStub
  describe '#run!' do
    before do
      allow(Delayed.logger).to receive(:info).and_call_original
      allow(subject).to receive(:interruptable_sleep).and_call_original
    end

    around do |example|
      max_claims_was = described_class.max_claims
      described_class.max_claims = max_claims
      example.run
    ensure
      described_class.max_claims = max_claims_was
    end

    before do
      described_class.replenish_threads = false # (see 'when replenish_threads is enabled' below)
      described_class.sleep_delay = 0.2
      allow(Delayed::Job).to receive(:reserve).and_return((0...jobs_returned).map { |i| job(123 + i) }, [])
    end

    let(:max_claims) { 1 }
    let(:jobs_returned) { 1 }

    def job(id)
      instance_double(
        Delayed::Job,
        id: id,
        max_run_time: 10,
        name: 'MyJob',
        run_at: Delayed::Job.db_time_now,
        created_at: Delayed::Job.db_time_now,
        priority: Delayed::Priority.interactive,
        queue: 'testqueue',
        attempts: 0,
        invoke_job: true,
        destroy: true,
      )
    end

    it 'works off its jobs with #work_off' do
      allow(subject).to receive(:work_off).and_call_original
      subject.run!
      expect(subject).to have_received(:work_off)
    end

    it 'logs the count, and does not sleep out the sleep_delay after a full batch' do
      subject.run!
      expect(Delayed.logger).to have_received(:info).with(/1 jobs processed/)
      expect(Delayed::Job).to have_received(:reserve).with(subject).twice
      expect(subject).not_to have_received(:interruptable_sleep).with(0.2)
    end

    context 'when no jobs are returned' do
      let(:jobs_returned) { 0 }

      it 'does not log, and then sleeps out the sleep_delay' do
        subject.run!
        expect(Delayed.logger).not_to have_received(:info)
        expect(subject).to have_received(:interruptable_sleep).once.with(0.2)
      end
    end

    context 'when max_claims is 3 and 3 jobs are returned' do
      let(:max_claims) { 3 }
      let(:jobs_returned) { 3 }

      it 'logs the count, and does not sleep out the sleep_delay' do
        subject.run!
        expect(Delayed.logger).to have_received(:info).with(/3 jobs processed/)
        expect(subject).not_to have_received(:interruptable_sleep).with(0.2)
      end
    end

    context 'when max_claims is 3 and 2 jobs are returned' do
      let(:max_claims) { 3 }
      let(:jobs_returned) { 2 }

      it 'logs the count, and then sleeps out the sleep_delay' do
        subject.run!
        expect(Delayed.logger).to have_received(:info).with(/2 jobs processed/)
        expect(subject).to have_received(:interruptable_sleep).once.with(0.2)
      end
    end

    context 'when the min_reserve_interval has not elapsed between reservations' do
      before { described_class.min_reserve_interval = 0.2 }

      it 'sleeps out the remainder of the interval before reserving again' do
        subject.run!
        expect(subject).to have_received(:interruptable_sleep).with(a_value_between(0.05, 0.2)).once
        expect(Delayed::Job).to have_received(:reserve).with(subject).twice
      end
    end

    context 'when it sleeps both between reservations and once the queue comes up empty' do
      let(:max_claims) { 2 }
      let(:sleeps) { [] }

      before { described_class.min_reserve_interval = 0.1 }

      around do |example|
        subscriber = ActiveSupport::Notifications.subscribe('delayed.worker.sleep') { |*, payload| sleeps << payload }
        example.run
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      it 'instruments each sleep, with the reason it is sleeping' do
        subject.run!
        expect(sleeps.pluck(:reason)).to eq %i(pacing idle)
        expect(sleeps.first).to include(worker: subject, max_claims: 2)
      end

      context 'when replenish_threads is enabled' do
        before { described_class.replenish_threads = true }

        it 'instruments each sleep, with the reason it is sleeping' do
          2.times { subject.run! }
          expect(sleeps.pluck(:reason).uniq).to eq %i(pacing idle) # (a job finishing may cut a pacing sleep short)
          expect(sleeps.first).to include(worker: subject, max_claims: 2)
        end
      end
    end

    context 'when a job is still running once it has reserved enough jobs' do
      let(:max_claims) { 3 }

      before do
        BlockingJob.reset!
        blocking_job = job(123)
        allow(blocking_job).to receive(:invoke_job) { BlockingJob.release.pop }
        allow(Delayed::Job).to receive(:reserve).and_return([blocking_job, job(124), job(125)], [])
      end

      it 'waits for it to finish before logging the count and returning' do
        releaser = Thread.new do
          sleep 0.1
          BlockingJob.release << true
        end
        subject.run!
        expect(Delayed.logger).to have_received(:info).with(/3 jobs processed/)
      ensure
        releaser.join
      end
    end

    context 'when replenish_threads is enabled' do
      before { described_class.replenish_threads = true }

      it 'logs the count once the queue comes up empty, and then waits out the sleep_delay before reserving again' do
        subject.run!
        expect(Delayed.logger).to have_received(:info).with(/1 jobs processed/)
        expect(Delayed::Job).to have_received(:reserve).with(subject).twice
        expect(subject).not_to have_received(:interruptable_sleep)

        subject.run!
        expect(Delayed::Job).to have_received(:reserve).with(subject).exactly(3).times
        expect(subject).to have_received(:interruptable_sleep).once.with(a_value_between(0.1, 0.2))
      end

      context 'when no jobs are returned' do
        let(:jobs_returned) { 0 }

        it 'does not log, and waits out the sleep_delay before reserving again' do
          subject.run!
          expect(Delayed.logger).not_to have_received(:info)
          expect(subject).not_to have_received(:interruptable_sleep)

          subject.run!
          expect(Delayed::Job).to have_received(:reserve).with(subject).twice
          expect(subject).to have_received(:interruptable_sleep).once.with(a_value_between(0.1, 0.2))
        end
      end

      context 'when max_claims is 3 and a full batch of 3 jobs is returned' do
        let(:max_claims) { 3 }
        let(:jobs_returned) { 3 }

        before { described_class.min_reserve_interval = 0.1 } # (time enough for the jobs to finish)

        it 'logs the count, and still waits out the sleep_delay once the queue comes up empty' do
          subject.run!
          expect(Delayed.logger).to have_received(:info).with(/3 jobs processed/)
          expect(Delayed::Job).to have_received(:reserve).with(subject).twice

          subject.run!
          expect(subject).to have_received(:interruptable_sleep).once.with(a_value_between(0.1, 0.2))
        end
      end

      context 'when a job is still running once the queue comes up empty' do
        let(:max_claims) { 3 }
        let(:release) { Queue.new }

        before do
          described_class.min_reserve_interval = 0.1 # (time enough for the short jobs to finish)
          blocking_job = job(123)
          allow(blocking_job).to receive(:invoke_job) { release.pop }
          allow(Delayed::Job).to receive(:reserve).and_return([blocking_job, job(124), job(125)], [])
        end

        after do
          release << true
          subject.send(:wait_for_threads!)
        end

        it 'logs the jobs that have finished without waiting on the rest, and counts the rest next time' do
          subject.run!
          expect(Delayed.logger).to have_received(:info).with(/2 jobs processed/)
          expect(subject.current_job_ids).to eq [123]

          release << true
          subject.run!
          expect(Delayed.logger).to have_received(:info).with(/1 jobs processed/)
          expect(subject.current_job_ids).to be_empty
        end
      end
    end
  end
  # rubocop:enable RSpec/SubjectStub

  describe '.replenish_threads' do
    it 'is disabled by default until v5.0, and enabled by default from then on' do
      enabled_by_default = Gem::Version.new(Delayed::VERSION) >= Gem::Version.new('5.0')
      expect(described_class.replenish_threads).to be(enabled_by_default)
    end
  end

  describe '#work_off with long-running jobs' do
    let(:worker) { described_class.new }
    let(:threads) { [] }
    let(:work_off) { (threads << Thread.new { Delayed::Job.connection_pool.with_connection { worker.work_off } }).last }
    let(:start) { (threads << Thread.new { Delayed::Job.connection_pool.with_connection { worker.start } }).last }

    before do
      BlockingJob.reset!
      described_class.max_claims = 2
      described_class.replenish_threads = false # (see 'when replenish_threads is enabled' below)
    end

    after do
      worker.send(:stop)
      5.times { BlockingJob.release << true }
      threads.each do |thread|
        thread.join(5)
      rescue Delayed::FatalBackendError
        nil
      end
    end

    def wait_until(seconds = 5)
      deadline = Time.now + seconds
      sleep 0.01 until yield || (Time.now > deadline && raise('timed out'))
    end

    def wait_for_start
      wait_until { !BlockingJob.started.empty? }
      BlockingJob.started.pop
    end

    def count_reserves
      calls = 0
      allow(Delayed::Job).to receive(:reserve).and_wrap_original do |original, *args, **kwargs|
        calls += 1
        yield(calls) if block_given?
        original.call(*args, **kwargs)
      end
      -> { calls }
    end

    it 'waits for the whole batch to finish before claiming more jobs' do
      Delayed::Job.enqueue BlockingJob.new, priority: 0
      3.times { Delayed::Job.enqueue SimpleJob.new, priority: 1 }
      reserves = count_reserves
      work_off
      wait_for_start

      wait_until { Delayed::Job.count == 3 } # the blocking job, plus two unclaimed jobs
      sleep 0.1
      expect(reserves.call).to eq 1
      expect(Delayed::Job.count).to eq 3

      BlockingJob.release << true
      expect(work_off.value).to eq [4, 0]
    end

    it 'finishes the jobs in flight within the :execute lifecycle hook once stopped' do
      jobs_left_after_execute = nil
      Delayed.plugins << Class.new(Delayed::Plugin) do
        callbacks { |lifecycle| lifecycle.after(:execute) { jobs_left_after_execute = Delayed::Job.count } }
      end
      2.times { Delayed::Job.enqueue BlockingJob.new }
      start
      2.times { wait_for_start }

      worker.send(:stop)
      BlockingJob.release << true
      sleep 0.2 # (time enough for the worker to stop waiting on the first job)
      BlockingJob.release << true
      start.join(5)
      expect(jobs_left_after_execute).to eq 0
    end

    it 'reserves right away each time it works off jobs' do
      described_class.sleep_delay = 10
      allow(worker).to receive(:interruptable_sleep).and_call_original
      reserves = count_reserves

      2.times { worker.work_off }
      expect(reserves.call).to eq 2
      expect(worker).not_to have_received(:interruptable_sleep)
    end

    context 'when replenish_threads is enabled' do
      before do
        described_class.replenish_threads = true
        described_class.sleep_delay = 0.01 # paces refills while jobs are in flight
      end

      it 'refills free slots while a long-running job is still in flight' do
        Delayed::Job.enqueue BlockingJob.new, priority: 0
        3.times { Delayed::Job.enqueue SimpleJob.new, priority: 1 }
        work_off
        wait_for_start

        wait_until { Delayed::Job.count == 1 } # the blocking job
        expect(work_off).to be_alive

        BlockingJob.release << true
        expect(work_off.value).to eq [4, 0]
      end

      it 'never re-claims a job that it is still running' do
        blocking_job = Delayed::Job.enqueue BlockingJob.new
        seen = [] # the worker's state at each reservation
        reserves = count_reserves { seen << [worker.current_job_ids, worker.max_claims] }
        start
        wait_for_start

        wait_until { reserves.call >= 5 }
        expect(seen).to include([[blocking_job.id], 1])
        expect(blocking_job.reload.locked_by).to eq worker.name
        expect(BlockingJob.started).to be_empty # i.e. it was not started a second time

        BlockingJob.release << true
        wait_until { Delayed::Job.count.zero? }
      end

      it 'instruments its configured max_claims when reserving, even while partially busy' do
        max_claims = []
        subscriber = ActiveSupport::Notifications.subscribe('delayed.worker.reserve_jobs') { |*, payload| max_claims << payload[:max_claims] }
        Delayed::Job.enqueue BlockingJob.new
        reserves = count_reserves
        work_off
        wait_for_start

        wait_until { reserves.call >= 2 }
        expect(max_claims.uniq).to eq [2]

        BlockingJob.release << true
        expect(work_off.value).to eq [1, 0]
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      it 'polls for more work at most once per sleep_delay while partially busy, once it finds none' do
        described_class.sleep_delay = 0.2
        Delayed::Job.enqueue BlockingJob.new
        reserves = count_reserves
        start
        wait_for_start

        sleep 0.5
        expect(reserves.call).to be_between(2, 5) # vs. ~50 if every free slot were refilled greedily

        BlockingJob.release << true
        wait_until { Delayed::Job.count.zero? }
      end

      it 'refills free slots after a share of the sleep_delay (not all of it) while it keeps finding work' do
        described_class.sleep_delay = 0.5
        described_class.min_reserve_interval = 0
        Delayed::Job.enqueue BlockingJob.new, priority: 0
        3.times { Delayed::Job.enqueue SimpleJob.new, priority: 1 }
        reserves = count_reserves
        work_off
        wait_for_start

        wait_until(1.2) { reserves.call >= 4 } # (1 of 2 threads busy: 0.25s apart, vs. 0.5s)
        sleep 0.1
        expect(reserves.call).to eq 4 # (the 4th found nothing)
        expect(Delayed::Job.count).to eq 1 # the blocking job

        BlockingJob.release << true
        expect(work_off.value).to eq [4, 0]
      end

      it 'waits out the min_reserve_interval between reserves once all of its threads are free' do
        described_class.sleep_delay = 10
        described_class.min_reserve_interval = 0.2
        3.times { Delayed::Job.enqueue SimpleJob.new }
        reserved_at = []
        count_reserves { reserved_at << Process.clock_gettime(Process::CLOCK_MONOTONIC) }

        expect(work_off.value).to eq [3, 0]
        expect(reserved_at[1] - reserved_at[0]).to be_between(0.15, 1) # (vs. the 10s sleep_delay)
      end

      it 'waits out a share of the sleep_delay between reserves while one of its threads is busy' do
        described_class.sleep_delay = 1.2
        described_class.min_reserve_interval = 0
        Delayed::Job.enqueue BlockingJob.new, priority: 0
        2.times { Delayed::Job.enqueue SimpleJob.new, priority: 1 }
        reserved_at = []
        count_reserves { reserved_at << Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        work_off
        wait_for_start

        wait_until { reserved_at.size >= 2 }
        expect(reserved_at[1] - reserved_at[0]).to be_between(0.55, 1.1) # (1 of 2 threads busy: half of the 1.2s)

        BlockingJob.release << true
        expect(work_off.value).to eq [3, 0]
      end

      it 'waits out longer between reserves the more of its threads are busy' do
        described_class.max_claims = 4
        described_class.sleep_delay = 1.8
        described_class.min_reserve_interval = 0.2
        2.times { Delayed::Job.enqueue BlockingJob.new, priority: 0 }
        3.times { Delayed::Job.enqueue SimpleJob.new, priority: 1 }
        reserved_at = []
        count_reserves { reserved_at << Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        work_off
        wait_for_start

        wait_until { reserved_at.size >= 2 }
        expect(reserved_at[1] - reserved_at[0]).to be_between(0.95, 1.5) # (2 of 4 threads busy: halfway to 1.8s)

        2.times { BlockingJob.release << true }
        expect(work_off.value).to eq [5, 0]
      end

      it 'waits out less than the sleep_delay between reserves, even with just one thread free' do
        described_class.max_claims = 3
        described_class.sleep_delay = 1.8
        described_class.min_reserve_interval = 0.2
        2.times { Delayed::Job.enqueue BlockingJob.new, priority: 0 }
        2.times { Delayed::Job.enqueue SimpleJob.new, priority: 1 }
        reserved_at = []
        count_reserves { reserved_at << Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        work_off
        wait_for_start

        wait_until { reserved_at.size >= 2 }
        expect(reserved_at[1] - reserved_at[0]).to be_between(1.2, 1.75) # (2 of 3 threads busy: two thirds of the way to 1.8s)

        2.times { BlockingJob.release << true }
        expect(work_off.value).to eq [4, 0]
      end

      it 'notices finished jobs even when it never needs to wait before polling again' do
        described_class.sleep_delay = 0
        described_class.min_reserve_interval = 0
        Delayed::Job.enqueue SimpleJob.new
        work_off

        expect(work_off.join(5)).to be_truthy
        expect(work_off.value).to eq [1, 0]
      end

      it 'stops claiming jobs once it has claimed num jobs, but finishes the ones in flight' do
        described_class.max_claims = 1
        Delayed::Job.enqueue BlockingJob.new, priority: 0
        Delayed::Job.enqueue SimpleJob.new, priority: 1
        reserves = count_reserves
        work_off_one = Thread.new { Delayed::Job.connection_pool.with_connection { worker.work_off(1) } }
        wait_for_start

        sleep 0.1
        expect(reserves.call).to eq 1

        BlockingJob.release << true
        expect(work_off_one.value).to eq [1, 0]
        expect(Delayed::Job.count).to eq 1 # the SimpleJob is left for the next work_off
      end

      it 'stops claiming jobs once stopped, but finishes the ones in flight' do
        described_class.sleep_delay = 10 # no polls are in progress when we stop
        described_class.min_reserve_interval = 10
        Delayed::Job.enqueue BlockingJob.new
        work_off
        wait_for_start
        worker.send(:stop)
        Delayed::Job.enqueue SimpleJob.new

        BlockingJob.release << true
        expect(work_off.value).to eq [1, 0]
        expect(Delayed::Job.count).to eq 1 # the SimpleJob is left for another worker
      end

      it 'reserves right away each time it works off jobs' do
        described_class.sleep_delay = 10
        allow(worker).to receive(:interruptable_sleep).and_call_original
        reserves = count_reserves

        2.times { worker.work_off }
        expect(reserves.call).to eq 2
        expect(worker).not_to have_received(:interruptable_sleep)
      end

      it 'finishes the jobs in flight before exiting once stopped, when started' do
        Delayed::Job.enqueue BlockingJob.new
        start
        wait_for_start

        worker.send(:stop)
        sleep 0.2 # (time enough for the worker to stop claiming jobs)
        expect(start).to be_alive # still waiting on the in-flight job

        BlockingJob.release << true
        expect(start.join(5)).to be_truthy
        expect(Delayed::Job.count).to eq 0 # the in-flight job completed (and was not left locked)
      end

      it 'finishes the jobs in flight within the :execute lifecycle hook once stopped' do
        jobs_left_after_execute = nil
        Delayed.plugins << Class.new(Delayed::Plugin) do
          callbacks { |lifecycle| lifecycle.after(:execute) { jobs_left_after_execute = Delayed::Job.count } }
        end
        waiting = Concurrent::Event.new
        allow(worker).to receive(:await_wakeup).and_wrap_original do |method, *args|
          waiting.set
          method.call(*args)
        end
        2.times { Delayed::Job.enqueue BlockingJob.new }
        start
        2.times { wait_for_start }
        expect(waiting.wait(2)).to be true

        worker.send(:stop)
        2.times { BlockingJob.release << true }
        expect(start.join(5)).to be_truthy
        expect(jobs_left_after_execute).to eq 0
      end

      it 'finishes the jobs in flight within :execute even when stopped between reserve_and_run and the next loop check' do
        jobs_left_after_execute = nil
        Delayed.plugins << Class.new(Delayed::Plugin) do
          callbacks { |lifecycle| lifecycle.after(:execute) { jobs_left_after_execute = Delayed::Job.count } }
        end
        stopped = Concurrent::Event.new
        allow(worker).to receive(:reload!) do
          worker.send(:stop)
          stopped.set
        end
        Delayed::Job.enqueue BlockingJob.new
        start
        wait_for_start
        expect(stopped.wait(2)).to be true

        BlockingJob.release << true
        expect(start.join(5)).to be_truthy
        expect(jobs_left_after_execute).to eq 0
      end

      it 'replaces a finished job right away once all of its threads were busy' do
        described_class.max_claims = 1
        described_class.sleep_delay = 10
        described_class.min_reserve_interval = 0
        waiting = Concurrent::Event.new
        allow(worker).to receive(:await_wakeup).and_wrap_original do |method, *args|
          waiting.set
          method.call(*args)
        end
        2.times { Delayed::Job.enqueue BlockingJob.new }
        work_off
        wait_for_start
        expect(waiting.wait(2)).to be true

        BlockingJob.release << true
        expect { wait_until(1) { !BlockingJob.started.empty? } }.not_to raise_error # (vs. the 10s sleep_delay)
      end

      it 'does not accumulate callbacks on a long-running job each time it waits' do
        allow(Concurrent::Promises).to receive(:any_resolved_future).and_call_original
        resolutions = 0
        allow(Concurrent::Promises).to receive(:future_on).and_wrap_original do |method, *args, &block|
          method.call(*args, &block).tap do |future|
            allow(future).to receive(:on_resolution!).and_wrap_original do |orig, *cb_args, &cb|
              resolutions += 1
              orig.call(*cb_args, &cb)
            end
          end
        end

        Delayed::Job.enqueue BlockingJob.new
        reserves = count_reserves
        start
        wait_for_start

        wait_until { reserves.call >= 10 }
        expect(Concurrent::Promises).not_to have_received(:any_resolved_future)
        expect(resolutions).to eq 1
      end

      it 'waits for in-flight jobs before exiting on a fatal backend error' do
        Delayed::Job.enqueue BlockingJob.new
        reserves = count_reserves { |calls| raise 'db is down' if calls > 1 }
        start.report_on_exception = false
        wait_for_start

        wait_until { reserves.call > 10 }
        expect(start).to be_alive # still waiting on the in-flight job

        BlockingJob.release << true
        expect { start.value }.to raise_error(Delayed::FatalBackendError)
        expect(Delayed::Job.count).to eq 0 # the in-flight job completed (and was not left locked)
      end
    end
  end

  describe '#await_running' do
    let(:worker) { described_class.new }
    let(:running) { worker.instance_variable_get(:@running) }

    before { BlockingJob.reset! }

    after do
      5.times { BlockingJob.release << true }
      worker.send(:wait_for_threads!)
    end

    def run_job(payload)
      job = Delayed::Job.enqueue(payload)
      running[job.id] = worker.send(:run_thread, job)
    end

    # Returns whether it woke up well before the 10 seconds that it may be asked to wait for.
    def wakes?(seconds)
      waiting = Concurrent::Event.new
      allow(worker).to receive(:await_wakeup).and_wrap_original do |method, *args|
        waiting.set
        method.call(*args)
      end
      thread = Thread.new do
        worker.send(:await_running, seconds)
        true
      end
      if block_given?
        raise 'timed out waiting for await_wakeup' unless waiting.wait(2)

        yield
      end
      thread.join(2)&.value || false
    ensure
      thread.kill
    end

    [nil, 10].each do |seconds|
      context "with #{seconds.inspect} seconds" do
        it 'wakes up when a job finishes' do
          2.times { run_job(BlockingJob.new) }
          woke = wakes?(seconds) { BlockingJob.release << true }
          expect(woke).to be true
        end

        it 'does not miss a job that finished just before it started waiting' do
          run_job(BlockingJob.new)
          run_job(SimpleJob.new).wait
          expect(wakes?(seconds)).to be true
        end

        it 'wakes up when stopped while a job is still running' do
          future = run_job(BlockingJob.new)
          woke = wakes?(seconds) { worker.send(:stop) }
          expect(woke).to be true
          expect(future).not_to be_resolved
        end

        it 'returns immediately when already stopped before waiting' do
          future = run_job(BlockingJob.new)
          worker.send(:stop)
          expect(wakes?(seconds)).to be true
          expect(future).not_to be_resolved
        end

        it 'still wakes up when jobs have finished so often that their pipe is full' do
          writer = worker.send(:finished_pipe)[1]
          nil until writer.write_nonblock('.' * 1024, exception: false) == :wait_writable
          run_job(BlockingJob.new)
          future = run_job(SimpleJob.new)
          expect(future.wait(2)).to be true
          expect(future).to be_fulfilled
          expect(wakes?(seconds)).to be true
        end
      end
    end

    it 'waits out the given seconds while no job finishes, and instruments only those waits' do
      sleeps = []
      subscriber = ActiveSupport::Notifications.subscribe('delayed.worker.sleep') { |*, payload| sleeps << payload[:reason] }
      run_job(BlockingJob.new)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      worker.send(:await_running, 0.2)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be_between(0.19, 1)
      expect(sleeps).to eq [:idle]

      BlockingJob.release << true
      worker.send(:await_running, nil)
      expect(sleeps).to eq [:idle]
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end
  end

  describe '#work_off called repeatedly on the same worker' do
    let(:worker) { described_class.new }

    [true, false].each do |replenish_threads|
      it "works off each round of jobs when replenish_threads is #{replenish_threads}" do
        described_class.replenish_threads = replenish_threads
        3.times do
          7.times { Delayed::Job.enqueue SimpleJob.new }
          expect(worker.work_off).to eq [7, 0]
          expect(worker.current_job_ids).to be_empty
        end
        expect(worker.work_off).to eq [0, 0]
      end
    end
  end

  describe 'job_say' do
    before do
      @worker = described_class.new
      @job = double('job', id: 123, name: 'ExampleJob', queue: nil)
    end

    it 'logs with job name and id' do
      expect(@job).to receive(:queue)
      expect(@worker).to receive(:say)
        .with('Job ExampleJob (id=123) message', 'info')
      @worker.job_say(@job, 'message')
    end

    it 'logs with job name, queue and id' do
      expect(@job).to receive(:queue).and_return('test')
      expect(@worker).to receive(:say)
        .with('Job ExampleJob (id=123) (queue=test) message', 'info')
      @worker.job_say(@job, 'message')
    end

    it 'has a configurable default log level' do
      described_class.default_log_level = 'error'

      expect(@worker).to receive(:say)
        .with('Job ExampleJob (id=123) message', 'error')
      @worker.job_say(@job, 'message')
    ensure
      described_class.default_log_level = 'info'
    end
  end

  context 'worker read-ahead' do
    before do
      @read_ahead = described_class.read_ahead
    end

    after do
      described_class.read_ahead = @read_ahead
    end

    it 'reads five jobs' do
      expect(described_class.new.read_ahead).to eq(5)
    end

    it 'reads a configurable number of jobs' do
      described_class.read_ahead = 15
      expect(described_class.new.read_ahead).to eq(15)
    end
  end

  context 'worker job reservation' do
    it 'handles error during job reservation' do
      expect(Delayed::Job).to receive(:reserve).and_raise(Exception)
      described_class.new.work_off
    end

    it 'gives up after 10 backend failures' do
      expect(Delayed::Job).to receive(:reserve).exactly(10).times.and_raise(Exception)
      worker = described_class.new
      9.times { worker.work_off }
      expect { worker.work_off }.to raise_exception Delayed::FatalBackendError
    end

    it 'allows the backend to attempt recovery from reservation errors' do
      expect(Delayed::Job).to receive(:reserve).and_raise(Exception)
      expect(Delayed::Job).to receive(:recover_from).with(instance_of(Exception))
      described_class.new.work_off
    end
  end

  describe '#say' do
    before(:each) do
      @worker = described_class.new
      @worker.name = 'ExampleJob'
      time = Time.now
      allow(Time).to receive(:now).and_return(time)
      @text = 'Job executed'
      @worker_name = '[Worker(ExampleJob)]'
      @expected_time = time.strftime('%FT%T%z')
    end

    around do |example|
      logger = Delayed.logger
      Delayed.logger = double('job')
      example.run
    ensure
      Delayed.logger = logger
    end

    it 'logs a message on the default log level' do
      expect(Delayed.logger).to receive(:send)
        .with('info', "#{@expected_time}: #{@worker_name} #{@text}")
      @worker.say(@text)
    end

    it 'logs a message on a custom log level' do
      expect(Delayed.logger).to receive(:send)
        .with('error', "#{@expected_time}: #{@worker_name} #{@text}")
      @worker.say(@text, 'error')
    end
  end

  describe 'plugin registration' do
    it 'does not double-register plugins on worker instantiation' do
      performances = 0
      plugin = Class.new(Delayed::Plugin) do
        callbacks do |lifecycle|
          lifecycle.before(:enqueue) { performances += 1 }
        end
      end
      Delayed.plugins << plugin

      described_class.new
      described_class.new
      Delayed::Job.enqueue SimpleJob.new

      expect(performances).to eq(1)
    end
  end

  describe '.max_run_time' do
    before { described_class.max_run_time = 1 }
    after { RescuesStandardErrorJob.runs = 0 }

    it 'times out and raises a WorkerTimeout that bypasses any StandardError rescuing' do
      Delayed::Job.enqueue RescuesStandardErrorJob.new
      described_class.new.work_off

      expect(Delayed::Job.count).to eq 1
      expect(RescuesStandardErrorJob.runs).to eq 1
      Delayed::Job.first.tap do |job|
        expect(job.attempts).to eq 1
        expect(job.last_error).to match(/execution expired/)
        expect(job.last_error).to match(/Delayed::Worker.max_run_time is only 1 second/)
      end
    end
  end

  describe 'lifecycle callbacks' do
    let(:plugin) do
      Class.new(Delayed::Plugin) do
        class << self
          attr_accessor :last_error, :raise_on

          def events
            @events ||= []
          end
        end

        callbacks do |lifecycle|
          lifecycle.around(:thread) do |_, &blk|
            events << :thread_start
            blk.call
            raise "oh no" if raise_on == :thread

            events << :thread_end
          end

          %i(perform error failure).each do |event|
            lifecycle.around(event) do |_, job, &blk|
              events << :"#{event}_start"
              raise "oh no" if raise_on == event

              blk.call.tap do
                self.last_error = job.last_error if event == :error
                events << :"#{event}_end"
              end
            end
          end
        end
      end
    end

    before do
      Delayed.plugins << plugin
    end

    it 'runs thread and perform callbacks' do
      Delayed::Job.enqueue SimpleJob.new
      described_class.new.work_off

      expect(plugin.events).to eq %i(thread_start perform_start perform_end thread_end)
      expect(plugin.last_error).to eq(nil)
      expect(Delayed::Job.count).to eq 0
    end

    context 'when thread callback raises an error' do
      before do
        plugin.raise_on = :thread
      end

      it 'logs that the thread crashed' do
        Delayed::Job.enqueue SimpleJob.new
        described_class.new.work_off

        expect(plugin.events).to eq %i(thread_start perform_start perform_end)
        expect(plugin.last_error).to eq(nil)
        expect(Delayed::Job.count).to eq 0
      end
    end

    context 'when the perform callback raises an error' do
      before do
        plugin.raise_on = :perform
      end

      it 'runs expected perform and error callbacks' do
        Delayed::Job.enqueue SimpleJob.new
        described_class.new.work_off

        expect(plugin.events).to eq %i(thread_start perform_start error_start error_end thread_end)
        expect(plugin.last_error).to match(/oh no/) # assert that cleanup happened before `:perform_end`
        expect(Delayed::Job.count).to eq 1
      end
    end

    context 'when the perform method raises an error' do
      it 'runs error callbacks' do
        Delayed::Job.enqueue ErrorJob.new
        described_class.new.work_off

        expect(plugin.events).to eq %i(thread_start perform_start error_start error_end thread_end)
        expect(plugin.last_error).to match(/did not work/) # assert that cleanup happened before `:perform_end`
        expect(Delayed::Job.count).to eq 1
      end

      context 'when error callback raises an error' do
        before do
          plugin.raise_on = :error
        end

        it 'runs thread and perform callbacks' do
          Delayed::Job.enqueue SimpleJob.new
          described_class.new.work_off

          expect(plugin.events).to eq %i(thread_start perform_start perform_end thread_end)
          expect(plugin.last_error).to eq(nil)
          expect(Delayed::Job.count).to eq 0
        end
      end
    end

    context 'when max attempts is exceeded' do
      it 'runs failure callbacks' do
        Delayed::Job.enqueue FailureJob.new
        described_class.new.work_off

        expect(plugin.events).to eq %i(thread_start perform_start error_start failure_start failure_end error_end thread_end)
        expect(plugin.last_error).to match(/did not work/) # assert that cleanup happened before `:perform_end`
        expect(Delayed::Job.count).to eq 1
      end

      context 'when failure callback raises an error' do
        before do
          plugin.raise_on = :failure
        end

        it 'runs thread and perform callbacks' do
          Delayed::Job.enqueue SimpleJob.new
          described_class.new.work_off

          expect(plugin.events).to eq %i(thread_start perform_start perform_end thread_end)
          expect(plugin.last_error).to eq(nil)
          expect(Delayed::Job.count).to eq 0
        end
      end
    end
  end
end
