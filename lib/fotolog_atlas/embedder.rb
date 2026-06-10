require "openai"

module FotologAtlas
  class Embedder
    MODEL = "text-embedding-3-small"
    DIMENSIONS = 512

    def initialize
      @client = OpenAI::Client.new(access_token: ENV.fetch("OPENAI_API_KEY"))
    end

    def embed(text)
      response = @client.embeddings(
        parameters: {
          model: MODEL,
          input: text,
          dimensions: DIMENSIONS
        }
      )
      vector = response.dig("data", 0, "embedding")
      raise "Embedding failed: #{response.inspect}" unless vector
      vector
    end

    def to_blob(vector)
      vector.pack("f#{vector.size}")
    end
  end
end
