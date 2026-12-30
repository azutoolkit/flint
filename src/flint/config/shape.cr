require "json"
require "yaml"
require "levenshtein"
require "../error"

module Flint
  struct Config
    # What is wrong with a file, and where.
    record Problem, path : String, line : Int32, message : String do
      def to_s(io : IO) : Nil
        io << "line " << line << ": "
        io << path << ": " unless path.empty?
        io << message
      end
    end

    # What a value of deploy.yml may be. One declaration checks the file (with line numbers), fills in the defaults and
    # writes the JSON Schema an editor completes from, so the three cannot disagree.
    #
    # `read` answers the normalized value, or nil after adding to `problems`.
    abstract class Shape
      getter doc : String

      def initialize(@doc : String = "")
      end

      abstract def read(node : YAML::Nodes::Node, path : String, problems : Array(Problem)) : JSON::Any?
      # The JSON Schema of the value, without its description.
      abstract def schema : Hash(String, JSON::Any)

      def json_schema : JSON::Any
        fields = schema
        fields["description"] = JSON::Any.new(doc) unless doc.empty?
        JSON::Any.new(fields)
      end

      protected def problem(node : YAML::Nodes::Node, path : String, problems : Array(Problem), message : String) : Nil
        problems << Problem.new(path, node.start_line.to_i, message)
      end

      protected def scalar(node : YAML::Nodes::Node, path : String, problems : Array(Problem), expected : String) : String?
        if node.is_a?(YAML::Nodes::Alias)
          problem(node, path, problems, "YAML aliases are not supported")
        elsif !node.is_a?(YAML::Nodes::Scalar) || Shape.null?(node)
          problem(node, path, problems, "expected #{expected}")
        else
          return node.value
        end
        nil
      end

      def self.null?(node : YAML::Nodes::Node) : Bool
        node.is_a?(YAML::Nodes::Scalar) && node.style.plain? && {"", "~", "null", "Null", "NULL"}.includes?(node.value)
      end

      # A plain Hash as the schema's Hash.
      protected def fields(**values) : Hash(String, JSON::Any)
        JSON.parse(values.to_json).as_h
      end
    end

    # Text. An unquoted number or boolean is taken as it is written, so `version: 17.10` stays "17.10".
    class Text < Shape
      def initialize(doc : String = "", @pattern : Regex? = nil, @expected : String = "text")
        super(doc)
      end

      def read(node, path, problems) : JSON::Any?
        value = scalar(node, path, problems, @expected) || return
        if (pattern = @pattern) && !value.matches?(pattern)
          problem(node, path, problems, "expected #{@expected}, got #{value.inspect}")
          return
        end
        JSON::Any.new(value)
      end

      def schema : Hash(String, JSON::Any)
        pattern = @pattern
        return fields(type: "string") unless pattern
        fields(type: "string", pattern: pattern.source.sub(/\A\\A/, "^").sub(/\\z\z/, "$"))
      end
    end

    class Choice < Shape
      def initialize(@values : Array(String), doc : String = "")
        super(doc)
      end

      def read(node, path, problems) : JSON::Any?
        expected = "one of #{@values.join(", ")}"
        value = scalar(node, path, problems, expected) || return
        return JSON::Any.new(value) if @values.includes?(value)
        problem(node, path, problems, "expected #{expected}, got #{value.inspect}")
        nil
      end

      def schema : Hash(String, JSON::Any)
        fields(enum: @values)
      end
    end

    class Whole < Shape
      def initialize(@range : Range(Int64, Int64), doc : String = "")
        super(doc)
      end

      def read(node, path, problems) : JSON::Any?
        expected = "a whole number from #{@range.begin} to #{@range.end}"
        text = scalar(node, path, problems, expected) || return
        value = text.to_i64?
        return JSON::Any.new(value) if value && @range.includes?(value)
        problem(node, path, problems, "expected #{expected}, got #{text.inspect}")
        nil
      end

      def schema : Hash(String, JSON::Any)
        fields(type: "integer", minimum: @range.begin, maximum: @range.end)
      end
    end

    class Flag < Shape
      def read(node, path, problems) : JSON::Any?
        case text = scalar(node, path, problems, "true or false") || return
        when "true"  then JSON::Any.new(true)
        when "false" then JSON::Any.new(false)
        else
          problem(node, path, problems, "expected true or false, got #{text.inspect}")
          nil
        end
      end

      def schema : Hash(String, JSON::Any)
        fields(type: "boolean")
      end
    end

    # A length of time, kept in seconds: `45`, `30s`, `5m`, `2h`, `1d`.
    class Duration < Shape
      UNITS = {"s" => 1_i64, "m" => 60_i64, "h" => 3600_i64, "d" => 86_400_i64}

      def initialize(@range : Range(Int64, Int64), doc : String = "")
        super(doc)
      end

      def read(node, path, problems) : JSON::Any?
        text = scalar(node, path, problems, "a duration such as 30s or 5m") || return
        seconds = Duration.seconds(text)
        return JSON::Any.new(seconds) if seconds && @range.includes?(seconds)
        problem(node, path, problems, "expected a duration such as 30s or 5m, from #{@range.begin}s to #{@range.end}s, got #{text.inspect}")
        nil
      end

      def self.seconds(text : String) : Int64?
        return unless match = text.match(/\A(\d{1,9})([smhd]?)\z/)
        match[1].to_i64 * UNITS.fetch(match[2], 1_i64)
      end

      def schema : Hash(String, JSON::Any)
        fields(type: ["string", "integer"], pattern: "^\\d{1,9}[smhd]?$")
      end
    end

    class List < Shape
      def initialize(@item : Shape, doc : String = "", @min : Int32 = 0, @unique : Bool = false)
        super(doc)
      end

      def read(node, path, problems) : JSON::Any?
        unless node.is_a?(YAML::Nodes::Sequence)
          problem(node, path, problems, "expected a list")
          return
        end
        problem(node, path, problems, "expected at least #{@min} item#{"s" if @min > 1}") if node.nodes.size < @min
        items = node.nodes.map_with_index { |item, index| @item.read(item, "#{path}[#{index}]", problems) }.compact
        if @unique && (twice = items.find { |item| items.count(item) > 1 })
          problem(node, path, problems, "#{twice.as_s? || twice} is listed twice")
        end
        JSON::Any.new(items)
      end

      def schema : Hash(String, JSON::Any)
        fields(type: "array", items: @item.json_schema, minItems: @min, uniqueItems: @unique)
      end
    end

    # A mapping whose keys the person chooses, such as the roles.
    class Table < Shape
      def initialize(@key : Regex, @key_expected : String, @value : Shape, doc : String = "", @min : Int32 = 0)
        super(doc)
      end

      def read(node, path, problems) : JSON::Any?
        pairs = Shape.pairs(node, path, problems) || return
        problem(node, path, problems, "expected at least #{@min} entry") if pairs.size < @min
        values = {} of String => JSON::Any
        pairs.each do |key, (key_node, value)|
          unless key.matches?(@key)
            problem(key_node, path, problems, "#{key.inspect} is not #{@key_expected}")
            next
          end
          @value.read(value, Shape.join(path, key), problems).try { |read| values[key] = read }
        end
        JSON::Any.new(values)
      end

      def schema : Hash(String, JSON::Any)
        fields(type: "object", additionalProperties: @value.json_schema, minProperties: @min)
      end
    end

    abstract class Shape
      def self.join(path : String, key : String) : String
        path.empty? ? key : "#{path}.#{key}"
      end

      # The entries of a mapping by key, or nil after saying what is wrong.
      def self.pairs(node : YAML::Nodes::Node, path : String, problems : Array(Problem)) : Hash(String, {YAML::Nodes::Node, YAML::Nodes::Node})?
        unless node.is_a?(YAML::Nodes::Mapping)
          problems << Problem.new(path, node.start_line.to_i, "expected a mapping")
          return
        end
        pairs = {} of String => {YAML::Nodes::Node, YAML::Nodes::Node}
        node.nodes.each_slice(2) do |(key, value)|
          name = key.is_a?(YAML::Nodes::Scalar) ? key.value : ""
          problems << Problem.new(path, key.start_line.to_i, "#{name} is given twice") if pairs.has_key?(name)
          pairs[name] = {key, value}
        end
        pairs
      end
    end

    # A mapping with known keys. `default` is written as YAML and read like the file, so it is checked and normalized.
    class Record < Shape
      record Field, shape : Shape, required : Bool, default : String?

      getter keys = {} of String => Field

      def field(name : String, shape : Shape, *, required : Bool = false, default : String? = nil) : self
        @keys[name] = Field.new(shape, required, default)
        self
      end

      def read(node, path, problems) : JSON::Any?
        pairs = Shape.pairs(node, path, problems) || return
        pairs.each do |key, (key_node, _)|
          next if @keys.has_key?(key)
          problem(key_node, path, problems, "unknown key #{key.inspect}#{suggestion(key)}")
        end
        values = {} of String => JSON::Any
        @keys.each do |name, field|
          pair = pairs[name]?
          if pair && !Shape.null?(pair[1])
            field.shape.read(pair[1], Shape.join(path, name), problems).try { |value| values[name] = value }
          elsif field.required
            problem(node, path, problems, "#{name} is missing")
          elsif default = field.default
            field.shape.read(YAML::Nodes.parse(default).nodes.first, Shape.join(path, name), problems).try { |value| values[name] = value }
          end
        end
        JSON::Any.new(values)
      end

      private def suggestion(key : String) : String
        near = Levenshtein.find(key, @keys.keys, 2)
        near ? " (did you mean #{near}?)" : ""
      end

      def schema : Hash(String, JSON::Any)
        properties = @keys.transform_values(&.shape.json_schema)
        required = @keys.compact_map { |name, field| name if field.required }
        fields(type: "object", properties: properties, required: required, additionalProperties: false)
      end
    end
  end
end
