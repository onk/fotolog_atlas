require "sinatra/base"
require "sinatra/json"
require "json"
require_relative "database"
require_relative "searcher"

module FotologAtlas
  class App < Sinatra::Base
    set :views, File.expand_path("../../views", __dir__)
    set :public_folder, File.expand_path("../../public", __dir__)

    helpers do
      def db
        @db ||= Database.new(ENV.fetch("FOTOLOG_DB_PATH", File.join(ENV["HOME"], ".fotolog_atlas.db")))
      end

      def searcher
        @searcher ||= Searcher.new(db)
      end

      def h(text)
        Rack::Utils.escape_html(text.to_s)
      end
    end

    get "/" do
      q = params[:q].to_s.strip
      page = [params[:page].to_i, 1].max
      @query = q
      @result = searcher.search(q, page:)
      @photos = @result[:photos]
      @page = @result[:page]
      @total_pages = @result[:total_pages]
      @total = @result[:total]
      erb :index
    end

    get "/photos/:id" do
      @photo = db.find_photo(params[:id].to_i)
      halt 404, "Not found" unless @photo
      @query = params[:q].to_s.strip
      @prev_id, @next_id = searcher.adjacent_ids(@photo["id"], @query)
      @similar = db.similar_photos(@photo["id"])
      erb :photo
    end

    get "/photos/:id/image" do
      photo = db.find_photo(params[:id].to_i)
      halt 404 unless photo
      path = photo["path"]
      halt 404 unless File.exist?(path)
      send_file path, type: "image/jpeg", disposition: "inline"
    end

    put "/photos/:id" do
      content_type :json
      photo = db.find_photo(params[:id].to_i)
      halt 404, { error: "Not found" }.to_json unless photo

      body = JSON.parse(request.body.read)
      fields = {}
      fields[:tags] = body["tags"].is_a?(Array) ? body["tags"].join(" ") : body["tags"].to_s if body.key?("tags")
      fields[:description] = body["description"].to_s if body.key?("description")
      fields[:location] = body["location"].to_s if body.key?("location")
      fields[:latitude] = body["latitude"]&.to_f if body.key?("latitude")
      fields[:longitude] = body["longitude"]&.to_f if body.key?("longitude")

      db.update_photo_fields(photo["id"], fields)

      if fields[:tags] || fields[:description]
        begin
          require_relative "embedder"
          embedder = Embedder.new
          updated = db.find_photo(photo["id"])
          text = [updated["tags"], updated["description"]].compact.join(" ")
          blob = embedder.to_blob(embedder.embed(text))
          db.upsert_embedding(photo["id"], blob)
        rescue => e
          STDERR.puts "Embedding update failed: #{e.message}"
        end
      end

      { ok: true }.to_json
    end

    get "/search" do
      content_type :json
      q = params[:q].to_s.strip
      page = [params[:page].to_i, 1].max
      result = searcher.search(q, page:)
      result.to_json
    end
  end
end
