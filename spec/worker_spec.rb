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
      expect(Delayed::Job).to have_received(:reserve)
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

    context 'when a job is still running once it has reserved enough jobs' do
      let(:max_claims) { 3 }

      before do
        BlockingJob.reset!
        blocking_job = job(123)
        allow(blocking_job).to receive(:invoke_job) { BlockingJob.release.pop }
        allow(Delayed::Job).to receive(:reserve).and_return([blocking_job, job(124), job(125)])
        allow(subject).to receive(:work_off).and_wrap_original { |original, _num, **kwargs| original.call(3, **kwargs) }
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
  end
  # rubocop:enable RSpec/SubjectStub

  describe '#work_off with long-running jobs' do
    let(:worker) { described_class.new }
    let(:threads) { [] }
    let(:work_off) { (threads << Thread.new { Delayed::Job.connection_pool.with_connection { worker.work_off } }).last }
    let(:start) { (threads << Thread.new { Delayed::Job.connection_pool.with_connection { worker.start } }).last }

    before do
      BlockingJob.reset!
      described_class.max_claims = 2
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
