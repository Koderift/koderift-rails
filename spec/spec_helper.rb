require 'active_support'
require 'active_support/core_ext/object/blank'
require 'koderift/rails'
require 'json'

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.shared_context_metadata_behavior = :apply_to_host_groups

  config.before(:each) do
    Koderift::Rails.reset!
  end

  # The main suite shows the gem works, and changes nothing, without
  # sentry-ruby. spec_sentry/ (its own process) covers the bridge.
  config.after(:suite) do
    if defined?(::Sentry) && !defined?(KODERIFT_SENTRY_SUITE)
      raise 'sentry-ruby was loaded during the main suite; run spec_sentry/ on its own'
    end
  end
end

# Stands in for Rails.logger and collects everything the gem writes, so a spec
# can assert on the exact JSON line the log agent would go on to parse.
RSpec.shared_context 'a captured log' do
  let(:log_lines) { [] }

  let(:logger) do
    lines = log_lines
    Object.new.tap do |fake|
      %i[error warn info fatal].each do |severity|
        fake.define_singleton_method(severity) { |message| lines << [severity, message]; true }
      end
    end
  end

  before do
    captured_logger = logger
    fake_rails      = Module.new
    fake_rails.define_singleton_method(:logger) { captured_logger }
    stub_const('Rails', fake_rails)

    Koderift::Rails.configure do |config|
      config.project_token = 'test-token'
      config.enabled       = true
    end
  end

  # Only the JSON capture lines; warnings and other logger output are excluded.
  def capture_lines
    log_lines.select { |(_, message)| message.to_s.start_with?('{') }
  end

  def last_payload
    JSON.parse(capture_lines.last[1])
  end

  def last_severity
    capture_lines.last[0]
  end

  def warnings
    log_lines.select { |(severity, _)| severity == :warn }.map(&:last)
  end

  def raised(klass = ArgumentError, message = 'bad token')
    raise klass, message
  rescue StandardError => e
    e
  end
end

# 2026-12-01T19:51:20.143999Z. A Rational, so Time.at gives a local-zone Time.
KODERIFT_FROZEN_EPOCH = Time.utc(2026, 12, 1, 19, 51, 20).to_r + Rational(143_999, 1_000_000)

# For specs on logged_at: a local zone that isn't UTC (+05:30, no DST; POSIX
# form, so it needs no tzdata), and a
# stubbed clock that returns local-zone Times, so code that leaves out `.utc`
# writes "+05:30" and fails.
#
# Each stubbed call returns a NEW Time: Time#utc converts its receiver in place,
# so one shared object would turn UTC after the first call and hide a missing
# `.utc` from every later one. Time.at(a UTC Time), #dup and Time.iso8601('…Z')
# all stay UTC, which is why the value is built from a Rational and checked.
#
# Mocks can't be set in `around`, so freeze_clock / tick_clock are called from
# `before` or the example.
RSpec.shared_context 'a non-UTC clock' do
  around do |example|
    saved = ENV.fetch('TZ', nil)
    ENV['TZ'] = 'IST-5:30'
    raise "TZ=IST-5:30 didn't take effect" unless Time.now.utc_offset == 19_800

    example.run
  ensure
    saved.nil? ? ENV.delete('TZ') : ENV['TZ'] = saved
  end

  def local_time(epoch)
    time = Time.at(epoch)
    raise "a stubbed clock must give local Times, got #{time.inspect}" if time.utc? || time.utc_offset != 19_800

    time
  end

  # Every Time.now is the same instant.
  def freeze_clock(epoch = KODERIFT_FROZEN_EPOCH)
    local_time(epoch)
    allow(Time).to receive(:now) { local_time(epoch) }
  end

  # Every Time.now is `step` seconds after the one before, starting at epoch.
  def tick_clock(epoch = KODERIFT_FROZEN_EPOCH, step: 1)
    local_time(epoch)
    calls = -1
    allow(Time).to receive(:now) do
      calls += 1
      local_time(epoch + (calls * step))
    end
  end

  # The line format the agent accepts, and nothing else.
  def logged_at_format
    /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/
  end
end
