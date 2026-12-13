#!/usr/bin/env ruby

require 'pathname'
require 'net/http'
require 'uri'
require 'cinch'
require_relative 'CinchPatch.rb'
require 'json'
require 'sqlite3'
require_relative 'Hooks.rb'
require_relative 'Meta.rb'
require_relative 'HotReloader.rb'

module Util
  # Row wrapper allowing indifferent access (:key or 'key')
  class IndifferentRow < Hash
    def initialize(hash = {})
      super()
      hash.each { |k, v| self[k.to_s] = v }
    end

    def [](key)
      super(key.to_s)
    end

    def []=(key, val)
      super(key.to_s, val)
    end

    def key?(key)
      super(key.to_s)
    end
  end

  # Cursor class matching Mongo's cursor API for backwards compatibility with plugins
  class SQLiteCursor
    include Enumerable

    def initialize(rows = [])
      @rows = rows.map { |r| IndifferentRow.new(r) }
      @limit = nil
      @skip = 0
    end

    def limit(n)
      @limit = n.to_i if n && n.to_i > 0
      self
    end

    def skip(n)
      @skip = n.to_i if n && n.to_i >= 0
      self
    end

    def sort(sort_spec)
      # sort_spec can be {"time" => -1} or {:time => 1}
      key, dir = sort_spec.first
      k_str = key.to_s
      @rows.sort! do |a, b|
        val_a = a[k_str] || 0
        val_b = b[k_str] || 0
        cmp = val_a <=> val_b
        cmp.nil? ? 0 : (dir == -1 ? -cmp : cmp)
      end
      self
    end

    def results
      res = @rows
      res = res.drop(@skip) if @skip > 0
      res = res.take(@limit) if @limit
      res
    end

    def each(&block)
      results.each(&block)
    end

    def to_a
      results
    end

    def count
      results.length
    end

    def empty?
      results.empty?
    end

    def [](idx)
      results[idx]
    end

    def shift
      results.shift
    end

    def first
      results.first
    end
  end

  # Emulates Mongo collection operations on an SQLite table
  class SQLiteCollection
    attr_reader :table_name

    def initialize(db, table_name)
      @db = db
      @table_name = table_name.to_s
    end

    def find(filter = {})
      filter = {} if filter.nil?
      sql = "SELECT * FROM #{@table_name}"
      where_clauses = []
      params = []
      in_memory_filters = []

      filter.each do |key, val|
        k_str = key.to_s
        if val.is_a?(Regexp)
          in_memory_filters << [k_str, val]
        elsif val.nil?
          where_clauses << "#{k_str} IS NULL"
        else
          # Handle boolean or primitive values
          val = (val == true ? 1 : 0) if val.is_a?(TrueClass) || val.is_a?(FalseClass)
          where_clauses << "#{k_str} = ?"
          params << val
        end
      end

      sql += " WHERE " + where_clauses.join(" AND ") unless where_clauses.empty?

      begin
        rows = @db.execute(sql, params)
      rescue => e
        puts "[SQLiteCollection:#{@table_name}] Query error on '#{sql}': #{e}"
        rows = []
      end

      # Unpack special JSON columns (e.g. markov tails)
      if @table_name == 'markov_ngrams'
        rows.each do |r|
          if r['tails'].is_a?(String)
            begin
              r['tails'] = JSON.parse(r['tails'])
            rescue
              r['tails'] = []
            end
          end
        end
      end

      unless in_memory_filters.empty?
        rows = rows.select do |row|
          in_memory_filters.all? do |k_str, rxp|
            row[k_str] && row[k_str].to_s.match?(rxp)
          end
        end
      end

      SQLiteCursor.new(rows)
    end

    def insert_one(doc)
      insert(doc)
    end

    def insert(doc)
      doc = doc.transform_keys(&:to_s)
      # Special handling for markov tails if array
      if @table_name == 'markov_ngrams' && doc['tails'].is_a?(Array)
        doc['tails'] = JSON.generate(doc['tails'])
      end

      # Translate boolean values
      doc.each do |k, v|
        doc[k] = 1 if v == true
        doc[k] = 0 if v == false
      end

      # Filter out keys that don't match table columns if table has schema
      cols = doc.keys
      placeholders = (['?'] * cols.length).join(', ')
      sql = "INSERT OR REPLACE INTO #{@table_name} (#{cols.join(', ')}) VALUES (#{placeholders})"
      begin
        @db.execute(sql, doc.values)
        true
      rescue => e
        puts "[SQLiteCollection:#{@table_name}] Insert error: #{e}"
        false
      end
    end

    def update_one(filter, update, options = {})
      filter = filter.transform_keys(&:to_s)
      upsert = options[:upsert] || options['upsert']

      push_op = update['$push'] || update[:'$push'] || update[:push] || update['push']

      # Markovian special upsert case with $push
      if @table_name == 'markov_ngrams' && push_op
        head = filter['head']
        tails_val = push_op[:tails] || push_op['tails'] || push_op
        if tails_val.is_a?(Hash)
          new_tails = tails_val[:'$each'] || tails_val['$each'] || tails_val[:$each] || tails_val[:each] || tails_val['each'] || []
        else
          new_tails = tails_val
        end
        new_tails = [new_tails] unless new_tails.is_a?(Array)
        new_tails = new_tails.compact

        existing = @db.get_first_row("SELECT tails FROM markov_ngrams WHERE head = ?", head)
        if existing
          tails = JSON.parse(existing['tails'] || '[]') rescue []
          tails.concat(new_tails)
          @db.execute("UPDATE markov_ngrams SET tails = ? WHERE head = ?", [JSON.generate(tails), head])
        else
          @db.execute("INSERT INTO markov_ngrams (head, tails) VALUES (?, ?)", [head, JSON.generate(new_tails)])
        end
        return true
      end

      # General $set updates
      set_fields = update['$set'] || update[:'$set'] || update[:set] || update
      set_fields = set_fields.transform_keys(&:to_s)

      set_clauses = set_fields.keys.map { |k| "#{k} = ?" }.join(', ')
      where_clauses = filter.keys.map { |k| "#{k} = ?" }.join(' AND ')
      params = set_fields.values + filter.values

      sql = "UPDATE #{@table_name} SET #{set_clauses} WHERE #{where_clauses}"
      res = @db.execute(sql, params)
      if @db.changes == 0 && upsert
        insert(filter.merge(set_fields))
      end
      true
    end

    def delete_one(filter = {})
      delete_many(filter, limit_one: true)
    end

    def delete_many(filter = {}, limit_one: false)
      filter = filter.transform_keys(&:to_s)
      if filter.empty?
        @db.execute("DELETE FROM #{@table_name}")
      else
        where_clauses = []
        params = []
        filter.each do |k, v|
          if v.is_a?(Regexp)
            # Find matching ids first
            matched = find(filter).to_a
            return 0 if matched.empty?
            matched = [matched.first] if limit_one
            ids = matched.map { |r| r['id'] }.compact
            return 0 if ids.empty?
            placeholders = (['?'] * ids.length).join(', ')
            @db.execute("DELETE FROM #{@table_name} WHERE id IN (#{placeholders})", ids)
            return @db.changes
          elsif v.nil?
            where_clauses << "#{k} IS NULL"
          else
            where_clauses << "#{k} = ?"
            params << v
          end
        end

        if limit_one
          sql = "DELETE FROM #{@table_name} WHERE rowid IN (SELECT rowid FROM #{@table_name} WHERE #{where_clauses.join(' AND ')} LIMIT 1)"
        else
          sql = "DELETE FROM #{@table_name} WHERE #{where_clauses.join(' AND ')}"
        end
        @db.execute(sql, params)
      end
      @db.changes
    end

    def count
      row = @db.get_first_row("SELECT COUNT(*) AS cnt FROM #{@table_name}")
      row ? row['cnt'].to_i : 0
    end
  end

  class Util
    attr_reader :db

    def self.pb
      return @pb if defined?(@pb) && @pb
      key = ENV['PASTEBIN_API_KEY'].to_s.strip
      if key.empty?
        # .env is normally loaded into ENV by CloudInference; read it
        # directly so this works regardless of load order.
        env_file = File.expand_path('../.env', __dir__)
        if File.exist?(env_file)
          File.foreach(env_file) do |line|
            k, v = line.strip.split('=', 2)
            if k == 'PASTEBIN_API_KEY' && v
              key = v.strip.gsub(/\A["']|["']\z/, '')
              break
            end
          end
        end
      end
      @pb = key.empty? ? nil : (Pastebinrb::Pastebin.new(key) rescue nil)
    end

    def self.instance
      @@instance ||= new
    end

    def initialize
      @@excuses = []
      @@success = []
      @db_path = File.expand_path("../etc/extendobot.sqlite3", __dir__)
      @collections = {}
      @db = SQLite3::Database.new(@db_path, results_as_hash: true)
      @db.busy_timeout = 10000
      @db.execute("PRAGMA journal_mode = WAL") rescue nil
      @db.execute("PRAGMA synchronous = NORMAL") rescue nil
      init_schema
      rebuildExcuses
      rebuildSuccess
    end

    def init_schema
      @db.execute_batch <<-SQL
        CREATE TABLE IF NOT EXISTS servers (
          name TEXT PRIMARY KEY,
          host TEXT NOT NULL,
          port INTEGER DEFAULT 6667,
          ssl INTEGER DEFAULT 0,
          autoconnect INTEGER DEFAULT 1
        );

        CREATE TABLE IF NOT EXISTS channels (
          server TEXT NOT NULL,
          channel TEXT NOT NULL,
          autojoin INTEGER DEFAULT 1,
          PRIMARY KEY (server, channel)
        );

        CREATE TABLE IF NOT EXISTS config (
          server TEXT NOT NULL,
          key TEXT NOT NULL,
          val TEXT NOT NULL,
          PRIMARY KEY (server, key)
        );

        CREATE TABLE IF NOT EXISTS acl (
          server TEXT NOT NULL,
          user TEXT NOT NULL,
          level TEXT NOT NULL,
          PRIMARY KEY (server, user)
        );

        CREATE TABLE IF NOT EXISTS votes (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          server TEXT NOT NULL,
          user TEXT NOT NULL,
          voter TEXT NOT NULL,
          value INTEGER NOT NULL,
          created_at INTEGER
        );

        CREATE TABLE IF NOT EXISTS urls (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          server TEXT NOT NULL,
          channel TEXT NOT NULL,
          user TEXT,
          url TEXT NOT NULL,
          time INTEGER
        );

        CREATE TABLE IF NOT EXISTS logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          server TEXT NOT NULL,
          channel TEXT NOT NULL,
          user TEXT NOT NULL,
          text TEXT NOT NULL,
          time INTEGER
        );

        CREATE TABLE IF NOT EXISTS reminders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          server TEXT NOT NULL,
          channel TEXT,
          user TEXT NOT NULL,
          timestamp INTEGER NOT NULL,
          content TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS markov_ngrams (
          head TEXT PRIMARY KEY,
          tails TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS excuses (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          string TEXT UNIQUE NOT NULL
        );

        CREATE TABLE IF NOT EXISTS success (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          string TEXT UNIQUE NOT NULL
        );

        CREATE TABLE IF NOT EXISTS ai_usage_ledger (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          timestamp INTEGER NOT NULL,
          server TEXT NOT NULL,
          channel TEXT NOT NULL,
          user TEXT NOT NULL,
          provider TEXT NOT NULL,
          model TEXT NOT NULL,
          prompt_tokens INTEGER DEFAULT 0,
          completion_tokens INTEGER DEFAULT 0,
          total_tokens INTEGER DEFAULT 0,
          cost REAL DEFAULT 0.0,
          status TEXT DEFAULT 'success'
        );

        CREATE TABLE IF NOT EXISTS ai_quotas (
          provider TEXT PRIMARY KEY,
          daily_tokens INTEGER DEFAULT 0,
          daily_requests INTEGER DEFAULT 0,
          monthly_tokens INTEGER DEFAULT 0,
          paused INTEGER DEFAULT 0,
          cooldown_until INTEGER DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS ai_sessions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          server TEXT NOT NULL,
          target TEXT NOT NULL,
          name TEXT NOT NULL,
          messages_json TEXT NOT NULL DEFAULT '[]',
          summary TEXT,
          summarized_count INTEGER DEFAULT 0,
          provider TEXT,
          model TEXT,
          system_prompt TEXT,
          thinking_mode TEXT,
          created_by TEXT,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          UNIQUE(server, target, name)
        );

        CREATE TABLE IF NOT EXISTS ai_user_session_map (
          server TEXT NOT NULL,
          target TEXT NOT NULL,
          nick TEXT NOT NULL,
          session_name TEXT NOT NULL,
          PRIMARY KEY(server, target, nick)
        );

        CREATE TABLE IF NOT EXISTS arith_lex (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          scope TEXT NOT NULL,
          kind TEXT NOT NULL,
          prev TEXT,
          next TEXT,
          count INTEGER DEFAULT 0,
          messages INTEGER DEFAULT 0,
          updated_at INTEGER
        );

        CREATE INDEX IF NOT EXISTS idx_ai_usage_provider_time ON ai_usage_ledger(provider, timestamp);
        CREATE INDEX IF NOT EXISTS idx_ai_usage_user ON ai_usage_ledger(user);
        CREATE INDEX IF NOT EXISTS idx_ai_sessions_lookup ON ai_sessions(server, target, name);
        CREATE INDEX IF NOT EXISTS idx_arith_lex_lookup ON arith_lex(scope, kind, prev, next);
      SQL

      # Seed default excuses if empty
      exc_cnt = @db.get_first_row("SELECT COUNT(*) AS cnt FROM excuses")['cnt']
      if exc_cnt.to_i == 0
        default_excuses = [
          "brain went AFK",
          "something broke in the matrix",
          "cosmic ray flipped a bit",
          "segmentation fault (core dumped)",
          "keyboard not found, press F1 to continue",
          "insufficient mana",
          "error 418: I'm a teapot",
          "system took an arrow to the knee",
          "cat walked across the server rack",
          "out of coffee, halting all operations"
        ]
        default_excuses.each do |e|
          @db.execute("INSERT OR IGNORE INTO excuses (string) VALUES (?)", e)
        end
      end

      # Seed default success phrases if empty
      succ_cnt = @db.get_first_row("SELECT COUNT(*) AS cnt FROM success")['cnt']
      if succ_cnt.to_i == 0
        default_success = [
          "mission accomplished!",
          "easy peasy lemon squeezy",
          "done and dusted",
          "boom, shakalaka!",
          "smooth like butter",
          "flawless victory",
          "hacker mode engaged successfully"
        ]
        default_success.each do |s|
          @db.execute("INSERT OR IGNORE INTO success (string) VALUES (?)", s)
        end
      end
    end

    # Translates old Mongo collection requests (e.g. ("acl","users")) to SQLite tables
    def getCollection(dbn, col)
      table = col.to_s
      table = 'acl' if dbn.to_s == 'acl' && col.to_s == 'users'
      table = 'markov_ngrams' if col.to_s == 'ngrams'
      @collections[table] ||= SQLiteCollection.new(@db, table)
    end

    ERR_CODES = %w[ENOENT ECONNREFUSED EAGAIN EPIPE EACCES ETIMEDOUT ENOMEM EINVAL EPERM EIO EBADF EBUSY].freeze

    def getExcuse(ctx = nil)
      rebuildExcuses if @@excuses.empty?
      raw = @@excuses.sample || "an unknown cosmic mystery occurred"
      expand_flavor_vars(raw, ctx)
    end

    def getSuccess(ctx = nil)
      rebuildSuccess if @@success.empty?
      raw = @@success.sample || "operation succeeded!"
      expand_flavor_vars(raw, ctx)
    end

    # Expands dynamic template variables in excuse/success strings.
    # Supported: {nick}/{user}, {channel}/{chan}, {bot}, {server}, {someone}/{randuser},
    # {time}, {date}, {day}, {rand}, {pct}, {hex}, {err}, {cmd}
    def expand_flavor_vars(text, ctx = nil)
      str = text.to_s
      return str unless str.include?('{')

      now = Time.now
      nick = nil
      chan = nil
      bot_nick = '[0]'
      server = 'irc'
      someone = nil
      cmd = nil

      if ctx.is_a?(Hash)
        nick = ctx[:nick] || ctx['nick'] || ctx[:user] || ctx['user']
        chan = ctx[:channel] || ctx['channel'] || ctx[:chan] || ctx['chan']
        bot_nick = ctx[:bot] || ctx['bot'] || bot_nick
        server = ctx[:server] || ctx['server'] || server
        someone = ctx[:someone] || ctx['someone']
        cmd = ctx[:cmd] || ctx['cmd']
      elsif ctx
        nick = ctx.user.nick rescue nil
        chan = (ctx.channel ? ctx.channel.name : 'pm') rescue nil
        bot_nick = (ctx.bot.nick rescue bot_nick) || bot_nick
        server = (ctx.bot.config.server rescue server) || server
        cmd = (ctx.message.to_s.split(/\s+/).first rescue nil)
        begin
          if ctx.channel && ctx.channel.users
            pool = ctx.channel.users.keys.map(&:nick).reject { |n| n == bot_nick }
            someone = pool.sample
          end
        rescue => _e
          someone = nil
        end
      end

      vars = {
        'nick' => (nick || 'you').to_s,
        'user' => (nick || 'you').to_s,
        'channel' => (chan || 'here').to_s,
        'chan' => (chan || 'here').to_s,
        'bot' => bot_nick.to_s,
        'server' => server.to_s,
        'someone' => (someone || nick || 'somebody').to_s,
        'randuser' => (someone || nick || 'somebody').to_s,
        'time' => now.strftime('%H:%M'),
        'date' => now.strftime('%Y-%m-%d'),
        'day' => now.strftime('%A').downcase,
        'cmd' => (cmd || ':command').to_s
      }

      str.gsub(/\{([a-zA-Z0-9_]+)\}/) do |match|
        key = Regexp.last_match(1).downcase
        case key
        when 'rand' then rand(1..100).to_s
        when 'pct'  then "#{rand(0..100)}%"
        when 'hex'  then format('0x%08x', rand(0..0xffffffff))
        when 'err'  then ERR_CODES.sample
        else
          vars.key?(key) ? vars[key] : match
        end
      end
    end

    def addExcuse(exc)
      res = @db.execute("INSERT OR IGNORE INTO excuses (string) VALUES (?)", exc)
      rebuildExcuses
      1
    rescue => e
      0
    end

    def addSuccess(suc)
      res = @db.execute("INSERT OR IGNORE INTO success (string) VALUES (?)", suc)
      rebuildSuccess
      1
    rescue => e
      0
    end

    def rebuildSuccess
      @@success = @db.execute("SELECT string FROM success").map { |r| r['string'] }
    end

    def rebuildExcuses
      @@excuses = @db.execute("SELECT string FROM excuses").map { |r| r['string'] }
    end

    def addautojoin(server, chan)
      server = hton(server) unless server.is_a?(String)
      @db.execute("INSERT OR REPLACE INTO channels (server, channel, autojoin) VALUES (?, ?, 1)", [server, chan])
    end

    def getServers
      @db.execute("SELECT * FROM servers")
    end

    def hton(host)
      if !host.is_a?(String)
        host = "#{host.config.server}:#{host.config.port}"
      end
      # Match by host or name directly
      row = @db.get_first_row("SELECT name FROM servers WHERE host = ? OR host LIKE ? OR name = ? LIMIT 1", [host, "#{host}:%", host])
      row ? row['name'] : host
    end

    def MainLoop
      Thread.list.reject { |t| t == Thread.current }.each(&:join)
    end
  end

  class BotFamily
    @@family ||= {}
    @@workers ||= {}

    def self.instance
      @@instance ||= new
    end

    def initialize
      @@family ||= {}
      @@workers ||= {}
    end

    def get(name)
      @@family[name]
    end

    def all
      @@family.values
    end

    def names
      @@family.keys
    end

    def self.add(opts)
      instance.add(opts)
    end

    def add(opts)
      host = opts['host']
      name = opts['name']
      @@family[name] = Bot.new(opts)
    end

    def spawn(opts)
      add(opts)
      start(opts['name'])
    end

    def start(name)
      @@workers[name] ||= Thread.new(@@family[name]) do |bot|
        bot.start
      end
    end

    def startAll
      @@family.each_key { |name| start(name) }
    end

    def stop(name)
      @@workers[name]&.kill
      @@workers[name] = nil
      @@family[name]&.stop
    end

    def stopAll
      @@workers.each_key { |name| stop(name) }
    end
  end

  class Bot
    attr_accessor :bot

    def initialize(opts)
      host = opts['host']
      serv_name = opts['name']

      @bot = Cinch::Bot.new do
        configure do |c|
          hostname, port = host.split(/:/)
          port = port ? port.to_i : (opts['port'] ? opts['port'].to_i : 6667)
          use_ssl = opts['ssl'].to_i == 1 || port == 6697

          c.server   = hostname
          c.port     = port
          c.ssl.use  = use_ssl

          puts "[Bot:#{serv_name}] Connecting to #{hostname}:#{port} (SSL: #{c.ssl.use})"

          util = Util.instance
          conf = util.getCollection("extendobot", "config")
          name = serv_name || util.hton(host)

          c.server_queue_size = 4096
          c.messages_per_second = 4

          nick_row = conf.find({ 'key' => 'nick', 'server' => name }).first
          nickname = nick_row ? nick_row['val'] : '[0]'
          c.user = "[0]"
          c.nick = nickname
          c.realname = "[0] (SQLite edition)"

          pass_row = conf.find({ 'key' => 'pass', 'server' => name }).first
          pass_row ||= conf.find({ 'key' => 'pass', 'server' => serv_name }).first
          passwd = pass_row ? pass_row['val'] : nil

          if passwd
            c.sasl.username = c.nick
            c.sasl.password = passwd
          end

          chans = util.getCollection("chans", "channels")
          cList = chans.find({ 'autojoin' => 1, 'server' => name }).map { |x| x['channel'] }
          c.channels = cList

          pList = []
          plugins_dir = File.expand_path("../plugins", __dir__)
          Pathname.glob("#{plugins_dir}/*.rb").each do |plugin_path|
            base = File.basename(plugin_path, '.rb')
            begin
              load plugin_path
              if Object.const_defined?(base)
                pList.push(Object.const_get(base))
                puts "[Bot:#{serv_name}] Loaded plugin: #{base}"
              end
            rescue => e
              puts "[Bot:#{serv_name}] Failed to load plugin #{base}: #{e}"
            end
          end
          c.plugins.plugins = pList

          on :"477" do |m|
            puts "[Bot:#{serv_name}] Received 477 (need auth). Sending NickServ IDENTIFY and retrying..."
            p_row = conf.find({ 'key' => 'pass', 'server' => name }).first
            p_row ||= conf.find({ 'key' => 'pass', 'server' => serv_name }).first
            if p_row && p_row['val']
              m.bot.User("NickServ").send("IDENTIFY #{p_row['val']}")
            end
            Timer(3, shots: 4) { m.bot.join(m.channel) }
          end

          on :connect do |m|
            m.bot.set_mode("+B") rescue nil

            # Automatically identify with NickServ upon connection
            p_row = conf.find({ 'key' => 'pass', 'server' => name }).first
            p_row ||= conf.find({ 'key' => 'pass', 'server' => serv_name }).first
            if p_row && p_row['val']
              puts "[Bot:#{serv_name}] Identifying with NickServ upon connection..."
              m.bot.User("NickServ").send("IDENTIFY #{p_row['val']}")
            end
          end

          on :notice do |m|
            if m.user && m.user.nick.casecmp("nickserv").zero?
              if m.message =~ /identify/i && m.message =~ /password|registered/i
                p_row = conf.find({ 'key' => 'pass', 'server' => name }).first
                p_row ||= conf.find({ 'key' => 'pass', 'server' => serv_name }).first
                if p_row && p_row['val']
                  puts "[Bot:#{serv_name}] Received NickServ prompt -> sending IDENTIFY..."
                  m.bot.User("NickServ").send("IDENTIFY #{p_row['val']}")
                end
              end
            end
          end
        end
      end
    end

    def start
      @bot.start
    end

    def stop
      @bot.stop
    end

    def reload_plugins
      puts "[Bot] Hot-reloading plugins on #{@bot.config.server}..."
      # Unregister existing plugin instances
      @bot.plugins.to_a.each do |p|
        @bot.plugins.unregister_plugin(p) rescue nil
      end

      new_plugins = []
      plugins_dir = File.expand_path("../plugins", __dir__)
      Pathname.glob("#{plugins_dir}/*.rb").each do |plugin_path|
        base = File.basename(plugin_path, '.rb')
        begin
          if Object.const_defined?(base)
            old_klass = Object.const_get(base)
            old_klass.matchers.clear if old_klass.respond_to?(:matchers)
            old_klass.listeners.clear if old_klass.respond_to?(:listeners)
          end
          load plugin_path
          if Object.const_defined?(base)
            new_plugins << Object.const_get(base)
          end
        rescue => e
          puts "[Bot] Error loading #{base}: #{e}"
        end
      end

      new_plugins.each do |klass|
        @bot.plugins.register_plugin(klass) rescue nil
      end
      puts "[Bot] Finished hot-reloading #{new_plugins.length} plugins on #{@bot.config.server}."
    end
  end

  module PasteMaker
    def paste(post, title = nil, language = nil)
      title ||= ""
      content = title.empty? ? post : "#{title}\n\n#{post}"

      # 1. Try dpaste.org (fast, reliable HTTPS)
      begin
        uri = URI.parse('https://dpaste.org/api/')
        res = Net::HTTP.post_form(uri, 'content' => content, 'title' => title, 'expiry_days' => '7')
        if res.is_a?(Net::HTTPSuccess)
          url = res.body.strip.tr('"', '')
          return url if url.start_with?("http")
        end
      rescue => e
        puts "[PasteMaker] dpaste failed: #{e}"
      end

      # 2. Try ix.io fallback
      begin
        uri = URI.parse('http://ix.io')
        res = Net::HTTP.post_form(uri, 'f:1' => content)
        if res.is_a?(Net::HTTPSuccess)
          url = res.body.strip
          return url if url.start_with?("http")
        end
      rescue => e
        puts "[PasteMaker] ix.io failed: #{e}"
      end

      nil
    end
  end

  module ThrottleManager
    DEFAULTS = {
      group_size: 4,
      line_delay: 0.35,
      group_delay: 1.2,
      enabled: true
    }.freeze

    def self.get(server, target = 'default')
      target = target.to_s.downcase.strip
      conf = Util.instance.getCollection("extendobot", "config")

      fetch_val = ->(key, fallback) {
        row = conf.find({ 'server' => server, 'key' => "throttle_#{target}_#{key}" }).first
        row ||= conf.find({ 'server' => server, 'key' => "throttle_default_#{key}" }).first unless target == 'default'
        row ? row['val'] : fallback
      }

      en_val = fetch_val.call('enabled', nil)
      enabled = en_val.nil? ? DEFAULTS[:enabled] : (en_val.to_s != '0' && en_val.to_s.downcase != 'false')

      {
        target: target,
        enabled: enabled,
        group_size: [fetch_val.call('group_size', DEFAULTS[:group_size]).to_i, 1].max,
        line_delay: [fetch_val.call('line_delay', DEFAULTS[:line_delay]).to_f, 0.0].max,
        group_delay: [fetch_val.call('group_delay', DEFAULTS[:group_delay]).to_f, 0.0].max
      }
    end

    def self.set(server, target, key, val)
      target = target.to_s.downcase.strip
      key = key.to_s.downcase.strip
      conf = Util.instance.getCollection("extendobot", "config")

      config_key = "throttle_#{target}_#{key}"
      conf.update_one(
        { 'server' => server, 'key' => config_key },
        { 'val' => val.to_s },
        upsert: true
      )
    end
  end

  module PluginHelper
    @@commands ||= {}

    def commands
      @@commands.keys
    end

    # Flood-safe throttled line streamer for ANSI art and multi-line banners
    def send_throttled_lines(m, lines, command_tag = 'default', header: nil, group_size: nil, line_delay: nil, group_delay: nil)
      return if lines.nil? || lines.empty?

      # Send header first if present
      m.reply header if header && !header.empty?

      clean_lines = lines.is_a?(String) ? lines.split(/\r?\n/) : lines.map(&:to_s)
      clean_lines = clean_lines.map(&:chomp).reject { |l| l.strip.empty? }
      return if clean_lines.empty?

      server = (Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}") rescue 'default')
      cfg = ThrottleManager.get(server, command_tag)

      # If throttling is disabled for this command, send immediately
      unless cfg[:enabled]
        clean_lines.each { |line| m.reply line }
        return
      end

      g_size = group_size || cfg[:group_size]
      l_delay = line_delay || cfg[:line_delay]
      g_delay = group_delay || cfg[:group_delay]

      # If output is short (<= g_size), send immediately
      if clean_lines.length <= g_size
        clean_lines.each { |line| m.reply line }
        return
      end

      # For longer outputs, engage group throttling in a background thread
      # so the bot event loop is not blocked
      Thread.new do
        clean_lines.each_slice(g_size).with_index do |slice, group_idx|
          sleep g_delay if group_idx > 0 && g_delay > 0

          slice.each_with_index do |line, line_idx|
            sleep l_delay if line_idx > 0 && l_delay > 0
            m.reply line
          end
        end
      end
    end
  end

  module ACLHelper
    def get_acl(m, user)
      users = Util.instance.getCollection("acl", "users")
      name = Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
      res = users.find({ 'user' => user, 'server' => name }).first
      res ? res['level'] : 0
    end

    def set_acl(m, user, level)
      users = Util.instance.getCollection("acl", "users")
      name = Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
      response = "#{m.user.nick}: "
      existing = users.find({ 'user' => user, 'server' => name }).first
      if existing
        if users.update_one({ 'user' => user, 'server' => name }, { 'level' => level.to_s })
          response << "#{user} modified with level #{level}"
        else
          response << "#{user} couldn't be modified"
        end
      else
        response << "#{user} not in database"
      end
      m.reply(response)
    end

    def add_acl(m, user, level)
      users = Util.instance.getCollection("acl", "users")
      name = Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
      response = "#{m.user.nick}: "
      existing = users.find({ 'user' => user, 'server' => name }).first
      if existing
        response << "#{user} already in database"
      else
        if users.insert({ 'user' => user, 'server' => name, 'level' => level.to_s })
          response << "#{user} added with level #{level}"
        else
          response << "#{user} could not be added"
        end
      end
      m.reply(response)
    end

    def rm_acl(m, user)
      users = Util.instance.getCollection("acl", "users")
      name = Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
      response = "#{m.user.nick}: "
      existing = users.find({ 'user' => user, 'server' => name }).first
      if existing
        if users.delete_one({ 'user' => user, 'server' => name }) > 0
          response << "#{user} removed"
        else
          response << "#{user} could not be removed"
        end
      else
        response << "#{user} not in database"
      end
      m.reply(response)
    end

    def list_acl(m)
      users = Util.instance.getCollection("acl", "users")
      name = Util.instance.hton("#{m.bot.config.server}:#{m.bot.config.port}")
      entries = users.find({ 'server' => name }).to_a
      if entries.empty?
        m.reply("#{m.user.nick}: no ACL entries for #{name}")
      else
        entries.each do |res|
          m.reply("#{res['user']}@#{res['server']}: #{res['level']}")
        end
      end
    end
  end
end

require_relative 'PluginBase.rb'
