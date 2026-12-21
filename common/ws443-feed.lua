-- Lua feeder + cold-connection reset for built-in WS443_ENABLED mode.
-- Writes a 0-byte marker file (ip_<ipv4>) into WRITABLE for each outgoing IPv4
-- packet matching ws443_feed. On the first ClientHello of a cold IP, drops the
-- packet so the server cannot ACK a doomed non-wssize flow; once the feeder
-- adds the IP to ipset ws443 (~150 ms), the TCP retransmit gets a local RST so
-- the client immediately reconnects from SYN under wssize_fixer.

local seen = {}
local seen_count = 0
local feed_dir = os.getenv("WRITABLE")

-- Short dedup absorbs concurrent bursts during the feeder poll window while
-- allowing immediate re-feeding if ipset ws443 is flushed or an entry expires.
local DEDUP_SEC = 2
local MAX_ENTRIES = 2000

local function prune_seen(now)
  local kept = 0
  for key, ts in pairs(seen) do
    if (now - ts) < DEDUP_SEC then
      kept = kept + 1
    else
      seen[key] = nil
    end
  end
  if kept >= MAX_ENTRIES then
    seen = {}
    seen_count = 0
  else
    seen_count = kept
  end
end

local function feed_ip(raw_ip)
  local now = os.time()
  local prev = seen[raw_ip]
  if prev and (now - prev) < DEDUP_SEC then
    return
  end
  local ip = ntop(raw_ip)
  if not ip or ip == "" then
    return
  end
  if seen_count >= MAX_ENTRIES then
    prune_seen(now)
    prev = seen[raw_ip]
  end
  if not prev then
    seen_count = seen_count + 1
  end
  seen[raw_ip] = now

  local f = io.open(feed_dir .. "/ip_" .. ip, "w")
  if f then
    f:close()
  end
end

function ws443_feed(ctx, desync)
  if not feed_dir or not desync.outgoing then
    return VERDICT_PASS
  end
  local dis = desync.dis
  if not dis or not dis.ip or not dis.ip.ip_dst then
    return VERDICT_PASS
  end

  -- Key on the raw 4-byte IPv4 string so ntop() only runs on cache misses.
  feed_ip(dis.ip.ip_dst)

  -- Fast-fail a doomed non-wssize flow once the feeder has added the IP to
  -- ipset ws443. On >2 attempts (e.g. dead feeder) fall through as a fallback.
  if desync.l7payload ~= "tls_client_hello" or not dis.tcp or not desync.track then
    return VERDICT_PASS
  end
  local st = desync.track.lua_state
  local n = (st.ws443_ch or 0) + 1
  st.ws443_ch = n
  if n > 2 then
    return VERDICT_PASS
  end
  if n == 2 then
    local rst = deepcopy(dis)
    dis_reverse(rst)
    rst.tcp.th_flags = TH_RST
    rst.tcp.th_ack = 0
    rst.tcp.th_win = 0
    rst.tcp.options = {}
    rst.payload = ""
    if rst.ip then
      rst.ip.ip_ttl = 64
    end
    local opts = rawsend_opts_base(desync)
    opts.ifout = ""
    rawsend_dissect(rst, opts)
  end
  plan_clear(desync)
  return VERDICT_DROP
end
