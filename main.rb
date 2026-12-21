#!/usr/bin/env ruby
# Nostr Relay for Ruby 3.0

# Force immediate stdout/stderr flushing for container logs
$stdout.sync = true
$stderr.sync = true

require 'logger'

# Initialize logger
LOGGER = Logger.new($stdout)
LOGGER.level = Logger::INFO
LOGGER.formatter = proc do |severity, datetime, progname, msg|
  "#{datetime.strftime('%Y-%m-%d %H:%M:%S')} [#{severity}] #{msg}\n"
end

LOGGER.info "Starting Ruby Nostr Relay..."
LOGGER.info "Ruby version: #{RUBY_VERSION}"

# Suppress IO::Buffer warning from async-websocket
$VERBOSE = nil

require 'bundler/setup'

LOGGER.info "Loading dependencies..."

require 'async'
require 'async/queue'
require 'async/websocket/response'
require 'protocol/websocket/connection'
require 'protocol/websocket/framer'
require 'async/http/endpoint'
require 'protocol/http/response'
require 'sequel'
require 'json'
require 'digest'
require 'securerandom'
require 'uri'
require 'schnorr'
require 'mini_mime'

LOGGER.info "Dependencies loaded successfully"

# PostgreSQL Database Setup
LOGGER.info "Initializing database connection..."
begin
  db_url = ENV['DATABASE_URL']
  if db_url && !db_url.empty?
    # Every client runs in a fiber of the same thread, so Sequel's default
    # per-thread pool would hand them all one PostgreSQL connection and let
    # their queries interleave on its socket. Check connections out per fiber,
    # and let a busy fiber wait longer for one than the 5 second default.
    Sequel.extension :fiber_concurrency
    DB = Sequel.connect(db_url, pool_timeout: 30)
    DB.extension :pg_json

    LOGGER.info "Connected to database: custom"

    # Create tags_to_tagvalues function if not exists
    DB.run <<~SQL
      CREATE OR REPLACE FUNCTION tags_to_tagvalues(jsonb) RETURNS text[]
      AS 'SELECT array_agg(t->>1) FROM (SELECT jsonb_array_elements($1) AS t)s WHERE length(t->>0) = 1;'
      LANGUAGE SQL
      IMMUTABLE
      RETURNS NULL ON NULL INPUT;
    SQL

    LOGGER.info "Database function tags_to_tagvalues created/verified"

    # Create event table if not exists
    unless DB.table_exists?(:event)
      LOGGER.info "Creating event table..."
      DB.run <<~SQL
        CREATE TABLE event (
          id text NOT NULL,
          pubkey text NOT NULL,
          created_at integer NOT NULL,
          kind integer NOT NULL,
          tags jsonb NOT NULL,
          content text NOT NULL,
          sig text NOT NULL,
          tagvalues text[] GENERATED ALWAYS AS (tags_to_tagvalues(tags)) STORED
        );
      SQL

      LOGGER.info "Creating indexes..."
      # Create indexes
      DB.run "CREATE UNIQUE INDEX IF NOT EXISTS ididx ON event USING btree (id text_pattern_ops);"
      DB.run "CREATE INDEX IF NOT EXISTS pubkeyprefix ON event USING btree (pubkey text_pattern_ops);"
      DB.run "CREATE INDEX IF NOT EXISTS timeidx ON event (created_at DESC);"
      DB.run "CREATE INDEX IF NOT EXISTS kindidx ON event (kind);"
      DB.run "CREATE INDEX IF NOT EXISTS kindtimeidx ON event(kind, created_at DESC);"
      DB.run "CREATE INDEX IF NOT EXISTS arbitrarytagvalues ON event USING gin (tagvalues);"

      LOGGER.info "Database table and indexes created successfully"
    else
      LOGGER.info "Database table 'event' already exists"
    end

    # NIP-50: accelerate substring search (LIKE '%...%') on content.
    # pg_trgm trigram GIN index avoids a sequential scan even with a leading wildcard.
    DB.run "CREATE EXTENSION IF NOT EXISTS pg_trgm;"
    DB.run "CREATE INDEX IF NOT EXISTS contenttrgmidx ON event USING gin (content gin_trgm_ops);"
    LOGGER.info "Content trigram index created/verified"

    LOGGER.info "Database setup completed successfully"
  else
    LOGGER.info "No DATABASE_URL provided, starting without database support"
    DB = nil
  end
rescue => e
  LOGGER.error "Database connection failed: #{e.class} - #{e.message}"
  LOGGER.error e.backtrace.first(5).join("\n") if e.backtrace
  LOGGER.warn "Server will start without database support"
  DB = nil
end

# Nostr Relay Implementation
class NostrRelay
  # Global connection management for broadcasting
  @@connections = []
  @@connections_mutex = Mutex.new

  # Track vanished pubkeys to prevent re-broadcasting
  @@vanished_pubkeys = {}
  @@vanished_mutex = Mutex.new

  # Interval between WebSocket pings. Cloudflare Tunnel drops sockets that stay
  # idle for 100 seconds, so keep well under that.
  PING_INTERVAL = 30

  # NIP-11: Maximum number of filters in a single REQ or COUNT
  MAX_FILTERS = 32

  # NIP-13: Minimum proof of work difficulty required for events (0 disables it)
  MIN_POW_DIFFICULTY = Integer(ENV['MIN_POW_DIFFICULTY'] || '0', exception: false) || 0

  # NIP-13: Count the number of leading zero bits in a hex-encoded event id
  def self.pow_difficulty(hex)
    count = 0
    hex.to_s.each_char do |c|
      break unless c.match?(/\h/)
      nibble = c.to_i(16)
      if nibble == 0
        count += 4
        next
      end
      if nibble <= 1
        count += 3
      elsif nibble <= 3
        count += 2
      elsif nibble <= 7
        count += 1
      end
      break
    end
    count
  end

  def call(request)
    # Check for WebSocket connection
    if request.respond_to?(:protocol) && request.protocol&.include?('websocket')
      return handle_websocket(request)
    end

    Protocol::HTTP::Response[404, {}, ["Not Found"]]
  rescue => e
    LOGGER.error "Request handling error: #{e.class} - #{e.message}"
    LOGGER.error e.backtrace.first(3).join("\n") if e.backtrace
    Protocol::HTTP::Response[400, {}, ["Bad request: #{e.message}"]]
  end

  # Extract the real client IP from proxy headers (e.g. Cloudflare Tunnel /
  # reverse proxy). Falls back to the peer address, or "-" when unknown.
  def extract_forwarded_ip(request)
    ['cf-connecting-ip', 'x-forwarded-for', 'x-real-ip'].each do |name|
      value = request.headers[name]
      value = value.first if value.is_a?(Array)
      next if value.nil? || value.empty?
      # X-Forwarded-For may be a comma separated list; take the first entry.
      return value.split(',').first.strip
    end
    peer = request.respond_to?(:remote_address) ? request.remote_address : nil
    peer ? peer.inspect_sockaddr : "-"
  rescue
    "-"
  end

  def handle_websocket(request)
    client_ip = extract_forwarded_ip(request)
    relay_url = websocket_relay_url(request)
    Async::WebSocket::Response.for(request) do |stream|
      # Wrap stream with Protocol::WebSocket::Connection
      framer = Protocol::WebSocket::Framer.new(stream)
      connection = Protocol::WebSocket::Connection.new(framer)

      # Register this connection. Every outgoing message goes through the
      # outbox and is written by a single writer task, so fibers handling other
      # clients (broadcasts) never write to this socket concurrently.
      client = {
        connection: connection,
        outbox: Async::Queue.new,
        closed: false,
        subscriptions: {},
        challenge: SecureRandom.hex(32),
        authenticated_pubkeys: {}
      }
      @@connections_mutex.synchronize { @@connections << client }
      LOGGER.info "[#{client_ip}] Client connected"

      task = Async::Task.current
      writer = task.async { run_writer(client, client_ip) }
      pinger = task.async do |t|
        loop do
          t.sleep PING_INTERVAL
          break if client[:closed]
          client[:outbox] << :ping
        end
      end

      begin
        send_message(client, ["AUTH", client[:challenge]])

        begin
          loop do
            message = connection.read
            break unless message

            # Extract text content from message object
            text = message.to_str

            begin
              cmd, *args = JSON.parse(text)
              LOGGER.info "[#{client_ip}] Received: #{text}"
              case cmd
              when "EVENT"
                event = args[0]
                # Handle event and send OK response
                success, message = handle_event(event, client)
                if success
                  send_message(client, ["OK", event["id"], true, ""])
                else
                  send_message(client, ["OK", event["id"], false, message || "rejected: invalid event"])
                end
              when "COUNT"
                send_count(client, args[0], args[1..-1])
              when "REQ"
                if too_many_filters?(client, args[0], args[1..-1])
                  client[:subscriptions].delete(args[0])
                else
                  # Store subscription filters for REQ requests
                  client[:subscriptions][args[0]] = args[1..-1]
                  send_history(client, args[0], args[1..-1])
                end
              when "AUTH"
                success, message = handle_auth(args[0], client, relay_url)
                event_id = args[0].is_a?(Hash) ? args[0]["id"].to_s : ""
                send_message(client, ["OK", event_id, success, message])
              when "CLOSE"
                client[:subscriptions].delete(args[0])
              end
            rescue JSON::ParserError
              LOGGER.warn "[#{client_ip}] Failed to parse JSON: #{text}"
              send_message(client, ["NOTICE", "error: invalid JSON"])
            rescue => e
              error_msg = e.message.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
              LOGGER.error "[#{client_ip}] Error processing message: #{e.class} - #{e.message}"
              LOGGER.error e.backtrace.first(3).join("\n") if e.backtrace
              send_message(client, ["NOTICE", "error: #{error_msg}"])
            end
          end
        rescue EOFError, Errno::EPIPE, Errno::ECONNRESET, Protocol::WebSocket::ProtocolError
          LOGGER.info "[#{client_ip}] Client disconnected"
        rescue => e
          LOGGER.error "[#{client_ip}] WebSocket read loop error: #{e.class} - #{e.message}"
          LOGGER.error e.backtrace.first(3).join("\n") if e.backtrace
        end
      ensure
        # Remove this connection from global list
        client[:closed] = true
        @@connections_mutex.synchronize { @@connections.delete(client) }
        pinger.stop
        writer.stop
      end
    end
  end

  # Queue a message for the client's writer task. Safe to call from any fiber.
  def send_message(client, message)
    return if client[:closed]
    client[:outbox] << message.to_json
  end

  # The only place that writes to a client's socket.
  def run_writer(client, client_ip)
    connection = client[:connection]
    while (item = client[:outbox].dequeue)
      if item == :ping
        connection.send_ping
      else
        connection.write(item)
      end
      connection.flush
    end
  rescue EOFError, Errno::EPIPE, Errno::ECONNRESET, IOError, Protocol::WebSocket::ProtocolError => e
    LOGGER.info "[#{client_ip}] Write failed: #{e.class} - #{e.message}"
  rescue => e
    LOGGER.error "[#{client_ip}] WebSocket writer error: #{e.class} - #{e.message}"
    LOGGER.error e.backtrace.first(3).join("\n") if e.backtrace
  ensure
    # Stop queueing for a client whose socket can no longer be written.
    client[:closed] = true
    client[:outbox].items.clear
    @@connections_mutex.synchronize { @@connections.delete(client) }
  end

  def websocket_relay_url(request)
    host = request.headers['x-forwarded-host'] || request.headers['host']
    host = host.first if host.is_a?(Array)
    host = request.authority if (host.nil? || host.empty?) && request.respond_to?(:authority)
    proto = request.headers['x-forwarded-proto']
    proto = proto.first if proto.is_a?(Array)
    scheme = proto == 'https' ? 'wss' : (proto == 'http' ? 'ws' : 'wss')
    authority = host.to_s.split(',').first.to_s.strip
    "#{scheme}://#{authority}"
  end

  def normalize_relay_url(value)
    uri = URI.parse(value)
    return nil unless %w[ws wss].include?(uri.scheme) && uri.host
    port = uri.port
    default_port = (uri.scheme == 'wss' ? 443 : 80)
    authority = port == default_port ? uri.host.downcase : "#{uri.host.downcase}:#{port}"
    path = uri.path.to_s.sub(%r{/+\z}, '')
    "#{uri.scheme.downcase}://#{authority}#{path}"
  rescue URI::InvalidURIError
    nil
  end

  def handle_auth(event, client, relay_url)
    return [false, "invalid: malformed authentication event"] unless event.is_a?(Hash)
    return [false, "invalid: authentication event must be kind 22242"] unless event["kind"] == 22242
    return [false, "invalid: authentication event timestamp is out of range"] unless (Time.now.to_i - event["created_at"].to_i).abs <= 600
    tags = event["tags"]
    return [false, "invalid: authentication event tags are malformed"] unless tags.is_a?(Array)
    return [false, "invalid: authentication challenge does not match"] unless tags.any? { |t| t.is_a?(Array) && t[0] == "challenge" && t[1] == client[:challenge] }
    expected = normalize_relay_url(relay_url)
    relay_matches = tags.any? do |t|
      t.is_a?(Array) && t[0] == "relay" && normalize_relay_url(t[1].to_s) == expected
    end
    return [false, "invalid: authentication relay does not match"] unless relay_matches
    return [false, "invalid: authentication signature verification failed"] unless verify_event(event)

    client[:authenticated_pubkeys][event["pubkey"]] = true
    [true, ""]
  end

  private

  def min_pow_difficulty
    MIN_POW_DIFFICULTY
  end

  def verify_event(event)
    # Verify event structure
    return false unless event.is_a?(Hash)
    return false unless event["id"] && event["pubkey"] && event["sig"]
    return false unless event["created_at"] && event["kind"]
    return false unless event["tags"].is_a?(Array)
    return false unless event["content"]

    # NIP-22: Timestamp validation
    # Reject events with timestamps too far in future or past
    now = Time.now.to_i
    created_at = event["created_at"]

    # Allow events up to 15 minutes in the future (clock skew)
    max_future = now + (15 * 60)
    # Allow events up to 3 years in the past
    min_past = now - (3 * 365 * 24 * 60 * 60)

    return false if created_at > max_future
    return false if created_at < min_past

    # Serialize event for ID calculation (NIP-01)
    serialized = JSON.generate([
      0,
      event["pubkey"],
      event["created_at"],
      event["kind"],
      event["tags"],
      event["content"]
    ])

    # Calculate and verify event ID
    calculated_id = Digest::SHA256.hexdigest(serialized)
    return false unless calculated_id == event["id"]

    # Verify schnorr signature using bip-schnorr gem
    begin
      message = [event["id"]].pack('H*')
      public_key = [event["pubkey"]].pack('H*')
      signature = [event["sig"]].pack('H*')

      Schnorr.valid_sig?(message, public_key, signature)
    rescue => e
      LOGGER.warn "Schnorr signature verification failed: #{e.message}"
      false
    end
  end

  # NIP-26: Validate delegation tag if present
  # Tag format: ["delegation", <delegator pubkey>, <conditions>, <signature>]
  def validate_delegation(event)
    delegation_tag = event["tags"].find { |t| t.is_a?(Array) && t.length >= 4 && t[0] == "delegation" }

    # No delegation tag, nothing to validate
    return true unless delegation_tag

    return false unless delegation_tag.length == 4

    delegator_pubkey = delegation_tag[1]
    conditions = delegation_tag[2]
    signature = delegation_tag[3]

    return false unless delegator_pubkey.is_a?(String) && !delegator_pubkey.empty?
    return false unless conditions.is_a?(String) && !conditions.empty?
    return false unless signature.is_a?(String) && !signature.empty?

    # Delegator pubkey must be 32 bytes of hex
    return false unless delegator_pubkey.match?(/\A\h{64}\z/)

    return false unless validate_delegation_conditions(event, conditions)

    verify_delegation_signature(event["pubkey"], delegator_pubkey, conditions, signature)
  end

  # NIP-26: Check the event against the delegation conditions query string
  # Supported fields: kind=<int>, created_at<<timestamp>, created_at><timestamp>
  def validate_delegation_conditions(event, conditions)
    kind_allowed = false
    created_at_valid = true

    conditions.split('&').each do |condition|
      if condition.start_with?('kind=')
        kind_str = condition.delete_prefix('kind=')
        if kind_str.match?(/\A-?\d+\z/)
          kind_allowed = true if event["kind"] == kind_str.to_i
        end
      elsif condition.start_with?('created_at<')
        timestamp_str = condition.delete_prefix('created_at<')
        if timestamp_str.match?(/\A-?\d+\z/)
          created_at_valid = false if event["created_at"] >= timestamp_str.to_i
        end
      elsif condition.start_with?('created_at>')
        timestamp_str = condition.delete_prefix('created_at>')
        if timestamp_str.match?(/\A-?\d+\z/)
          created_at_valid = false if event["created_at"] <= timestamp_str.to_i
        end
      end
    end

    kind_allowed && created_at_valid
  end

  # NIP-26: Verify the delegator's schnorr signature over the delegation token
  # "nostr:delegation:<delegatee pubkey>:<conditions>"
  def verify_delegation_signature(delegatee_pubkey, delegator_pubkey, conditions, signature)
    # Signature must be 64 bytes of hex
    return false unless signature.match?(/\A\h{128}\z/)

    delegation_token = "nostr:delegation:#{delegatee_pubkey}:#{conditions}"

    begin
      message = Digest::SHA256.digest(delegation_token)
      public_key = [delegator_pubkey].pack('H*')
      sig = [signature].pack('H*')

      Schnorr.valid_sig?(message, public_key, sig)
    rescue => e
      LOGGER.warn "Delegation signature verification failed: #{e.message}"
      false
    end
  end

  def handle_event(event, publishing_client = nil)
    # Verify event signature (ID verification only - catches malformed events)
    valid = verify_event(event)
    unless valid
      return [false, "invalid: event signature verification failed"]
    end

    # NIP-26: Reject events with an invalid or unsatisfied delegation tag
    unless validate_delegation(event)
      return [false, "invalid: delegation verification failed"]
    end

    # NIP-70: Protected events may only be published after authenticating as
    # the event author on this connection.
    protected_tag = event["tags"].find { |t| t.is_a?(Array) && t[0] == "-" }
    if protected_tag && !publishing_client&.dig(:authenticated_pubkeys, event["pubkey"])
      return [false, "auth-required: this event may only be published by its author"]
    end

    # NIP-40: Filter out expired events
    expiration_tag = event["tags"].find { |t| t.is_a?(Array) && t[0] == "expiration" }
    if expiration_tag && expiration_tag[1]
      expiration_time = expiration_tag[1].to_i
      if Time.now.to_i >= expiration_time
        # Event has expired, don't broadcast or save
        return [false, "invalid: event has expired"]
      end
    end

    # NIP-13: Enforce proof of work when a minimum difficulty is required
    min_pow = min_pow_difficulty
    if min_pow > 0
      pow = NostrRelay.pow_difficulty(event["id"])
      if pow < min_pow
        return [false, "pow: difficulty #{pow} is less than #{min_pow}"]
      end
    end

    # Handle kind 62 (request to vanish) - NIP-62
    if event["kind"] == 62 && DB
      # Check if this relay is targeted
      relay_tags = event["tags"].select { |t| t.is_a?(Array) && t[0] == "relay" }
      current_relay_url = ENV['RELAY_URL'] || "ws://localhost:8080"

      is_targeted = relay_tags.any? do |tag|
        tag[1] == "ALL_RELAYS" || tag[1] == current_relay_url
      end

      if is_targeted
        # Delete all events from this pubkey created before the vanish request
        DB[:event].where(pubkey: event["pubkey"])
          .where { created_at <= event["created_at"] }
          .delete

        # Mark this pubkey as vanished to prevent re-broadcasting
        @@vanished_mutex.synchronize do
          @@vanished_pubkeys[event["pubkey"]] = event["created_at"]
        end

        # Save the vanish request itself for bookkeeping
        DB[:event].insert(
          id: event["id"],
          pubkey: event["pubkey"],
          kind: event["kind"],
          created_at: event["created_at"],
          tags: Sequel.pg_jsonb(event["tags"]),
          content: event["content"],
          sig: event["sig"]
        )
      end
      # Don't broadcast vanish requests
      return [true, ""]
    end

    # Prevent re-broadcasting vanished events
    @@vanished_mutex.synchronize do
      vanish_time = @@vanished_pubkeys[event["pubkey"]]
      if vanish_time && event["created_at"] <= vanish_time
        # Reject events from vanished pubkeys created before vanish request
        return [false, "blocked: author has requested to vanish"]
      end
    end

    kind = event["kind"]

    # Save to database if connected
    if DB
      begin
        # Skip if event already exists
        if DB[:event][:id => event["id"]]
          return [true, ""]
        end

        if kind == 5
          # Deletion events (NIP-09)
          # Extract kind filter from "k" tags if present
          k_tags = event["tags"].select { |t| t.is_a?(Array) && t[0] == "k" && t[1] }
          kind_filter = k_tags.map { |t| t[1].to_i } unless k_tags.empty?

          event["tags"].each do |tag|
            if tag.is_a?(Array) && tag[0] == "e" && tag[1]
              event_id = tag[1]

              target = DB[:event].where(id: event_id).first
              if target.nil?
                LOGGER.info "Deletion: target event #{event_id} not found"
                next
              end

              LOGGER.info "Deletion: found target event #{event_id}, kind=#{target[:kind]}, pubkey=#{target[:pubkey]}, deletion_pubkey=#{event["pubkey"]}"

              # Apply kind filter if specified
              if kind_filter && !kind_filter.include?(target[:kind])
                LOGGER.info "Deletion: kind filter mismatch (filter=#{kind_filter}, target_kind=#{target[:kind]})"
                next
              end

              if target[:kind] == 1059
                # Only delete events from the same author
                deleted = DB[:event].where(id: event_id, kind: 1059)
                  .where(Sequel.lit("tags @> ?", Sequel.pg_jsonb([["p", event["pubkey"]]])))
                  .delete
                LOGGER.info "Deletion: deleted #{deleted} kind 1059 events"
              else
                # Only delete events from the same author
                deleted = DB[:event].where(id: event_id, pubkey: event["pubkey"]).delete
                LOGGER.info "Deletion: deleted #{deleted} events (pubkey match required)"
              end
            end
          end
        elsif kind == 0 || kind == 3 || (10000 <= kind && kind < 20000)
          # Regular replaceable: Replace older events with same kind and pubkey
          existing = DB[:event].where(kind: kind, pubkey: event["pubkey"]).first
          if existing
            # Only replace if new event is newer
            if event["created_at"] > existing[:created_at]
              DB[:event].where(kind: kind, pubkey: event["pubkey"]).delete
            else
              # Reject older event
              return [false, "duplicate: newer event already exists"]
            end
          end
        elsif 30000 <= kind && kind < 40000
          # Parameterized replaceable: Replace events with same kind, pubkey, and "d" tag
          d_tag = event["tags"].find { |t| t.is_a?(Array) && t[0] == "d" }
          d_value = d_tag&.[](1) || ""

          existing = DB[:event].where(kind: kind, pubkey: event["pubkey"])
            .where(Sequel.lit("tags @> ?", Sequel.pg_jsonb([["d", d_value]])))
            .first

          if existing
            # Only replace if new event is newer
            if event["created_at"] > existing[:created_at]
              DB[:event].where(id: existing[:id]).delete
            else
              # Reject older event
              return [false, "duplicate: newer event already exists"]
            end
          end
        end

        unless kind == 5 || (20000 <= kind && kind < 30000)
          DB[:event].insert(
            id: event["id"],
            pubkey: event["pubkey"],
            kind: event["kind"],
            created_at: event["created_at"],
            tags: Sequel.pg_jsonb(event["tags"]),
            content: event["content"],
            sig: event["sig"]
          )
        end
      rescue => e
        LOGGER.error "Database error while saving event: #{e.class} - #{e.message}"
        LOGGER.error e.backtrace.first(3).join("\n") if e.backtrace
        # Continue to broadcast even if save failed
      end
    end

    # Broadcast to all connected clients with matching subscriptions. Only the
    # snapshot is taken under the lock; messages go to each client's outbox.
    clients = @@connections_mutex.synchronize { @@connections.dup }
    clients.each do |client|
      begin
        client[:subscriptions].each do |sub_id, filters|
          if match_filters?(event, filters) && gift_wrap_visible?(event, client)
            send_message(client, ["EVENT", sub_id, event])
          end
        end
      rescue => e
        LOGGER.warn "Error broadcasting event to client: #{e.message}"
      end
    end

    # Return success
    [true, ""]
  end

  def gift_wrap_visible?(event, client)
    return true unless event["kind"] == 1059
    event["tags"].any? do |tag|
      tag.is_a?(Array) && tag[0] == "p" && client[:authenticated_pubkeys][tag[1]]
    end
  end

  def restrict_gift_wraps(ds, client)
    pubkeys = client[:authenticated_pubkeys].keys
    return ds.exclude(kind: 1059) if pubkeys.empty?

    placeholders = Array.new(pubkeys.length, '?').join(', ')
    ds.where(Sequel.lit(<<~SQL.strip, *pubkeys))
      (kind <> 1059 OR EXISTS (
        SELECT 1 FROM jsonb_array_elements(tags) tag
        WHERE tag->>0 = 'p' AND tag->>1 IN (#{placeholders})
      ))
    SQL
  end

  # NIP-50: an event matches when every whitespace-separated word of the search
  # string occurs in its content, case-insensitively. The stored query and
  # match_filters? work from the same words, so a subscription answers the same
  # before and after EOSE.
  def search_terms(keywords)
    keywords.to_s.split
  end

  # Escape the LIKE wildcards so a search for "%" cannot match everything.
  def escape_like(word)
    '%' + word.gsub(/[_%\\]/) { |m| "\\#{m}" } + '%'
  end

  # Send stored events for a REQ subscription.
  def send_events(client, sub_id, filters)
    unless DB
      send_message(client, ["EOSE", sub_id])
      return
    end

    # limit: 0 and unsatisfiable filters contribute no stored events, but the
    # original filters remain registered by the caller for live delivery after EOSE.
    filters = filters.reject { |f| f['limit'] == 0 || unsatisfiable_filter?(f) }
    if filters.empty?
      send_message(client, ["EOSE", sub_id])
      return
    end

    # NIP-01: filters are combined with OR and each limit applies to its own
    # filter, so every filter is its own query and UNION drops the events that
    # match more than one of them.
    datasets = filters.map do |f|
      # Use limit from filter if present, otherwise max 500
      limit = f['limit'] ? [f['limit'], 500].min : 500
      filter_dataset(client, f)
        .select(:id, :pubkey, :created_at, :kind, :tags, :content, :sig)
        .order(Sequel.desc(:created_at))
        .limit(limit)
    end
    ds = datasets.inject { |a, b| a.union(b) }.order(Sequel.desc(:created_at))

    count = 0
    ds.each do |row|
      # Convert database row to Nostr event format
      event = {
        "id" => row[:id],
        "pubkey" => row[:pubkey],
        "created_at" => row[:created_at],
        "kind" => row[:kind],
        "tags" => row[:tags],
        "content" => row[:content],
        "sig" => row[:sig]
      }

      # NIP-40: Skip expired events
      expiration_tag = event["tags"].find { |t| t.is_a?(Array) && t[0] == "expiration" }
      if expiration_tag && expiration_tag[1]
        expiration_time = expiration_tag[1].to_i
        next if Time.now.to_i >= expiration_time
      end

      send_message(client, ["EVENT", sub_id, event])
      count += 1
    end

    send_message(client, ["EOSE", sub_id])
  end

  # Close a REQ or COUNT that carries more filters than NIP-11 advertises.
  def too_many_filters?(client, sub_id, filters)
    return false unless filters.is_a?(Array) && filters.length > MAX_FILTERS
    send_message(client, ["CLOSED", sub_id.to_s, "error: too many filters"])
    true
  end

  def send_count(client, sub_id, filters)
    return if too_many_filters?(client, sub_id, filters)
    unless DB
      send_message(client, ["CLOSED", sub_id, "error: no database connection"])
      return
    end
    unless sub_id.is_a?(String) && filters.is_a?(Array) && !filters.empty? && filters.all? { |f| f.is_a?(Hash) }
      send_message(client, ["CLOSED", sub_id.to_s, "invalid: COUNT requires a query id and filters"])
      return
    end

    # NIP-45 combines filters with OR and counts each matching event once.
    # Query limits are REQ response limits and do not truncate COUNT results.
    # The counting is left to PostgreSQL: pulling every matching id back to
    # dedupe it here cost one id per stored event, and a COUNT over the whole
    # relay grew the process by hundreds of megabytes that Ruby never returns.
    satisfiable = filters.reject { |f| unsatisfiable_filter?(f) }
    if satisfiable.empty?
      send_message(client, ["COUNT", sub_id, {"count" => 0}])
      return
    end
    datasets = satisfiable.map do |f|
      ds = filter_dataset(client, f)
      ds = ds.where(Sequel.lit(<<~SQL.strip))
        NOT EXISTS (
          SELECT 1 FROM jsonb_array_elements(tags) tag
          WHERE tag->>0 = 'expiration'
            AND tag->>1 ~ '^[0-9]+$'
            AND (tag->>1)::bigint <= EXTRACT(EPOCH FROM NOW())::bigint
        )
      SQL
      ds.select(:id)
    end

    # A single filter counts its own rows; ids are unique, so no deduplication
    # is needed. Several filters are combined with UNION, which drops the
    # duplicates an event matching more than one filter would contribute.
    combined = datasets.inject { |a, b| a.union(b) }
    send_message(client, ["COUNT", sub_id, {"count" => combined.count}])
  end

  # The stored events one filter selects. Conditions within a filter are ANDed.
  def filter_dataset(client, f)
    ds = restrict_gift_wraps(DB[:event], client)
    ds = ds.where(id: f['ids']) if f['ids']
    ds = ds.where(pubkey: f['authors']) if f['authors']
    ds = ds.where(kind: f['kinds']) if f['kinds']
    ds = ds.where { created_at >= f['since'] } if f['since']
    ds = ds.where { created_at <= f['until'] } if f['until']
    if f['search']
      search_terms(f['search']).each do |word|
        ds = ds.where(Sequel.ilike(:content, escape_like(word)))
      end
    end

    # NIP-12: Generic tag queries (#e, #p, etc)
    f.each do |key, values|
      if key.start_with?('#') && values.is_a?(Array)
        # Use the tagvalues generated column for efficient tag searching, but
        # it holds the values of every single-letter tag, so the tag name has
        # to be checked too or #e would also match an equal value in a p tag.
        ds = ds.where(Sequel.lit("tagvalues && ARRAY[?]::text[]", values))
        ds = ds.where(Sequel.lit(
          "EXISTS (SELECT 1 FROM jsonb_array_elements(tags) t WHERE t->>0 = ? AND t->>1 = ANY(ARRAY[?]::text[]))",
          key[1..-1], values
        ))
      end
    end
    ds
  end

  def send_history(client, sub_id, filters)
    send_events(client, sub_id, filters)
  end

  # NIP-01: an empty ids/authors/kinds/tag list can never be satisfied, so the
  # filter matches nothing instead of treating the attribute as absent.
  def unsatisfiable_filter?(f)
    f.any? do |key, values|
      (%w[ids authors kinds].include?(key) || key.start_with?('#')) && values.is_a?(Array) && values.empty?
    end
  end

  def match_filters?(event, filters)
    filters.any? do |f|
      next false if unsatisfiable_filter?(f)
      # Basic filters
      matches = true
      matches &&= f['ids'].include?(event["id"]) if f['ids']
      matches &&= f['authors'].include?(event["pubkey"]) if f['authors']
      matches &&= f['kinds'].include?(event["kind"]) if f['kinds']
      matches &&= event["created_at"] >= f['since'] if f['since']
      matches &&= event["created_at"] <= f['until'] if f['until']

      # NIP-50: the stored query is a substring match over content, so the live
      # path has to agree or the same subscription answers differently before
      # and after EOSE.
      if f['search']
        content = event["content"].to_s.downcase
        matches &&= search_terms(f['search']).all? { |word| content.include?(word.downcase) }
      end

      # NIP-12: Generic tag queries (#e, #p, etc)
      f.each do |key, values|
        if key.start_with?('#') && values.is_a?(Array)
          tag_name = key[1..-1]
          # Check if any of the event's tags match
          tag_values = event["tags"].select { |t| t[0] == tag_name }.map { |t| t[1] }
          matches &&= values.any? { |v| tag_values.include?(v) }
        end
      end

      matches
    end
  end
end

# NIP-11: Relay Information Document middleware
class RelayInfo
  def initialize(app)
    @app = app
  end

  def call(request)
    # Return JSON metadata for HTTP GET requests with Accept: application/nostr+json
    if request.method == "GET" &&
       request.headers['accept']&.include?('application/nostr+json')
      relay_info = {
        name: ENV['RELAY_NAME'] || "Ruby Nostr Relay",
        description: ENV['RELAY_DESCRIPTION'] || "A lightweight Nostr relay implementation in Ruby",
        pubkey: ENV['RELAY_PUBKEY'] || "",
        contact: ENV['RELAY_CONTACT'] || "",
        icon: ENV['RELAY_ICON'] || "",
        relay_countries: (ENV['RELAY_COUNTRIES'] || "JP").split(',').map(&:strip).reject(&:empty?),
        # Updated supported_nips based on common implementations and NIPs handled
        supported_nips: [1, 4, 9, 11, 13, 17, 26, 40, 42, 45, 50, 59, 62, 66, 70, 78],
        software: "https://github.com/mattn/ruby-nostr-relay",
        version: "1.0.0",
        limitation: {
          # Updated limitations based on typical relay configurations and NIP-11 spec
          max_message_length: 524288,
          max_subscriptions: 20, # Example value, can be configured
          max_filters: NostrRelay::MAX_FILTERS,
          max_limit: 500,        # Example value, can be configured
          max_subid_length: 100,
          min_prefix: 4,
          max_event_tags: 2000,
          max_content_length: 65536,
          min_pow_difficulty: NostrRelay::MIN_POW_DIFFICULTY,
          auth_required: false,  # Authentication is required only for restricted resources
          payment_required: false # Currently not implemented
        }
      }

      return Protocol::HTTP::Response[200,
        {
          'content-type' => 'application/json',
          'access-control-allow-origin' => '*',
          'access-control-allow-headers' => 'Content-Type, Accept',
          'access-control-allow-methods' => 'GET'
        },
        [relay_info.to_json]]
    end

    @app.call(request)
  end
end

class StaticFiles
  def initialize(app, root: "public")
    @app = app
    @root = File.expand_path(root)
  end

  def call(request)
    # Avoid processing WebSocket requests as static files
    if request.respond_to?(:protocol) && request.protocol&.include?('websocket')
      return @app.call(request)
    end

    if request.path == "/"
      request.path = "/index.html"
    end
    path = File.expand_path(File.join(@root, request.path))

    # Prevent directory traversal attacks
    unless path.start_with?(@root)
      LOGGER.warn "Attempted directory traversal: #{request.path}"
      return Protocol::HTTP::Response[403, {}, ["Forbidden"]]
    end

    if File.file?(path)
      headers = {
        "content-length" => File.size(path).to_s,
        "content-type" => MiniMime.lookup_by_filename(path)&.content_type || "application/octet-stream",
      }
      return Protocol::HTTP::Response[200, headers, File.open(path, "rb")]
    end

    Protocol::HTTP::Response[404, {}, ["Not Found"]]
  end
end

# Server startup
if $0 == __FILE__
  require 'falcon/server'
  require 'async/reactor'

  relay = NostrRelay.new
  static_files = StaticFiles.new(relay, root: "public")
  relay_info = RelayInfo.new(static_files)
  endpoint = Async::HTTP::Endpoint.parse("http://0.0.0.0:8080")

  LOGGER.info "Nostr Relay starting on #{endpoint.url}"

  Async do
    server = Falcon::Server.new(relay_info, endpoint)
    server.run
  end
end
