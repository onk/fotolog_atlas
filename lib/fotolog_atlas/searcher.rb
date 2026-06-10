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
      warnings = []

      if parsed[:freetext].any?
        embedder = Embedder.new
        text = parsed[:freetext].join(" ")
        blob = embedder.to_blob(embedder.embed(text))
        distances = @db.vector_search(blob, limit: 200)
        candidate_ids = distances.keys
      end

      if parsed[:tags].any?
        tag_result = resolve_tag_ids(parsed[:tags])
        warnings.concat(tag_result[:warnings])
        candidate_ids = candidate_ids ? (candidate_ids & tag_result[:ids]) : tag_result[:ids]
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
        total = @db.count_photos(conditions:, ids: candidate_ids)
        rows = @db.search_photos(conditions:, ids: candidate_ids, order: :shot_at, limit: PER_PAGE, offset:)
      end

      {
        photos: rows,
        total:,
        page:,
        per_page: PER_PAGE,
        total_pages: (total.to_f / PER_PAGE).ceil,
        parsed:,
        warnings:
      }
    end

    def adjacent_ids(current_id, query)
      parsed = @parser.parse(query)
      has_filter = parsed.values.any? { |v| v && v != [] && v != {} }

      unless has_filter
        ids = @db.photo_ids_by_shot_at
        return adjacent_from(ids, current_id)
      end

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
        tag_result = resolve_tag_ids(parsed[:tags])
        candidate_ids = candidate_ids ? (candidate_ids & tag_result[:ids]) : tag_result[:ids]
      end

      conditions = { location: parsed[:location], date: parsed[:date] }
      total = @db.count_photos(conditions:, ids: candidate_ids)
      rows = @db.search_photos(conditions:, ids: candidate_ids, order: :shot_at, limit: total, offset: 0)

      sorted = if parsed[:freetext].any?
        rows.sort_by { |r| distances[r["id"]] || Float::INFINITY }
      else
        rows
      end

      adjacent_from(sorted.map { |r| r["id"] }, current_id)
    end

    private

    def resolve_tag_ids(tags)
      warnings = []
      ids = nil

      tags.each do |tag|
        tag_ids = if tag.length <= 2
          warnings << "「#{tag}」は2文字以下のため LIKE 検索を使用しています（FTS より低速・広範囲になる場合があります）"
          @db.tag_like_search(tag)
        else
          @db.fts_search(tag)
        end
        ids = ids ? (ids & tag_ids) : tag_ids
      end

      { ids: ids || [], warnings: }
    end

    def adjacent_from(ids, current_id)
      idx = ids.index(current_id)
      return [nil, nil] unless idx

      prev_id = idx > 0 ? ids[idx - 1] : nil
      next_id = idx < ids.size - 1 ? ids[idx + 1] : nil
      [prev_id, next_id]
    end
  end
end
