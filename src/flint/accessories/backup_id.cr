module Flint
  # A backup is named by its time in UTC: `261230-030000`. One that a deploy made before its migration has the id of the
  # release: `261230-030000-k3xq`.
  struct BackupId
    include Comparable(BackupId)

    PATTERN = /\A\d{6}-\d{6}(?:-[a-z0-9]{1,20})?\z/

    getter text : String

    def self.parse?(text : String) : BackupId?
      new(text) if text.matches?(PATTERN) && time?(text)
    end

    def self.time?(text : String) : Time?
      Time.parse_utc(text[0, 13], "%y%m%d-%H%M%S")
    rescue Time::Format::Error | ArgumentError
      nil
    end

    protected def initialize(@text : String)
    end

    def <=>(other : BackupId) : Int32
      text <=> other.text
    end

    def snapshot? : Bool
      text.size > 13
    end

    def time : Time
      BackupId.time?(text) || Time::UNIX_EPOCH
    end

    def to_s(io : IO) : Nil
      io << text
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(text)
    end
  end
end
