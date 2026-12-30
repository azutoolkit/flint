require "json"

module Flint
  # What `flint history --json` prints, and what `flint/dev` reads. It needs neither the database nor deploy.yml, so an
  # app that shows it links nothing of Flint's.
  struct HistoryDocument
    include JSON::Serializable

    VERSION = 1

    # One place a step works on: a host, or `local`.
    record Target, host : String, progress : String, error : String? do
      include JSON::Serializable
    end

    record Step, id : String, effect : String, targets : Array(Target) do
      include JSON::Serializable
    end

    # One deploy or rollback as its journal has it. `lines` is there for the newest one only.
    record Entry, id : String, kind : String, release : String, previous : String?, version : String, by : String,
      status : String, reason : String?, gate : String?, committed : Bool, at : Int64, steps : Array(Step), lines : Array(String)? do
      include JSON::Serializable

      # It ended, or a person has to decide. Of the others the journal does not tell whether flint still works on them.
      def settled? : Bool
        status.in?("completed", "undone", "waiting")
      end
    end

    getter? ok : Bool = true
    getter v : Int32 = VERSION
    getter service : String
    # The release that serves, as far as this machine knows.
    getter serving : String?
    # Newest first.
    getter recent : Array(Entry)

    def initialize(@service : String, @recent : Array(Entry))
      @serving = @recent.find(&.committed).try(&.release)
    end
  end
end
