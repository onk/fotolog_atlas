module FotologAtlas
  class QueryParser
    def parse(q)
      result = { location: nil, date: nil, tags: [], freetext: [] }
      return result if q.nil? || q.strip.empty?

      q.split.each do |token|
        case token
        when /\Alocation:(.+)\z/ then result[:location] = $1
        when /\Adate:(\d{4}(?:-\d{2}(?:-\d{2})?)?)\z/ then result[:date] = $1
        when /\Atag:(.+)\z/ then result[:tags] << $1
        else result[:freetext] << token
        end
      end
      result
    end
  end
end
