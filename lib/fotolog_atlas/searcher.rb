require_relative "query_parser"
require_relative "embedder"

module FotologAtlas
  class Searcher
    PER_PAGE = 20

    def initialize(db)
      @db = db
      @parser = QueryParser.new
    end

    def search(query, page: 1)
      parsed = @parser.parse(query)
      offset = (page - 1) * PER_PAGE

      candidate_ids = nil
      distances = {}

      if parsed[:freetext].any?
        embedder = Embedder.new
        text = parsed[:freetext].join(" ")
        blob = embedder.to_blob(embedder.embed(text))
        distances = @db.vector_search(blob, limit: 200)
        candidate_ids = distances.keys
      end

      if parsed[:tags].any?
        fts_query = parsed[:tags].join(" AND ")
        fts_ids = @db.fts_search(fts_query)
        candidate_ids = candidate_ids ? (candidate_ids & fts_ids) : fts_ids
      end

      conditions = { location: parsed[:location], date: parsed[:date] }
      has_vector = parsed[:freetext].any?

      if has_vector
        total_candidates = @db.count_photos(conditions:, ids: candidate_ids)
        all_rows = @db.search_photos(conditions:, ids: candidate_ids, order: :shot_at, limit: total_candidates, offset: 0)
        sorted = all_rows.sort_by { |r| distances[r["id"]] || Float::INFINITY }
        total = sorted.size
        rows = sorted.slice(offset, PER_PAGE) || []
      else
        order = candidate_ids ? :shot_at : :shot_at
        total = @db.count_photos(conditions:, ids: candidate_ids)
        rows = @db.search_photos(conditions:, ids: candidate_ids, order:, limit: PER_PAGE, offset:)
      end

      {
        photos: rows,
        total:,
        page:,
        per_page: PER_PAGE,
        total_pages: (total.to_f / PER_PAGE).ceil,
        parsed:
      }
    end

    def adjacent_ids(current_id, query)
      parsed = @parser.parse(query)
      has_filter = parsed.values.any? { |v| v && v != [] && v != {} }

      if has_filter
        result = search(query, page: 1)
        # fetch all matching ids
        total = result[:total]
        all = if total > PER_PAGE
          embedder = nil
          distances = {}
          candidate_ids = nil

          if parsed[:freetext].any?
            embedder = Embedder.new
            text = parsed[:freetext].join(" ")
            blob = embedder.to_blob(embedder.embed(text))
            distances = @db.vector_search(blob, limit: 200)
            candidate_ids = distances.keys
          end

          if parsed[:tags].any?
            fts_query = parsed[:tags].join(" AND ")
            fts_ids = @db.fts_search(fts_query)
            candidate_ids = candidate_ids ? (candidate_ids & fts_ids) : fts_ids
          end

          conditions = { location: parsed[:location], date: parsed[:date] }

          if parsed[:freetext].any?
            rows = @db.search_photos(conditions:, ids: candidate_ids, order: :shot_at, limit: total, offset: 0)
            rows.sort_by { |r| distances[r["id"]] || Float::INFINITY }
          else
            @db.search_photos(conditions:, ids: candidate_ids, order: :shot_at, limit: total, offset: 0)
          end
        else
          result[:photos]
        end
        ids = all.map { |r| r["id"] }
      else
        ids = @db.photo_ids_by_shot_at
      end

      idx = ids.index(current_id)
      return [nil, nil] unless idx

      prev_id = idx > 0 ? ids[idx - 1] : nil
      next_id = idx < ids.size - 1 ? ids[idx + 1] : nil
      [prev_id, next_id]
    end
  end
end
