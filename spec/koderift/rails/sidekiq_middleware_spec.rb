require 'spec_helper'
require 'json'
require 'koderift/rails/sidekiq_middleware'

RSpec.describe Koderift::Rails::SidekiqMiddleware do
  let(:middleware) { described_class.new }
  let(:worker)     { double('worker') }
  let(:job)        { { 'class' => 'GetStaffWorker', 'jid' => 'abc123' } }
  let(:queue)      { 'default' }
  let(:log_lines)  { [] }
  let(:logger)     { double('logger') }

  before do
    Koderift::Rails.configure do |c|
      c.project_token = 'test-token'
      c.enabled       = true
    end

    captured_logger = logger
    fake_rails = Module.new
    fake_rails.define_singleton_method(:logger) { captured_logger }
    stub_const('Rails', fake_rails)
    allow(logger).to receive(:info) { |msg| log_lines << msg }
    allow(logger).to receive(:warn)
  end

  describe '#call' do
    it 'yields the job' do
      yielded = false
      middleware.call(worker, job, queue) { yielded = true }
      expect(yielded).to be true
    end

    it 'writes a JSON line to Rails.logger with job metadata' do
      middleware.call(worker, job, queue) { nil }

      expect(log_lines.size).to eq 1
      parsed = JSON.parse(log_lines.last)
      expect(parsed['job_class']).to eq 'GetStaffWorker'
      expect(parsed['jid']).to       eq 'abc123'
      expect(parsed['queue']).to     eq 'default'
      expect(parsed['status']).to    eq 200
      expect(parsed['level']).to     eq 'info'
      expect(parsed['duration']).to  be_a(Integer)
      expect(parsed['trace_id']).to  be_a(String)
    end

    it 'names an ActiveJob by the job it wraps, as Sidekiq does' do
      job['class']   = 'Sidekiq::ActiveJob::Wrapper'
      job['wrapped'] = 'SendInvoiceJob'
      component = nil

      middleware.call(worker, job, queue) { component = Thread.current[:koderift_context][:component] }

      expect(JSON.parse(log_lines.last)['job_class']).to eq 'SendInvoiceJob'
      expect(component).to eq 'SendInvoiceJob'
    end

    it 'includes spans array in the payload' do
      middleware.call(worker, job, queue) { nil }
      parsed = JSON.parse(log_lines.last)
      expect(parsed['spans']).to        be_an Array
      expect(parsed['query_count']).to  eq 0
      expect(parsed['search_count']).to eq 0
      expect(parsed['breadcrumbs']).to  be_an Array
    end

    it 'sets status 500 and includes exception on error' do
      expect {
        middleware.call(worker, job, queue) { raise RuntimeError, 'boom' }
      }.to raise_error(RuntimeError, 'boom')

      parsed = JSON.parse(log_lines.last)
      expect(parsed['status']).to    eq 500
      expect(parsed['level']).to     eq 'error'
      expect(parsed['exception']).to include 'boom'
      expect(parsed['exception']).to include 'RuntimeError'
    end

    it 'marks level slow when duration exceeds threshold' do
      Koderift::Rails.configure { |c| c.slow_job_threshold_ms = 50 }

      middleware.call(worker, job, queue) { sleep(0.1) }

      parsed = JSON.parse(log_lines.last)
      expect(parsed['level']).to eq 'slow'
    end

    it 'clears trace_id thread-local after success' do
      middleware.call(worker, job, queue) { nil }
      expect(Thread.current[:koderift_trace_id]).to be_nil
    end

    it 'clears trace_id thread-local even when job raises' do
      begin
        middleware.call(worker, job, queue) { raise 'oops' }
      rescue RuntimeError
        nil
      end
      expect(Thread.current[:koderift_trace_id]).to be_nil
    end

    it 'is a no-op when disabled' do
      Koderift::Rails.configure { |c| c.enabled = false }
      result = middleware.call(worker, job, queue) { :ran }
      expect(result).to    eq :ran
      expect(log_lines).to be_empty
    end

    it 'is a no-op when project_token is blank' do
      Koderift::Rails.configure { |c| c.project_token = nil }
      middleware.call(worker, job, queue) { nil }
      expect(log_lines).to be_empty
    end

    # 2.2.0: a legacy UUID trace ID is kept, normalised to 32 lowercase hex.
    it 'inherits trace_id from job payload when present' do
      job['koderift_trace_id'] = '4bf92f35-77b3-4da6-a3ce-929d0e0e4736'
      middleware.call(worker, job, queue) { nil }
      parsed = JSON.parse(log_lines.last)
      expect(parsed['trace_id']).to eq '4bf92f3577b34da6a3ce929d0e0e4736'
    end

    # 2.2.0: trace IDs are W3C trace IDs, 32 lowercase hex, not UUIDs.
    it 'generates a trace_id when job payload has none' do
      middleware.call(worker, job, queue) { nil }
      parsed = JSON.parse(log_lines.last)
      expect(parsed['trace_id']).to match(/\A[0-9a-f]{32}\z/)
    end

    it 'sets trace_id thread-local during job execution' do
      seen_inside = nil
      middleware.call(worker, job, queue) { seen_inside = Thread.current[:koderift_trace_id] }
      expect(seen_inside).to be_a(String)
      expect(seen_inside).not_to be_empty
    end
  end

  # 2.5.0: when the line was written, after the job. UTC, milliseconds.
  describe 'logged_at' do
    include_context 'a non-UTC clock'

    it 'is the time the job finished, not the time it started' do
      freeze_clock(KODERIFT_FROZEN_EPOCH)

      middleware.call(worker, job, queue) { freeze_clock(KODERIFT_FROZEN_EPOCH + 7) }
      line = JSON.parse(log_lines.last)

      expect(line['started_at']).to eq('2026-12-01T19:51:20.143Z')
      expect(line['logged_at']).to eq('2026-12-01T19:51:27.143Z')
      expect(line['logged_at']).to match(logged_at_format)
    end

    it 'is the time a failed attempt ended' do
      freeze_clock(KODERIFT_FROZEN_EPOCH)

      expect do
        middleware.call(worker, job, queue) do
          freeze_clock(KODERIFT_FROZEN_EPOCH + 7)
          raise ArgumentError, 'boom'
        end
      end.to raise_error(ArgumentError, 'boom')
      line = JSON.parse(log_lines.last)

      expect(line['status']).to eq(500)
      expect(line['logged_at']).to eq('2026-12-01T19:51:27.143Z')
    end

    it 'sits right after started_at' do
      freeze_clock

      middleware.call(worker, job, queue) { nil }
      keys = JSON.parse(log_lines.last).keys

      expect(keys[keys.index('started_at') + 1]).to eq('logged_at')
    end
  end

  # 2.5.0: a job keeps at most 1,000 spans on its line.
  describe 'the span cap' do
    def run_queries(count)
      count.times do |i|
        ActiveSupport::Notifications.instrument('sql.active_record', sql: "SELECT #{i}", name: 'Load') {}
      end
    end

    it 'keeps 1,000 spans and says how many it cut; the count stays whole' do
      middleware.call(worker, job, queue) { run_queries(1_200) }
      line = JSON.parse(log_lines.last)
      keys = line.keys

      expect(line['spans'].size).to eq(1_000)
      expect(line['spans_dropped']).to eq(200)
      expect(line['query_count']).to eq(1_200)
      expect(keys[keys.index('spans') + 1]).to eq('spans_dropped')
    end

    it 'caps a failed attempt the same way' do
      expect do
        middleware.call(worker, job, queue) do
          run_queries(1_050)
          raise ArgumentError, 'boom'
        end
      end.to raise_error(ArgumentError)
      line = JSON.parse(log_lines.last)

      expect(line['spans'].size).to eq(1_000)
      expect(line['spans_dropped']).to eq(50)
      expect(line['query_count']).to eq(1_050)
    end

    it 'writes no spans_dropped when nothing was cut' do
      middleware.call(worker, job, queue) { run_queries(1_000) }
      line = JSON.parse(log_lines.last)

      expect(line['spans'].size).to eq(1_000)
      expect(line).not_to have_key('spans_dropped')
    end
  end
end
