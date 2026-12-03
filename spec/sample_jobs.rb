NamedJob = Struct.new(:perform)
class NamedJob
  def display_name
    'named_job'
  end
end

class SimpleJob
  cattr_accessor(:runs) { 0 }
  def perform
    self.class.runs += 1
  end
end

class NamedQueueJob < SimpleJob
  def queue_name
    'job_tracking'
  end
end

class ErrorJob
  cattr_accessor(:runs) { 0 }
  def perform
    raise StandardError, 'did not work'
  end
end

class FailureJob < ErrorJob
  def max_attempts
    1
  end
end

CustomRescheduleJob = Struct.new(:offset)
class CustomRescheduleJob
  cattr_accessor(:runs) { 0 }
  def perform
    raise 'did not work'
  end

  def reschedule_at(time, _attempts)
    time + offset
  end
end

class LongRunningJob
  def perform
    sleep 250
  end
end

# Blocks in `perform` until the test releases it, to simulate a long-running job.
class BlockingJob
  cattr_accessor :started, :release

  def self.reset!
    self.started = Queue.new
    self.release = Queue.new
  end
  reset!

  def perform
    started << true
    release.pop
  end
end

class OnPermanentFailureJob < SimpleJob
  attr_writer :raise_error

  def initialize
    @raise_error = false
  end

  def failure
    raise 'did not work' if @raise_error
  end

  def max_attempts
    1
  end
end

module M
  class ModuleJob
    cattr_accessor(:runs) { 0 }
    def perform
      self.class.runs += 1
    end
  end
end

class CallbackJob
  cattr_accessor :messages

  def before(_job)
    self.class.messages << 'before'
  end

  def perform
    self.class.messages << 'perform'
  end

  def after(_job)
    self.class.messages << 'after'
  end

  def success(_job)
    self.class.messages << 'success'
  end

  def error(_job, error)
    self.class.messages << "error: #{error.class}"
  end

  def failure(_job)
    self.class.messages << 'failure'
  end
end

class ActiveJobJob < ActiveJob::Base # rubocop:disable Rails/ApplicationJob
  def perform(*args, **kwargs); end
end

class RescuesStandardErrorJob
  cattr_accessor(:runs) { 0 }
  def perform
    self.class.runs += 1
    sleep 10
  rescue StandardError => e
    raise "Rescued: #{e.class}"
  end
end

class ActiveJobAttributesJob < ActiveJobJob
  class Current < ActiveSupport::CurrentAttributes
    attribute :user_id
  end

  def self.results
    @results ||= []
  end

  def serialize
    super.merge("user_id" => Current.user_id)
  end

  def deserialize(job_data)
    super
    Current.user_id = job_data["user_id"]
  end

  def perform
    self.class.results << Current.user_id
  end
end
