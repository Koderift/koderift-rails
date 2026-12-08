# frozen_string_literal: true

module Koderift
  module Rails
    # Chooses which spans a request, job or transaction line keeps when its unit
    # recorded more than MAX_SPANS. Before 2.5.0 every span went on the line, so
    # a unit running thousands of queries wrote a line of megabytes (and in a
    # Sidekiq process Sidekiq's Rails integration writes it a second time, to
    # Sidekiq's log).
    #
    # It works on Instrumentation's raw entries, before any span hash is built,
    # in the order lines carry them ("line order"): every partial, then every
    # query, search, HTTP call and custom span, each kind in recording order.
    #
    # The rule:
    #
    #   1. The first FIRST_SLOTS slots go to the spans that started first, by
    #      start_ms (spans without one come after; ties to line order). Each
    #      takes its cut ancestors with it, inside those slots, or is skipped.
    #   2. Then the kinds take turns, in line order, each offering its slowest
    #      span not yet kept (ties to line order), with its cut ancestors,
    #      until MAX_SPANS are kept. A candidate already kept is passed over
    #      without using the turn. One that doesn't fit with its ancestors is
    #      skipped, and the turn ends. A kind with nothing left leaves.
    #   3. The kept spans keep line order and their index (`sequence`).
    #
    # An in-line parent is the first span in line order carrying the
    # parent_span_id; a span naming itself has none; an ID no span here carries
    # belongs to another line and is left alone. Those are the Koderift agent's
    # rules (LogAgent::Parser#reconnect_ancestors). Taking turns is the agent's
    # fair share, so an agent that trims a line to 100 spans picks the same ones
    # from the capped line as from the full one, while every kind keeps at least
    # min(count, 100).
    #
    # Ruby 2.7 compatible, and no recursion: a SystemStackError isn't a
    # StandardError and would fail the request or job.
    module SpanCap
      MAX_SPANS   = 1_000
      FIRST_SLOTS = 100

      # keep: one Array per kind, the kept indexes in ascending order.
      # dropped: how many recorded spans were left out.
      # fallback: true when the rule raised and FALLBACK ran instead.
      Result = Struct.new(:keep, :dropped, :fallback)

      class << self
        # lists: the five raw entry Arrays in line order (partials, queries,
        # searches, HTTP calls, custom spans). Nil when they hold MAX_SPANS or
        # fewer between them: the line keeps everything, as before 2.5.0.
        def apply(lists)
          total = lists.sum(&:size)
          return nil if total <= MAX_SPANS

          begin
            choose(lists, total)
          rescue StandardError
            fallback(lists, total)
          end
        end

        # The first MAX_SPANS in line order. Only for a rule that raised: it
        # keeps partials first and can cut a kept span's parent, but the line
        # keeps spans and the unit its outcome.
        def fallback(lists, total)
          room = MAX_SPANS
          keep = lists.map do |list|
            n     = [list.size, room].min
            room -= n
            (0...n).to_a
          end
          Result.new(keep, total - MAX_SPANS, true)
        end

        private

        # Positions run through the lists in line order. Sort keys are packed
        # Integers, key = value * total + position, so a plain Integer sort
        # breaks ties by position and `key % total` gives the position back.
        def choose(lists, total)
          kinds   = lists.size
          offsets = Array.new(kinds)
          slowest = Array.new(kinds) { [] } # -duration * total + position
          timed   = []                      # start_ms * total + position
          untimed = []                      # positions with no start_ms
          pids    = nil                     # parent_span_id by position, if any

          p = 0
          lists.each_with_index do |list, k|
            offsets[k] = p
            keys = slowest[k]
            list.each do |entry|
              if entry.is_a?(Hash)
                keys << ((-integer(entry[:duration_ms]) * total) + p)
                start = start_ms(entry[:start_ms])
                start ? timed << ((start * total) + p) : untimed << p
                pid = entry[:parent_span_id]
                (pids ||= Array.new(total))[p] = pid if pid.is_a?(String) && !pid.empty?
              else
                keys << p
                untimed << p
              end
              p += 1
            end
          end

          parent = parents(lists, pids)
          kept   = Array.new(total, false)
          taken  = []
          seen   = pids ? Array.new(total) : nil # walk number that last saw it
          walk   = 0

          # Takes q with its cut ancestors if the lot fits within `limit` kept
          # spans; true when it did. A walk ends at a kept span (whose own
          # ancestors are kept), at the root, at a span it has already seen (a
          # cycle), or as soon as the chain can't fit: at most
          # limit - taken.size steps.
          take = lambda do |q, limit|
            chain = nil
            at    = parent[q]
            if at
              chain    = []
              walk    += 1
              seen[q]  = walk
              room     = limit - taken.size - 1
              while at && !kept[at] && seen[at] != walk
                return false if chain.size >= room

                seen[at] = walk
                chain << at
                at = parent[at]
              end
            end
            return false if taken.size + 1 + (chain ? chain.size : 0) > limit

            kept[q] = true
            taken << q
            chain&.each do |a|
              kept[a] = true
              taken << a
            end
            true
          end

          # 1. The first slots, by start time; spans with no start after.
          timed.sort!
          catch(:full) do
            [timed.map { |key| key % total }, untimed].each do |positions|
              positions.each do |q|
                throw :full if taken.size >= FIRST_SLOTS
                take.call(q, FIRST_SLOTS) unless kept[q]
              end
            end
          end

          # 2. The slowest of each kind, kinds taking turns.
          slowest.each(&:sort!)
          cursor = Array.new(kinds, 0)
          active = (0...kinds).reject { |k| slowest[k].empty? }
          until taken.size >= MAX_SPANS || active.empty?
            still = []
            active.each do |k|
              break if taken.size >= MAX_SPANS

              queue = slowest[k]
              c     = cursor[k]
              c += 1 while c < queue.size && kept[queue[c] % total]
              cursor[k] = c
              next if c >= queue.size

              take.call(queue[c] % total, MAX_SPANS)
              cursor[k] = c + 1
              still << k
            end
            active = still
          end

          keep = Array.new(kinds) { [] }
          k    = 0
          taken.sort!.each do |q|
            k += 1 while k + 1 < kinds && q >= offsets[k + 1]
            keep[k] << (q - offsets[k])
          end
          Result.new(keep, total - taken.size, false)
        end

        NO_PARENTS = [].freeze

        # By position, the position of its in-line parent: the first span in
        # line order carrying the parent_span_id, never itself. Only the IDs
        # some span names are looked up.
        def parents(lists, pids)
          return NO_PARENTS unless pids

          # When most spans name a parent, indexing every ID is cheaper than
          # collecting the named ones first.
          every  = pids.count { |pid| pid } * 2 > pids.size
          wanted = {}
          pids.each { |pid| wanted[pid] = true if pid } unless every
          owner = {}
          p = 0
          lists.each do |list|
            list.each do |entry|
              if entry.is_a?(Hash)
                id = entry[:span_id]
                owner[id] = p if (every ? id.is_a?(String) : wanted.key?(id)) && !owner.key?(id)
              end
              p += 1
            end
          end

          parent = Array.new(pids.size)
          pids.each_with_index do |pid, q|
            next unless pid

            at = owner[pid]
            parent[q] = at if at && at != q
          end
          parent
        end

        # As the agent reads a span's duration_ms.
        def integer(value)
          case value
          when Integer, String, nil then value.to_i
          when Float then value.finite? ? value.to_i : 0
          else 0
          end
        end

        def start_ms(value)
          case value
          when Integer then value
          when Float then value.finite? ? value.round : nil
          end
        end
      end
    end
  end
end
