# frozen_string_literal: true

require 'cinch'
require_relative '../classes/Util'
require_relative '../classes/PluginBase'
require_relative '../classes/AnsiFilter'

# ArithLex
#
# Arithmetic-coding and interval-slicing text/number converter.
# Turns numbers in [0.0, 1.0)—or non-negative integers like 42 treated as "0.42"—into text
# by stepping through sub-intervals weighted by a live character-bigram/unigram lexicon.
#
# Listens to channel traffic, learns transition probabilities scoped by server:channel
# and server:global, allowing global cross-channel decoding even in private messages.
#
# @author [0] Core Team
class ArithLex < PluginBase
  END_SYM = "<END>" unless const_defined?(:END_SYM)
  SMOOTH_ALPHA = Rational(1, 20) unless const_defined?(:SMOOTH_ALPHA)
  # Decode stops after this many symbols, so encode refuses longer input:
  # a longer string could never round-trip, however many digits we print.
  MAX_DECODE_LEN = 64 unless const_defined?(:MAX_DECODE_LEN)
  # Encoded decimals start at the historical 20 digits and grow until the
  # printed number provably lies inside the encoded interval. The cap keeps
  # the reply (and the matching :arith command) inside one IRC line.
  MIN_ENCODE_DIGITS = 20 unless const_defined?(:MIN_ENCODE_DIGITS)
  MAX_ENCODE_DIGITS = 450 unless const_defined?(:MAX_ENCODE_DIGITS)

  # All arith_lex writes go through Util's single shared SQLite connection,
  # and record_sequence runs on async handler threads. Two threads entering
  # db_raw.transaction at once on one connection raises "cannot start a
  # transaction within a transaction", so serialize transactions here.
  DB_MUTEX = Mutex.new unless const_defined?(:DB_MUTEX)

  # Standard commands (scoped to channel, with automatic global fallback)
  cmd "arith <num>", desc: ":arith <num> - decode a float in [0, 1) or integer like 42 ('0.42') via live lexicon (channel/global)", method: :decode_cmd
  subcmd "arith", "encode <text>", desc: ":arith.encode <text> - map short text into a [0, 1) number via current intervals", method: :encode_cmd
  subcmd "arith", "stats", desc: ":arith.stats - show lexicon size and observed message count for this scope and global", method: :stats_cmd
  cmd(/arith\.backtrain(?:\s+(\d+))?$/, name: "arith.backtrain", desc: ":arith.backtrain [limit] - (Mod) train lexicon on historical channel logs with ANSI filtering", acl: 50, method: :backtrain_cmd)
  subcmd "arith", "clear", desc: ":arith.clear - (Mod) reset lexicon counts for this channel/server", acl: 50, method: :clear_cmd

  # Global commands (explicitly target server-wide global lexicon)
  cmd "arith.global <num>", desc: ":arith.global <num> - decode float/int via global lexicon", method: :decode_global_cmd
  subcmd "arith.global", "encode <text>", desc: ":arith.global.encode <text> - map short text into number via global intervals", method: :encode_global_cmd
  subcmd "arith.global", "stats", desc: ":arith.global.stats - show global lexicon size and transition count", method: :stats_global_cmd
  cmd(/arith\.global\.backtrain(?:\s+(\d+))?$/, name: "arith.global.backtrain", desc: ":arith.global.backtrain [limit] - (Mod) train global lexicon across all channel logs", acl: 50, method: :backtrain_global_cmd)
  subcmd "arith.global", "clear", desc: ":arith.global.clear - (Mod) reset global lexicon counts", acl: 50, method: :clear_global_cmd

  listen_to :channel, method: :on_channel_message

  def initialize(*args)
    super
    init_db!
  end

  def on_channel_message(m)
    return if m.message.nil?
    msg = m.message.strip
    return if msg.empty? || msg.start_with?(":", "!", ";")
    return if msg.start_with?("[ansi art:", "\x0314")
    return if AnsiFilter.single_line_art?(msg)

    clean = AnsiFilter.strip_irc(msg)
    tokens = normalize_tokens(clean)
    return if tokens.empty?

    # Train both local channel scope and server-wide global scope
    scopes = [lex_scope(m), global_scope(m)].uniq

    async(m) do
      record_sequence(scopes, tokens)
    end
  end

  def decode_cmd(m, num_str, force_global: false)
    x = parse_unit_number(num_str)
    unless x
      m.reply("#{m.user.nick}: give a number in [0.0, 1.0), fraction like 3/7, or non-negative integer like 42")
      return
    end

    async(m) do
      scope = lex_scope(m, force_global: force_global)
      model = load_model(scope)

      # Seamless fallback to global model if local channel model is empty
      if model[:vocab].length <= 1 && scope != global_scope(m)
        g_model = load_model(global_scope(m))
        if g_model[:vocab].length > 1
          model = g_model
          scope = global_scope(m)
        end
      end

      if model[:vocab].length <= 1
        m.reply("#{m.user.nick}: lexicon is empty for #{scope} (need observed channel traffic or :arith.backtrain first)")
        next
      end

      text = decode_from_model(model, x, max_len: MAX_DECODE_LEN)
      scope_label = scope.end_with?(":global") ? " [global]" : ""
      dec_str = display_unit_number(num_str, x)
      m.reply("#{m.user.nick}: #{text.inspect}#{scope_label} (x=#{dec_str})")
    end
  end

  def decode_global_cmd(m, num_str)
    decode_cmd(m, num_str, force_global: true)
  end

  def encode_cmd(m, text, force_global: false)
    tokens = normalize_tokens(text)
    if tokens.empty?
      m.reply("#{m.user.nick}: nothing alphanumeric/space to encode")
      return
    end
    if tokens.length > MAX_DECODE_LEN
      m.reply("#{m.user.nick}: cannot encode: #{tokens.length} chars is over the #{MAX_DECODE_LEN}-char decode limit; it could never round-trip")
      return
    end

    async(m) do
      scope = lex_scope(m, force_global: force_global)
      model = load_model(scope)

      # Fallback to global if local is empty
      if model[:vocab].length <= 1 && scope != global_scope(m)
        g_model = load_model(global_scope(m))
        if g_model[:vocab].length > 1
          model = g_model
          scope = global_scope(m)
        end
      end

      if model[:vocab].length <= 1
        m.reply("#{m.user.nick}: lexicon is empty for #{scope} (need observed channel traffic or :arith.backtrain first)")
        next
      end

      begin
        scope_label = scope.end_with?(":global") ? " [global]" : ""
        dec_str = encode_decimal_str(model, tokens)
        m.reply("#{m.user.nick}: #{dec_str}#{scope_label}")
      rescue ArgumentError => e
        m.reply("#{m.user.nick}: cannot encode: #{e.message}")
      end
    end
  end

  def encode_global_cmd(m, text)
    encode_cmd(m, text, force_global: true)
  end

  def stats_cmd(m, force_global: false)
    scope = lex_scope(m, force_global: force_global)
    docs = db("arith_lex").find({ "scope" => scope }).to_a
    msg_doc = docs.find { |d| d["kind"] == "meta" }
    n_msgs = msg_doc ? msg_doc["messages"].to_i : 0
    n_edges = docs.count { |d| d["kind"] == "edge" }

    # If in channel and local != global, also display global stats for context
    extra = ""
    g_scope = global_scope(m)
    if scope != g_scope
      g_docs = db("arith_lex").find({ "scope" => g_scope }).to_a
      g_msg = g_docs.find { |d| d["kind"] == "meta" }
      g_msgs = g_msg ? g_msg["messages"].to_i : 0
      g_edges = g_docs.count { |d| d["kind"] == "edge" }
      extra = " | global: messages=#{g_msgs}, transitions=#{g_edges}"
    end

    m.reply("#{m.user.nick}: scope=#{scope} | messages=#{n_msgs} | transitions=#{n_edges}#{extra}")
  end

  def stats_global_cmd(m)
    stats_cmd(m, force_global: true)
  end

  def clear_cmd(m, force_global: false)
    scope = lex_scope(m, force_global: force_global)
    db("arith_lex").delete_many({ "scope" => scope })
    m.reply("#{m.user.nick}: cleared arith lexicon for #{scope}")
  end

  def clear_global_cmd(m)
    clear_cmd(m, force_global: true)
  end

  def backtrain_cmd(m, limit_str = nil, force_global: false)
    limit = limit_str ? limit_str.to_i : nil
    server = server_id(m)
    chan = target_name(m)
    is_pm = m.channel.nil?
    is_global = force_global || is_pm || chan == "global"
    scope = is_global ? global_scope(m) : lex_scope(m)
    target_scopes = is_global ? [global_scope(m)] : [lex_scope(m), global_scope(m)].uniq

    m.reply("#{m.user.nick}: starting backtraining for #{scope} (filtering ANSI/ASCII noise)...")

    async(m) do
      db_raw = Util::Util.instance.instance_variable_get(:@db)
      unless db_raw
        m.reply("#{m.user.nick}: database unavailable")
        next
      end

      # Query historical logs
      query = if is_global
        if limit && limit > 0
          "SELECT id, user, text, time FROM logs WHERE server = ? ORDER BY id DESC LIMIT ?"
        else
          "SELECT id, user, text, time FROM logs WHERE server = ? ORDER BY id ASC"
        end
      else
        if limit && limit > 0
          "SELECT id, user, text, time FROM logs WHERE server = ? AND channel = ? ORDER BY id DESC LIMIT ?"
        else
          "SELECT id, user, text, time FROM logs WHERE server = ? AND channel = ? ORDER BY id ASC"
        end
      end

      params = if is_global
        limit && limit > 0 ? [server, limit] : [server]
      else
        limit && limit > 0 ? [server, chan, limit] : [server, chan]
      end

      rows = db_raw.execute(query, params)
      rows.reverse! if limit && limit > 0

      if rows.empty?
        m.reply("#{m.user.nick}: no historical logs found for #{scope}")
        next
      end

      # 1. Group into bursts (consecutive messages from same user within 3 seconds)
      bursts = []
      current_burst = []

      rows.each do |row|
        if current_burst.empty?
          current_burst << row
        else
          prev = current_burst.last
          time_diff = (row['time'] || 0) - (prev['time'] || 0)
          if row['user'] == prev['user'] && time_diff <= 3
            current_burst << row
          else
            bursts << current_burst
            current_burst = [row]
          end
        end
      end
      bursts << current_burst unless current_burst.empty?

      # 2. Filter bursts and individual messages
      clean_sequences = []
      skipped_art = 0
      skipped_noise = 0

      bursts.each do |burst|
        lines = burst.map { |r| r['text'].to_s }
        is_art, _reason, _conf = AnsiFilter.classify_burst(lines)

        if is_art
          skipped_art += burst.length
          next
        end

        burst.each do |r|
          txt = r['text'].to_s.strip
          if txt.start_with?(':', '!', ';') || txt.start_with?("\x0314")
            skipped_noise += 1
            next
          end
          if txt.start_with?('[ansi art:') || AnsiFilter.single_line_art?(txt)
            skipped_art += 1
            next
          end

          clean = AnsiFilter.strip_irc(txt)
          tokens = normalize_tokens(clean)
          if tokens.empty?
            skipped_noise += 1
            next
          end

          clean_sequences << tokens
        end
      end

      if clean_sequences.empty?
        m.reply("#{m.user.nick}: no clean messages retained after filtering (#{skipped_art} art dropped, #{skipped_noise} noise dropped)")
        next
      end

      # 3. Aggregate all transitions in-memory across the batch
      edge_deltas = Hash.new(0)
      clean_sequences.each do |chars|
        prev = nil
        (chars + [END_SYM]).each do |sym|
          key = prev || "<START>"
          edge_deltas[[key, sym]] += 1
          prev = sym == END_SYM ? nil : sym
        end
      end

      # 4. Atomic batch upsert into SQLite for all target scopes
      now = Time.now.to_i
      retries = 3
      begin
        db_transaction(db_raw) do
          target_scopes.each do |target_scope|
            meta = db_raw.get_first_row("SELECT id, messages FROM arith_lex WHERE scope = ? AND kind = 'meta'", [target_scope])
            if meta
              db_raw.execute("UPDATE arith_lex SET messages = messages + ?, updated_at = ? WHERE id = ?", [clean_sequences.length, now, meta['id']])
            else
              db_raw.execute("INSERT INTO arith_lex (scope, kind, messages, updated_at) VALUES (?, 'meta', ?, ?)", [target_scope, clean_sequences.length, now])
            end

            edge_deltas.each do |(prev_key, next_sym), delta|
              existing = db_raw.get_first_row(
                "SELECT id, count FROM arith_lex WHERE scope = ? AND kind = 'edge' AND prev = ? AND next = ?",
                [target_scope, prev_key, next_sym]
              )
              if existing
                db_raw.execute("UPDATE arith_lex SET count = count + ? WHERE id = ?", [delta, existing['id']])
              else
                db_raw.execute(
                  "INSERT INTO arith_lex (scope, kind, prev, next, count) VALUES (?, 'edge', ?, ?, ?)",
                  [target_scope, prev_key, next_sym, delta]
                )
              end
            end
          end
        end
      rescue SQLite3::BusyException
        retries -= 1
        if retries > 0
          sleep 0.2
          retry
        end
        raise
      end

      target_str = target_scopes.length > 1 ? "#{scope} (+global)" : scope
      m.reply("#{m.user.nick}: backtrained #{clean_sequences.length} clean messages for #{target_str} (#{skipped_art} art dropped, #{skipped_noise} noise dropped) | transitions: #{edge_deltas.size}")
    end
  end

  def backtrain_global_cmd(m, limit_str = nil)
    backtrain_cmd(m, limit_str, force_global: true)
  end

  private

  # Run a transaction on the shared connection under DB_MUTEX (see above).
  def db_transaction(db_raw, &block)
    DB_MUTEX.synchronize { db_raw.transaction(&block) }
  end

  def init_db!
    db_raw = Util::Util.instance.instance_variable_get(:@db)
    return unless db_raw

    db_raw.execute(<<~SQL)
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
      CREATE INDEX IF NOT EXISTS idx_arith_lex_lookup ON arith_lex (scope, kind, prev, next);
    SQL
  rescue => e
    puts "[ArithLex] Database schema init error: #{e.message}"
  end

  def lex_scope(m, force_global: false)
    return global_scope(m) if force_global || m.channel.nil?
    chan = target_name(m) || "global"
    "#{server_id(m)}:#{chan}"
  end

  def global_scope(m)
    "#{server_id(m)}:global"
  end

  def normalize_tokens(str)
    str.downcase.gsub(/[^a-z0-9 ]/, "").squeeze(" ").strip.chars
  end

  def parse_unit_number(raw)
    s = raw.to_s.strip
    return nil if s.empty?

    # Explicit fraction string like "21/50" or "3/7"
    if s.match?(%r{\A\d+/\d+\z})
      r = Rational(s)
      return (r >= 0 && r < 1) ? r : nil
    end

    # Non-negative integer like "42" -> Rational(42, 100) = 0.42
    if s.match?(/\A\d+\z/)
      return Rational(s.to_i, 10**s.length)
    end

    # Decimal like 0.220883... or .42
    if s.match?(/\A(?:\d+\.\d*|\.\d+)\z/)
      r = Rational(s)
      return (r >= 0 && r < 1) ? r : nil
    end

    nil
  rescue ArgumentError, ZeroDivisionError
    nil
  end

  # Echo the number exactly as supplied, at full precision -- never a
  # fixed 10 decimal places, never reduced or re-rounded. The decoder
  # itself always used the full Rational; truncating the echo made it
  # look like the value had been truncated too. Integer shorthand is the
  # one rewrite: 42 means 0.42, so echo that, digits intact.
  def display_unit_number(raw, _x)
    s = raw.to_s.strip
    return "0.#{s}" if s.match?(/\A\d+\z/)
    return "0#{s}" if s.start_with?(".")

    s
  end

  def rational_to_decimal_str(rat, precision = 20)
    return "0.0" if rat.nil? || rat.zero?
    scaled = (rat.numerator * (10**precision)) / rat.denominator
    str = scaled.to_s.rjust(precision, '0')
    res = "0.#{str}".sub(/0+\z/, '')
    res.end_with?(".") ? "#{res}0" : res
  end

  def record_sequence(scopes, chars)
    target_scopes = Array(scopes).uniq
    return if target_scopes.empty?

    # 1. Aggregate transitions in-memory for this message
    edge_counts = Hash.new(0)
    prev = nil
    (chars + [END_SYM]).each do |sym|
      key = prev || "<START>"
      edge_counts[[key, sym]] += 1
      prev = sym == END_SYM ? nil : sym
    end

    db_raw = Util::Util.instance.instance_variable_get(:@db)
    return unless db_raw

    # 2. Persist in a single fast atomic transaction across target scopes
    now = Time.now.to_i
    db_transaction(db_raw) do
      target_scopes.each do |scope|
        meta = db_raw.get_first_row("SELECT id, messages FROM arith_lex WHERE scope = ? AND kind = 'meta'", [scope])
        if meta
          db_raw.execute("UPDATE arith_lex SET messages = messages + 1, updated_at = ? WHERE id = ?", [now, meta['id']])
        else
          db_raw.execute("INSERT INTO arith_lex (scope, kind, messages, updated_at) VALUES (?, 'meta', 1, ?)", [scope, now])
        end

        edge_counts.each do |(prev_key, next_sym), delta|
          existing = db_raw.get_first_row(
            "SELECT id, count FROM arith_lex WHERE scope = ? AND kind = 'edge' AND prev = ? AND next = ?",
            [scope, prev_key, next_sym]
          )
          if existing
            db_raw.execute("UPDATE arith_lex SET count = count + ? WHERE id = ?", [delta, existing['id']])
          else
            db_raw.execute(
              "INSERT INTO arith_lex (scope, kind, prev, next, count) VALUES (?, 'edge', ?, ?, ?)",
              [scope, prev_key, next_sym, delta]
            )
          end
        end
      end
    end
  rescue SQLite3::BusyException
    sleep 0.1
    retry
  rescue => e
    puts "[ArithLex] record_sequence error: #{e.message}"
  end

  def load_model(scope)
    edges = db("arith_lex").find({ "scope" => scope, "kind" => "edge" }).to_a
    by_prev = Hash.new { |h, k| h[k] = {} }
    unigrams = Hash.new(0)
    vocab_set = { END_SYM => true }

    edges.each do |row|
      p = row["prev"]
      n = row["next"]
      c = row["count"].to_i
      by_prev[p][n] = c
      unigrams[n] += c
      vocab_set[n] = true
      vocab_set[p] = true unless p == "<START>"
    end

    unigrams[END_SYM] = [unigrams[END_SYM], 1].max
    {
      by_prev: by_prev,
      unigrams: unigrams,
      vocab: vocab_set.keys.sort
    }
  end

  def step_intervals(model, prev_key, low, high)
    vocab = model[:vocab]
    uni   = model[:unigrams]
    total_uni = [uni.values.sum, 1].max
    counts = model[:by_prev][prev_key] || {}
    total_ctx = counts.values.sum

    weights = vocab.map do |sym|
      ctx_count = counts[sym].to_i
      uni_count = uni[sym].to_i
      ctx_prob = total_ctx > 0 ? Rational(ctx_count, total_ctx) : Rational(0, 1)
      uni_prob = Rational(uni_count, total_uni)
      w = (Rational(1, 1) - SMOOTH_ALPHA) * ctx_prob + SMOOTH_ALPHA * uni_prob
      w = Rational(1, 10_000_000) if w <= 0
      [sym, w]
    end

    sum_w = weights.sum { |_, w| w }
    span  = high - low
    acc   = Rational(0, 1)

    weights.map do |sym, w|
      l = low + (acc / sum_w) * span
      acc += w
      h = low + (acc / sum_w) * span
      [sym, l, h]
    end
  end

  def decode_from_model(model, x, max_len: 64)
    return "" if model[:vocab].length <= 1

    low = Rational(0, 1)
    high = Rational(1, 1)
    prev_key = "<START>"
    out = +""

    max_len.times do
      segs = step_intervals(model, prev_key, low, high)
      chosen = segs.find { |_, l, h| x >= l && x < h } || segs.last
      sym, low, high = chosen
      break if sym == END_SYM

      out << sym
      prev_key = sym

      # Repetition loop guard (catches absorbing deterministic cycles)
      if out.length >= 12 && out.match?(/(.{2,6})\1{2,}\z/)
        out.sub!(/(.{2,6})\1{2,}\z/, '\1')
        break
      end
    end

    out
  end

  def encode_interval(model, tokens)
    low = Rational(0, 1)
    high = Rational(1, 1)
    prev_key = "<START>"

    (tokens + [END_SYM]).each do |sym|
      segs = step_intervals(model, prev_key, low, high)
      match = segs.find { |s, _, _| s == sym }
      raise ArgumentError, "unseen symbol #{sym.inspect}" unless match

      _, low, high = match
      prev_key = sym == END_SYM ? "<START>" : sym
    end

    [low, high]
  end

  def encode_with_model(model, tokens)
    low, high = encode_interval(model, tokens)
    (low + high) / 2
  end

  # Decimal string for the encoded interval, with enough digits that the
  # printed number itself lies inside [low, high). Printing the exact
  # midpoint truncated to a fixed 20 digits was the truncation bug: once
  # the interval is narrower than 1e-20 (any string with a few rare
  # transitions), the truncated value falls outside the interval and
  # decoding drifts. Starting at 20 digits keeps the historical output
  # byte-identical whenever that output was already exact.
  def encode_decimal_str(model, tokens)
    low, high = encode_interval(model, tokens)
    mid = (low + high) / 2
    precision = MIN_ENCODE_DIGITS

    loop do
      scale = 10**precision
      candidate = Rational((mid * scale).floor, scale)
      return rational_to_decimal_str(candidate, precision) if candidate >= low && candidate < high

      precision += 1
      if precision > MAX_ENCODE_DIGITS
        raise ArgumentError, "needs more than #{MAX_ENCODE_DIGITS} decimal digits to encode exactly; try a shorter string"
      end
    end
  end
end
