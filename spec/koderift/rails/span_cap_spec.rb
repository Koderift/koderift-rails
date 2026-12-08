require 'spec_helper'

RSpec.describe Koderift::Rails::SpanCap do
  # The kept indexes of one kind (the five kinds are in line order).
  def kept(result, kind)
    result.keep[%i[partial sql search http custom].index(kind)]
  end

  def entry(duration: 0, start: nil, id: nil, parent: nil)
    { duration_ms: duration, start_ms: start, span_id: id, parent_span_id: parent }.compact
  end

  # lists for the kinds given, empty for the rest.
  def lists(partials: [], sql: [], search: [], http: [], custom: [])
    [partials, sql, search, http, custom]
  end

  # Applies the cap and checks the rule itself ran, not its fallback.
  def cap(input)
    result = described_class.apply(input)
    expect(result.fallback).to be(false) if result
    result
  end

  describe 'the limit' do
    it 'leaves 999 and 1,000 spans alone' do
      expect(cap(lists(sql: Array.new(999) { entry }))).to be_nil
      expect(cap(lists(sql: Array.new(600) { entry }, custom: Array.new(400) { entry }))).to be_nil
    end

    it 'keeps 1,000 of 1,001, and ties go to line order' do
      result = cap(lists(sql: Array.new(1_001) { entry }))

      expect(kept(result, :sql)).to eq((0..999).to_a)
      expect(result.dropped).to eq(1)
    end

    it 'handles 50,000 spans' do
      result = cap(lists(sql: Array.new(50_000) { |i| entry(duration: i % 97, start: i) }))

      expect(result.keep.sum(&:size)).to eq(1_000)
      expect(result.dropped).to eq(49_000)
    end
  end

  describe 'the first slice' do
    # sql 0..99 are the earliest and the fastest, so only the first slice
    # keeps them; everything else is slower and starts later.
    it 'is the 100 that started first, across kinds, not the first in the array' do
      partials = Array.new(600) { |i| entry(duration: 5, start: 1_000 + i) }
      sql      = Array.new(600) { |i| i < 100 ? entry(duration: 0, start: i) : entry(duration: 5, start: 2_000 + i) }

      result = cap(lists(partials: partials, sql: sql))

      expect(kept(result, :sql) & (0..99).to_a).to eq((0..99).to_a)
    end

    it 'puts spans without a start after every timed one' do
      sql = Array.new(1_200) { |i| i < 100 ? entry(duration: 0) : entry(duration: 1, start: i) }

      result = cap(lists(sql: sql))

      expect(kept(result, :sql)).to eq((100..1_099).to_a)
    end

    # sql 0 sits under a 3-deep chain of blocks; the three take slots of the
    # first 100, so the slice keeps sql 0..96, not 0..99.
    it 'counts the ancestors a span brings toward its 100 slots' do
      sql = Array.new(1_300) do |i|
        if i.zero? then entry(duration: 0, start: 0, parent: 'c2')
        elsif i < 200 then entry(duration: 0, start: i)
        else entry(duration: 5, start: 1_000 + i)
        end
      end
      custom = [entry(start: 5_000, id: 'c0'), entry(start: 5_000, id: 'c1', parent: 'c0'),
                entry(start: 5_000, id: 'c2', parent: 'c1')]

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :sql) & (0..199).to_a).to eq((0..96).to_a)
      expect(kept(result, :custom)).to eq([0, 1, 2])
    end
  end

  describe 'the slowest, kinds in turns' do
    it "doesn't let thousands of slow queries starve a fast kind" do
      result = cap(lists(partials: Array.new(400) { entry(duration: 0) }, sql: Array.new(3_000) { entry(duration: 10) }))

      expect(kept(result, :partial).size).to eq(400)
      expect(kept(result, :sql).size).to eq(600)
    end

    it 'keeps the slowest of each kind' do
      sql  = Array.new(2_000) { |i| entry(duration: i, start: 0) }
      http = Array.new(2_000) { |i| entry(duration: 2_000 - i, start: 0) }

      result = cap(lists(sql: sql, http: http))

      expect(kept(result, :sql)).to include(*(1_600..1_999).to_a)
      expect(kept(result, :http)).to include(*(0..399).to_a)
    end

    it 'gives every kind present at least 100 on a flat line' do
      result = cap(lists(partials: Array.new(800) { entry }, sql: Array.new(800) { entry(duration: 9) },
                         search: Array.new(800) { entry(duration: 3) }, http: Array.new(800) { entry(duration: 1) },
                         custom: Array.new(800) { entry(duration: 7) }))

      expect(result.keep.map(&:size)).to all(be >= 100)
    end
  end

  describe 'parents' do
    it 'keeps the block a slow query ran in, though the block itself is fast' do
      sql    = Array.new(1_200) { |i| i == 600 ? entry(duration: 1_000, parent: 'block') : entry(duration: 5) }
      custom = Array.new(1_000) { |i| i == 999 ? entry(id: 'block') : entry(id: "c#{i}") }

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :sql)).to include(600)
      expect(kept(result, :custom)).to include(999)
    end

    it 'keeps a whole 3-deep chain' do
      sql    = Array.new(1_100) { |i| i == 1_050 ? entry(duration: 999, parent: 'inner') : entry(duration: 1) }
      custom = [entry(id: 'outer'), entry(id: 'middle', parent: 'outer'), entry(id: 'inner', parent: 'middle')] +
               Array.new(997) { |i| entry(id: "x#{i}", duration: 2) }

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :custom)).to include(0, 1, 2)
    end

    it 'terminates on cycles, self-parents and parents in another line' do
      sql    = Array.new(1_001) { |i| entry(duration: i.zero? ? 50 : 1, parent: i.zero? ? 'a' : 'elsewhere') }
      custom = [entry(id: 'a', parent: 'b'), entry(id: 'b', parent: 'a'), entry(id: 'me', parent: 'me')]

      result = cap(lists(sql: sql, custom: custom))

      expect(result.keep.sum(&:size)).to eq(1_000)
      expect(kept(result, :custom)).to include(0, 1)
    end
  end

  # The choices two builds could make differently, pinned with small limits
  # so each result can be worked out by hand.
  describe 'pinned choices' do
    before do
      stub_const('Koderift::Rails::SpanCap::MAX_SPANS', 6)
      stub_const('Koderift::Rails::SpanCap::FIRST_SLOTS', 1)
    end

    # First slice: s0. Then sql s5, custom c0 (already kept, passed over) so
    # c1, sql s4, custom c2.
    it 'passes over a candidate already kept without using the turn' do
      stub_const('Koderift::Rails::SpanCap::FIRST_SLOTS', 2)
      sql    = [entry(start: 0, parent: 'c0')] + (1..5).map { |d| entry(duration: d, start: 10) }
      custom = [entry(duration: 9, start: 100, id: 'c0'), entry(duration: 8, start: 100),
                entry(duration: 7, start: 100)]

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :sql)).to eq([0, 4, 5])
      expect(kept(result, :custom)).to eq([0, 1, 2])
    end

    # s1 needs its 5 ancestors (6 slots) and is skipped; its turn ends and sql
    # stays in the rotation: c0, s2, c1, s3, c2.
    it "skips a span whose chain doesn't fit, ends the turn, and keeps the kind" do
      sql    = [entry(start: 0), entry(duration: 9, start: 10, parent: 'c4'), entry(duration: 8, start: 11),
                entry(duration: 7, start: 12), entry(duration: 6, start: 13)]
      custom = [entry(start: 100, id: 'c0'), entry(start: 100, id: 'c1', parent: 'c0'),
                entry(start: 100, id: 'c2', parent: 'c1'), entry(start: 100, id: 'c3', parent: 'c2'),
                entry(start: 100, id: 'c4', parent: 'c3')]

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :sql)).to eq([0, 2, 3])
      expect(kept(result, :custom)).to eq([0, 1, 2])
    end

    it 'resolves a duplicated ID to the first span carrying it, as the agent does' do
      stub_const('Koderift::Rails::SpanCap::MAX_SPANS', 3)
      sql    = [entry(start: 0), entry(duration: 9, start: 1, parent: 'dup')]
      custom = [entry(start: 100, id: 'dup'), entry(start: 100, id: 'dup'), entry(duration: 5, start: 100, id: 'x')]

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :sql)).to eq([0, 1])
      expect(kept(result, :custom)).to eq([0])
    end

    # s1 needs 2 slots (itself and c) and only 1 is left: it is skipped even
    # though MAX_SPANS has room, and the walk goes on, so s2 takes the slot.
    # Then the rotation keeps s3.
    it 'never lets the first slice past FIRST_SLOTS, and keeps walking past a span that does not fit' do
      stub_const('Koderift::Rails::SpanCap::MAX_SPANS', 3)
      stub_const('Koderift::Rails::SpanCap::FIRST_SLOTS', 2)
      sql    = [entry(start: 0), entry(start: 1, parent: 'c'), entry(start: 2), entry(duration: 5, start: 50)]
      custom = [entry(start: 99, id: 'c')]

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :sql)).to eq([0, 2, 3])
      expect(kept(result, :custom)).to eq([])
    end

    # Most spans name a parent here, so every ID is indexed: still the first
    # carrier wins.
    it 'resolves a duplicated ID to its first carrier when most spans name a parent' do
      stub_const('Koderift::Rails::SpanCap::MAX_SPANS', 3)
      sql    = [entry(start: 0, parent: 'zz'), entry(duration: 9, start: 1, parent: 'dup')]
      custom = [entry(start: 100, id: 'dup', parent: 'zz'), entry(start: 100, id: 'dup', parent: 'zz'),
                entry(duration: 5, start: 100, id: 'x', parent: 'zz')]

      result = cap(lists(sql: sql, custom: custom))

      expect(kept(result, :custom)).to eq([0])
    end

    it 'counts a candidate that sits on a cycle once' do
      stub_const('Koderift::Rails::SpanCap::FIRST_SLOTS', 0)
      stub_const('Koderift::Rails::SpanCap::MAX_SPANS', 3)
      custom = [entry(duration: 9, id: 'a', parent: 'b'), entry(duration: 1, id: 'b', parent: 'a')]

      result = cap(lists(sql: Array.new(4) { entry }, custom: custom))

      expect(result.keep).to eq([[], [0], [], [], [0, 1]])
      expect(result.dropped).to eq(3)
    end

    it 'truncates a Float duration_ms, as the agent does (3.2 and 3.7 tie, so line order wins)' do
      stub_const('Koderift::Rails::SpanCap::MAX_SPANS', 1)
      stub_const('Koderift::Rails::SpanCap::FIRST_SLOTS', 0)

      result = cap(lists(sql: [{ duration_ms: 3.2 }, { duration_ms: 3.7 }, { duration_ms: 0 }]))

      expect(kept(result, :sql)).to eq([0])
    end

    it 'counts the ancestors toward the first slice (only the 1 slot)' do
      stub_const('Koderift::Rails::SpanCap::MAX_SPANS', 4)
      stub_const('Koderift::Rails::SpanCap::FIRST_SLOTS', 2)
      sql    = [entry(start: 0, parent: 'c'), entry(start: 1), entry(start: 2), entry(duration: 5, start: 50)]
      custom = [entry(start: 99, id: 'c')]

      result = cap(lists(sql: sql, custom: custom))

      # First slice: s0 with c (2 slots). Then sql s3 (slowest), then s1.
      expect(kept(result, :sql)).to eq([0, 1, 3])
      expect(kept(result, :custom)).to eq([0])
    end
  end

  describe 'malformed entries' do
    it 'reads nil, String, Float and missing durations, and entries that are not Hashes' do
      sql = Array.new(1_001) do |i|
        case i % 6
        when 0 then entry(duration: nil)
        when 1 then entry(duration: '12')
        when 2 then { duration_ms: Float::NAN, start_ms: Float::INFINITY }
        when 3 then { span_id: 42, parent_span_id: [] }
        when 4 then nil
        else entry(duration: 3.7, start: 1.5)
        end
      end

      result = cap(lists(sql: sql))

      expect(kept(result, :sql).size).to eq(1_000)
    end
  end

  describe 'the fallback' do
    it 'keeps the first 1,000 in line order when the rule raises' do
      allow(described_class).to receive(:choose).and_raise(RuntimeError, 'bug')

      result = described_class.apply(lists(partials: Array.new(700) { entry }, sql: Array.new(700) { entry }))

      expect(result.fallback).to be(true)
      expect(kept(result, :partial)).to eq((0..699).to_a)
      expect(kept(result, :sql)).to eq((0..299).to_a)
      expect(result.dropped).to eq(400)
    end
  end

  # Seeded random shapes: mixed kinds, some nesting under custom spans, some
  # spans without a start.
  describe 'invariants' do
    def random_shape(rng, depth)
      ids    = Array.new(rng.rand(5..40)) { |i| "c#{i}" }
      custom = ids.each_with_index.map do |id, i|
        parent = i.positive? && rng.rand < 0.7 ? ids[[i - rng.rand(1..depth), 0].max] : nil
        entry(duration: rng.rand(0..50), start: rng.rand < 0.9 ? rng.rand(0..5_000) : nil, id: id, parent: parent)
      end
      kind = lambda do |count|
        Array.new(count) do
          entry(duration: rng.rand(0..50), start: rng.rand < 0.9 ? rng.rand(0..5_000) : nil,
                parent: rng.rand < 0.3 ? ids.sample(random: rng) : nil)
        end
      end
      lists(partials: kind.(rng.rand(0..600)), sql: kind.(rng.rand(400..2_500)), search: kind.(rng.rand(0..150)),
            http: kind.(rng.rand(0..300)), custom: custom)
    end

    it 'hold on 200 random lines' do
      rng = Random.new(20_261_207)

      200.times do
        depth  = rng.rand(1..3)
        input  = random_shape(rng, depth)
        total  = input.sum(&:size)
        result = cap(input)
        next expect(total).to be <= 1_000 if result.nil?

        kept  = result.keep.sum(&:size)
        owner = {}
        input.each_with_index { |list, k| list.each_with_index { |e, i| owner[e[:span_id]] ||= [k, i] if e[:span_id] } }

        expect(kept).to be <= 1_000
        expect(result.dropped).to eq(total - kept)
        result.keep.each_with_index do |indexes, k|
          expect(indexes).to eq(indexes.uniq.sort)
          expect(indexes.all? { |i| i < input[k].size }).to be(true)
          indexes.each do |i|
            parent = input[k][i][:parent_span_id]
            at     = parent && owner[parent]
            next if at.nil? || at == [k, i]

            expect(result.keep[at[0]]).to include(at[1])
          end
        end
        input.each_with_index do |list, k|
          expect(result.keep[k].size).to be >= [list.size, 100].min
        end
      end
    end
  end

  describe 'Instrumentation.build_result' do
    it 'writes the kept spans in line order with their own sequence numbers' do
      state = {
        partials:       Array.new(10) { |i| { partial: "p#{i}", duration_ms: 0, span_id: "p#{i}" } },
        queries:        Array.new(1_200) { |i| { sql: "SELECT #{i}", duration_ms: i.even? ? 5 : 0, span_id: "q#{i}" } },
        search_queries: [], external_calls: [], custom_spans: [], breadcrumbs: []
      }

      result = Koderift::Rails::Instrumentation.build_result(state)
      spans  = result[:spans]
      sql    = spans.select { |s| s[:type] == 'sql' }

      expect(spans.size).to eq(1_000)
      expect(result[:spans_dropped]).to eq(210)
      expect(result[:query_count]).to eq(1_200)
      expect(spans.first(10).map { |s| s[:type] }).to all(eq('partial'))
      expect(sql.map { |s| s[:sequence] }).to eq(sql.map { |s| s[:sequence] }.sort)
      expect(sql.map { |s| s[:name] }).to eq(sql.map { |s| "SELECT #{s[:sequence]}" })
      expect(sql.map { |s| s[:sequence] }.each_cons(2).any? { |a, b| b - a > 1 }).to be(true)
    end

    it 'adds no spans_dropped when the unit had 1,000 spans or fewer' do
      state = { partials: [], queries: Array.new(1_000) { |i| { sql: "S#{i}", duration_ms: 1 } },
                search_queries: [], external_calls: [], custom_spans: [], breadcrumbs: [] }

      expect(Koderift::Rails::Instrumentation.build_result(state)).not_to have_key(:spans_dropped)
    end
  end
end
