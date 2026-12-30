require "sqlite3"
require "cql"
require "./journal"
require "../error"

module Flint
  module Saga
    # The sagas of this checkout, in `.flint/state.db`. A copy of each journal is also kept on the primary host, from
    # which another machine can `import` it.
    class Store
      PATH = ".flint/state.db"

      # A saga as it was planned. `plan` is JSON and does not change.
      record Entry, id : String, service : String, plan : String, created_at : Time

      record Line, step : String, target : String, text : String, at : Time

      @schema : CQL::Schema

      def initialize(path : String = PATH)
        Dir.mkdir_p(File.dirname(path), 0o700)
        @schema = CQL::Schema.define(:flint, "sqlite3://#{path}?journal_mode=wal&synchronous=full&busy_timeout=5000", CQL::Adapter::SQLite) do
          table :sagas do
            primary :id, String, auto_increment: false
            column :service, String
            column :plan, String
            column :created_at, Int64
          end
          table :events do
            primary :id, Int64, auto_increment: true
            column :saga_id, String
            column :number, Int32
            column :event, String
            index [:saga_id, :number], unique: true
          end
          table :lines do
            primary :id, Int64, auto_increment: true
            column :saga_id, String
            column :step, String
            column :target, String
            column :text, String
            column :at, Int64
            index [:saga_id]
          end
        end
        @schema.build
      end

      def close : Nil
        @schema.close
      end

      def create(id : String, service : String, plan : String, at : Time = Time.utc) : Entry
        @schema.insert.into(:sagas).values(id: id, service: service, plan: plan, created_at: at.to_unix_ms).commit
        Entry.new(id, service, plan, Time.unix_ms(at.to_unix_ms))
      end

      def find?(id : String) : Entry?
        rows = @schema.query.from(:sagas).select(:id, :service, :plan, :created_at).where(id: id).all(as: {String, String, String, Int64})
        rows.first?.try { |row| entry(row) }
      end

      # The newest sagas of a service first.
      def recent(service : String, limit : Int32 = 20) : Array(Entry)
        @schema.query.from(:sagas).select(:id, :service, :plan, :created_at).where(service: service)
          .order(created_at: :desc, id: :desc).limit(limit).all(as: {String, String, String, Int64}).map { |row| entry(row) }
      end

      private def entry(row : {String, String, String, Int64}) : Entry
        Entry.new(row[0], row[1], row[2], Time.unix_ms(row[3]))
      end

      def events(id : String) : Array(Event)
        @schema.query.from(:events).select(:event).where(saga_id: id).order(:number).all(as: String).map { |json| Event.from_json(json) }
      end

      # The saga's journal, open for writing. Two writers of one journal collide on the event's number, and the second
      # one stops.
      def journal(id : String) : Journal
        Journal.new(events(id)) { |event| write(id, event) }
      end

      private def write(id : String, event : Event) : Nil
        @schema.insert.into(:events).values(saga_id: id, number: event.number, event: event.to_json).commit
      end

      # Takes over a saga from its copy on a host. The copy wins when it knows more than this store.
      def import(id : String, service : String, plan : String, at : Time, copied : Array(Event)) : Nil
        @schema.transaction do
          create(id, service, plan, at) unless find?(id)
          known = events(id).size
          copied.skip(known).each { |event| write(id, event) }
        end
      end

      def log(id : String, step : String, target : String, text : String) : Nil
        @schema.insert.into(:lines).values(saga_id: id, step: step, target: target, text: text, at: Time.utc.to_unix_ms).commit
      end

      def lines(id : String, limit : Int32 = 1000) : Array(Line)
        @schema.query.from(:lines).select(:step, :target, :text, :at).where(saga_id: id).order(id: :desc).limit(limit)
          .all(as: {String, String, String, Int64}).reverse!.map { |row| Line.new(row[0], row[1], row[2], Time.unix_ms(row[3])) }
      end
    end
  end
end
