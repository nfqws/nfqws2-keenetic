-- Lua feeder for built-in WS443_ENABLED mode.
-- Writes a 0-byte marker file (ip_<ipv4>) into WRITABLE for each outgoing IPv4
-- packet matching the profile. Using 0-byte files avoids blocking nfqws2 on a
-- pipe or racing with a reader that truncates a shared file.

local seen = {}
local seen_count = 0
local feed_dir = os.getenv("WRITABLE")

-- Re-emit at most once per minute so a restart that drops ipset ws443 recovers
-- quickly without hitting the filesystem on every packet of an active burst.
local DEDUP_SEC = 60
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

function ws443_feed(ctx, desync)
  if not feed_dir or not desync.outgoing then
    return VERDICT_PASS
  end
  local dis = desync.dis
  if not dis or not dis.ip or not dis.ip.ip_dst then
    return VERDICT_PASS
  end

  -- Key on the raw 4-byte IPv4 string so ntop() only runs on cache misses.
  local raw_ip = dis.ip.ip_dst
  local now = os.time()
  local prev = seen[raw_ip]
  if prev and (now - prev) < DEDUP_SEC then
    return VERDICT_PASS
  end

  local ip = ntop(raw_ip)
  if not ip or ip == "" then
    return VERDICT_PASS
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
  return VERDICT_PASS
end
