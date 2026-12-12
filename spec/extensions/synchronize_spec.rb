# frozen_string_literal: true

DB.create_table :sync_test do
  column :count, :integer, default: 0
end

DB[:sync_test].insert(count: 0)

RSpec.describe "syncronize" do
  def locks_count
    DB[:pg_locks].where(locktype: "advisory", objid: "315964566").count
  end

  def update!
    DB.synchronize_with(:increase_lock) do
      prev_count = DB[:sync_test].first[:count]
      sleep 1
      DB[:sync_test].update(count: prev_count + 1)
    end
  end

  it "updates the field" do
    threads = []
    threads << Thread.new { update! }
    threads << Thread.new { update! }
    threads.each(&:join)
    expect(DB[:sync_test].first[:count]).to eq(2)
  end

  describe "lock key in the SQL comment" do
    # Collects every message Sequel logs as a separate entry,
    # so a multiline query stays in one piece
    let(:logger) do
      Class.new do
        attr_reader :messages

        def initialize
          @messages = []
        end

        %i[debug info warn error].each do |level|
          define_method(level) { |message| messages << message }
        end
      end.new
    end

    # Lock queries exactly as they were sent to the database, without the "(0.000123s) " prefix
    let(:lock_queries) do
      logger.messages.grep(/pg_try_advisory_xact_lock/).map do |message|
        message.sub(/\A\(\d+\.\d+s\) /, "")
      end
    end

    around do |example|
      DB.loggers << logger
      example.run
    ensure
      DB.loggers.delete(logger)
    end

    it "requires sql_comments to be loaded into the database" do
      db = Sequel.connect(DB.uri)
      db.extension :synchronize

      expect { db.synchronize_with(:ruby) { nil } }.to raise_error(NoMethodError, /comment/)

      db.extension :sql_comments
      expect(db.synchronize_with(:ruby, :forever) { :result }).to eq(:result)
    ensure
      db.disconnect
    end

    it "appends the key as a line comment" do
      DB.synchronize_with(:ruby, :forever) { nil }

      expect(lock_queries).to eq(["SELECT pg_try_advisory_xact_lock(3764656399) -- ruby-forever\n"])
    end

    it "does not quote the key as a string literal" do
      DB.synchronize_with("it's", "a ? key") { nil }

      expect(lock_queries.first).to end_with(" -- it's-a ? key\n")
    end

    context "with a key trying to escape the comment" do
      let(:key) { "users-1\n; CREATE TABLE sync_injected (id integer) -- */\r; SELECT 1 --\f\v\t'" }

      after { DB.drop_table?(:sync_injected) }

      it "keeps the whole key inside a single line comment" do
        DB.synchronize_with(key) { nil }

        expect(lock_queries.size).to eq(1)

        statement, comment = lock_queries.first.split(" -- ", 2)
        expect(statement).to match(/\ASELECT pg_try_advisory_xact_lock\(\d+\)\z/)
        expect(comment).to eq(
          "users-1 ; CREATE TABLE sync_injected (id integer) -- */ ; SELECT 1 -- '\n",
        )
      end

      it "does not execute SQL from the key" do
        yielded = false
        DB.synchronize_with(key) { yielded = true }

        expect(yielded).to eq(true)
        expect(DB.table_exists?(:sync_injected)).to eq(false)
      end

      it "still locks on the original key" do
        hash = Digest::MD5.hexdigest(key)[0..7].hex

        DB.synchronize_with(key) do
          expect(DB[:pg_locks].where(locktype: "advisory", objid: hash).count).to eq(1)
        end
      end
    end
  end
end
