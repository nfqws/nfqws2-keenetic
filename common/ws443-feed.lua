-- Lua feeder and cold-connection reset for built-in WS443_ENABLED mode.
-- Passes IPv4 addresses learned from TLS SNI to ws443-feeder.sh through
-- empty ip_<ipv4> files in WRITABLE. Separate markers avoid blocking nfqws2
-- on a pipe or racing with a reader that truncates a shared file.
--
-- TCP window scaling is negotiated at SYN, before SNI is available.
-- Drop the first ClientHello and send a local RST on retransmission if
-- the feeder has consumed the marker, so the client can reconnect under
-- wssize_fixer.

local feed_dir = os.getenv('WRITABLE')

local function reset_client(desync)
  local rst = deepcopy(desync.dis)
  dis_reverse(rst)
  rst.tcp.th_flags = TH_RST
  rst.tcp.th_ack = 0
  rst.tcp.th_win = 0
  rst.tcp.options = {}
  rst.payload = ''
  rst.ip.ip_ttl = 64
  local opts = rawsend_opts_base(desync)
  opts.ifout = ''
  rawsend_dissect(rst, opts)
end

function ws443_feed(ctx, desync)
  local dis = desync.dis
  if not feed_dir or not desync.outgoing or not desync.track or
      desync.l7payload ~= 'tls_client_hello' or not dis or not dis.tcp or
      not dis.ip or not dis.ip.ip_dst then
    return VERDICT_PASS
  end

  if replay_first(desync) then
    local st = desync.track.lua_state
    if st.ws443_marker == nil then
      -- Concurrent connections share one marker. Never recreate it on retry.
      local path = feed_dir .. '/ip_' .. ntop(dis.ip.ip_dst)
      local f = io.open(path, 'a')
      if not f then return VERDICT_PASS end
      f:close()
      st.ws443_marker = path
    elseif st.ws443_marker then
      local pending, _, errno = io.open(st.ws443_marker, 'r')
      st.ws443_marker = false
      if pending then
        pending:close()
      elseif errno == 2 then
        -- ENOENT: the feeder has consumed the marker.
        reset_client(desync)
      end
    else
      -- Fall back to the regular strategy if the feeder or RST failed.
      return VERDICT_PASS
    end
    replay_drop_set(desync)
  elseif not replay_drop(desync) then
    return VERDICT_PASS
  end
  execution_plan_cancel(ctx)
  return VERDICT_DROP
end
