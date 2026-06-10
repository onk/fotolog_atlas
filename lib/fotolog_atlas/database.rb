require "sqlite3"
require "sqlite_vec"

module FotologAtlas
  class Database
    def initialize(path)
      @db = SQLite3::Database.new(path)
      @db.results_as_hash = true
      @db.enable_load_extension(true)
      SqliteVec.load(@db)
      @db.enable_load_extension(false)
      setup_schema
    end

    def setup_schema
      @db.execute_batch(<<~SQL)
        CREATE TABLE IF NOT EXISTS photos (
          id          INTEGER PRIMARY KEY,
          path        TEXT NOT NULL UNIQUE,
          shot_at     TEXT,
          tags        TEXT,
          description TEXT,
          location    TEXT,
          latitude    REAL,
          longitude   REAL,
          scene       TEXT,
          raw_json    TEXT,
          indexed_at  TEXT DEFAULT (datetime('now'))
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS photos_fts USING fts5(
          tags,
          content = 'photos',
          content_rowid = 'id',
          tokenize = 'trigram'
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS vec_photos USING vec0(
          embedding float[512]
        );

        CREATE TRIGGER IF NOT EXISTS photos_ai AFTER INSERT ON photos BEGIN
          INSERT INTO photos_fts(rowid, tags) VALUES (new.id, new.tags);
        END;

        CREATE TRIGGER IF NOT EXISTS photos_ad AFTER DELETE ON photos BEGIN
          INSERT INTO photos_fts(photos_fts, rowid, tags) VALUES ('delete', old.id, old.tags);
        END;

        CREATE TRIGGER IF NOT EXISTS photos_au AFTER UPDATE ON photos BEGIN
          INSERT INTO photos_fts(photos_fts, rowid, tags) VALUES ('delete', old.id, old.tags);
          INSERT INTO photos_fts(rowid, tags) VALUES (new.id, new.tags);
        END;
      SQL
    end

    def photo_id_for(path)
      @db.get_first_value("SELECT id FROM photos WHERE path = ?", path)
    end

    def embedding_exists?(id)
      @db.get_first_value("SELECT rowid FROM vec_photos WHERE rowid = ?", id) ? true : false
    end

    def insert_photo(attrs)
      @db.execute(
        "INSERT INTO photos (path, shot_at, tags, description, location, latitude, longitude, scene, raw_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        attrs.values_at(:path, :shot_at, :tags, :description, :location, :latitude, :longitude, :scene, :raw_json)
      )
      @db.last_insert_row_id
    end

    def update_photo(id, attrs)
      @db.execute(
        "UPDATE photos SET tags=?, description=?, location=?, latitude=?, longitude=?, scene=?, raw_json=?, indexed_at=datetime('now') WHERE id=?",
        [attrs[:tags], attrs[:description], attrs[:location], attrs[:latitude], attrs[:longitude], attrs[:scene], attrs[:raw_json], id]
      )
    end

    def upsert_embedding(id, vector_blob)
      existing = @db.get_first_value("SELECT rowid FROM vec_photos WHERE rowid = ?", id)
      if existing
        @db.execute("UPDATE vec_photos SET embedding = ? WHERE rowid = ?", [vector_blob, id])
      else
        @db.execute("INSERT INTO vec_photos(rowid, embedding) VALUES (?, ?)", [id, vector_blob])
      end
    end

    def find_photo(id)
      @db.get_first_row("SELECT * FROM photos WHERE id = ?", id)
    end

    def find_photo_by_path(path)
      @db.get_first_row("SELECT * FROM photos WHERE path = ?", path)
    end

    def update_photo_fields(id, fields)
      sets = fields.keys.map { |k| "#{k} = ?" }.join(", ")
      @db.execute("UPDATE photos SET #{sets} WHERE id = ?", [*fields.values, id])
      if fields.key?(:tags)
        @db.execute("INSERT INTO photos_fts(photos_fts, rowid, tags) VALUES ('delete', ?, ?)", [id, fields[:tags]])
        @db.execute("INSERT INTO photos_fts(rowid, tags) VALUES (?, ?)", [id, fields[:tags]])
      end
    end

    def vector_search(vector_blob, limit: 100)
      rows = @db.execute(
        "SELECT rowid, distance FROM vec_photos WHERE embedding MATCH ? AND k = ?",
        [vector_blob, limit]
      )
      rows.each_with_object({}) { |r, h| h[r["rowid"] || r[0]] = r["distance"] || r[1] }
    end

    def similar_photos(id, limit: 7)
      blob = @db.get_first_value("SELECT embedding FROM vec_photos WHERE rowid = ?", id)
      return [] unless blob

      rows = @db.execute(
        "SELECT rowid, distance FROM vec_photos WHERE embedding MATCH ? AND k = ?",
        [blob, limit + 1]
      )
      similar_ids = rows
        .map { |r| [r["rowid"] || r[0], r["distance"] || r[1]] }
        .reject { |rowid, _| rowid == id }
        .first(limit)
        .map { |rowid, _| rowid }

      return [] if similar_ids.empty?

      placeholders = similar_ids.map { "?" }.join(",")
      photos = @db.execute(
        "SELECT * FROM photos WHERE id IN (#{placeholders})",
        similar_ids
      )
      photos.sort_by { |p| similar_ids.index(p["id"]) }
    end

    def fts_search(tag_query)
      rows = @db.execute(
        "SELECT rowid FROM photos_fts WHERE tags MATCH ?",
        tag_query
      )
      rows.map { |r| r["rowid"] || r[0] }
    end

    def tag_like_search(tag)
      rows = @db.execute(
        "SELECT id FROM photos WHERE tags LIKE ?",
        "%#{tag}%"
      )
      rows.map { |r| r["id"] || r[0] }
    end

    def search_photos(conditions: {}, ids: nil, order: :shot_at, limit: 20, offset: 0)
      where = ["1=1"]
      params = []

      if ids
        placeholders = ids.map { "?" }.join(",")
        where << "id IN (#{placeholders})"
        params.concat(ids)
      end

      if conditions[:location]
        where << "location LIKE ?"
        params << "%#{conditions[:location]}%"
      end

      if conditions[:date]
        where << "shot_at LIKE ?"
        params << "#{conditions[:date]}%"
      end

      sql = "SELECT * FROM photos WHERE #{where.join(" AND ")} ORDER BY #{order} LIMIT ? OFFSET ?"
      params << limit << offset
      @db.execute(sql, params)
    end

    def count_photos(conditions: {}, ids: nil)
      where = ["1=1"]
      params = []

      if ids
        placeholders = ids.map { "?" }.join(",")
        where << "id IN (#{placeholders})"
        params.concat(ids)
      end

      if conditions[:location]
        where << "location LIKE ?"
        params << "%#{conditions[:location]}%"
      end

      if conditions[:date]
        where << "shot_at LIKE ?"
        params << "#{conditions[:date]}%"
      end

      @db.get_first_value("SELECT COUNT(*) FROM photos WHERE #{where.join(" AND ")}", params)
    end

    def all_paths
      @db.execute("SELECT path FROM photos").map { |r| r["path"] || r[0] }
    end

    def photo_ids_by_shot_at
      @db.execute("SELECT id FROM photos ORDER BY shot_at").map { |r| r["id"] || r[0] }
    end

    def close
      @db.close
    end
  end
end
