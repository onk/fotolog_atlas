require "anthropic"
require "base64"
require "json"
require "time"

module FotologAtlas
  class Tagger
    MODEL_DEFAULT = "claude-haiku-4-5-20251001"

    PROMPT = <<~PROMPT
      この写真を分析し、以下の JSON のみを返してください（説明不要）：
      {
        "tags": ["タグ1", ...],
        "description": "日本語での詳細な説明（2〜3 文）",
        "location": "推定撮影場所（特定できなければ null）",
        "scene": "シーン種別（風景/建物/人物/食べ物/動物/その他）"
      }
      tags は被写体・場所・季節・天気・雰囲気など 10〜20 個。
    PROMPT

    def initialize
      @client = Anthropic::Client.new(api_key: ENV.fetch("ANTHROPIC_API_KEY"))
      @model = ENV.fetch("ANTHROPIC_MODEL", MODEL_DEFAULT)
    end

    def analyze(path)
      image_data = Base64.strict_encode64(File.binread(path))
      media_type = "image/jpeg"

      response = @client.messages(
        parameters: {
          model: @model,
          max_tokens: 1024,
          messages: [
            {
              role: "user",
              content: [
                { type: "image", source: { type: "base64", media_type:, data: image_data } },
                { type: "text", text: PROMPT }
              ]
            }
          ]
        }
      )

      raw = response.dig("content", 0, "text") || ""
      json_str = raw[/\{.*\}/m] || raw
      parsed = JSON.parse(json_str)

      {
        tags: Array(parsed["tags"]).join(" "),
        description: parsed["description"],
        location: parsed["location"],
        scene: parsed["scene"],
        raw_json: raw
      }
    rescue JSON::ParserError
      { tags: "", description: nil, location: nil, scene: nil, raw_json: raw }
    end

    def shot_at_from(path)
      basename = File.basename(path, ".*")
      if basename =~ /\A(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})\z/
        "#{$1}-#{$2}-#{$3} #{$4}:#{$5}:#{$6}"
      end
    rescue
      nil
    end
  end
end
