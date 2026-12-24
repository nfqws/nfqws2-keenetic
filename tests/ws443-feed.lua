-- Run after zapret-lib.lua and ws443-feed.lua in nfqws2 --interpreter mode.
local dir = assert(os.getenv('WRITABLE'))
local marker = dir .. '/ip_203.0.113.10'
local resets = 0
local ctx = {}
function execution_plan_cancel(actual)
    assert(actual == ctx)
    ctx.cancelled = true
end
function rawsend_dissect(dis, opts)
    assert(dis.tcp.th_flags == TH_RST and dis.tcp.th_seq == 2000)
    assert(dis.tcp.th_sport == 443 and dis.tcp.th_dport == 12345)
    assert(dis.payload == '' and opts.ifout == '')
    resets = resets + 1
    return true
end

local function check(track, piece, verdict, expected_resets)
    local d = {
        track=track, outgoing=true, l7payload='tls_client_hello',
        func_instance='ws443_feed', arg={}, fwmark=0, ifout='eth0',
        replay=piece ~= nil, replay_piece=piece, replay_piece_last=piece == 2,
        dis={ip={ip_src=pton('192.0.2.1'), ip_dst=pton('203.0.113.10')},
             tcp={th_sport=12345, th_dport=443, th_seq=1000, th_ack=2000},
             payload='test'}
    }
    ctx.cancelled = false
    assert(ws443_feed(ctx, d) == verdict)
    assert(ctx.cancelled == (verdict == VERDICT_DROP))
    assert(resets == expected_resets)
end

local single = {lua_state={}}
check(single, nil, VERDICT_DROP, 0)
assert(os.remove(marker))
check(single, nil, VERDICT_DROP, 1)
check(single, nil, VERDICT_PASS, 1)

local split = {lua_state={}}
check(split, 1, VERDICT_DROP, 1)
check(split, 2, VERDICT_DROP, 1)
assert(os.remove(marker))
-- nfqws2 does not reassemble a retransmitted first segment.
check(split, nil, VERDICT_DROP, 2)

local delayed = {lua_state={}}
check(delayed, 1, VERDICT_DROP, 2)
check(delayed, 2, VERDICT_DROP, 2)
check(delayed, 1, VERDICT_DROP, 2)
check(delayed, 2, VERDICT_DROP, 2)
check(delayed, nil, VERDICT_PASS, 2)
assert(os.remove(marker))
local replayed = {lua_state={}}
check(replayed, 1, VERDICT_DROP, 2)
check(replayed, 2, VERDICT_DROP, 2)
assert(os.remove(marker))
check(replayed, 1, VERDICT_DROP, 3)
check(replayed, 2, VERDICT_DROP, 3)
print('WS443 Lua checks passed')
