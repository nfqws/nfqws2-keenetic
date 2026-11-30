-- All actions, detector logic, packet reconstruction and position resolution
-- are production functions. Only the final network send is intercepted.
local sent, fail_at = {}, nil
rawsend_dissect = function(dis, options, reconstruct)
    sent[#sent+1] = deepcopy(dis)
    assert(reconstruct_dissect(dis, reconstruct))
    return #sent ~= fail_at
end

local function packet(udp, ipv6, payload)
    local dis = {payload=payload}
    if ipv6 then
        dis.ip6 = {ip6_flow=0x60000000, ip6_hlim=64,
                   ip6_src=pton('2001:db8::1'), ip6_dst=pton('2001:db8::2')}
    else
        dis.ip = {ip_v=4, ip_hl=5, ip_ttl=64, ip_id=123, ip_p=udp and IPPROTO_UDP or IPPROTO_TCP,
                  ip_src=pton('192.0.2.1'), ip_dst=pton('203.0.113.10')}
    end
    if udp then
        dis.udp = {uh_sport=12345, uh_dport=443}
    else
        dis.tcp = {th_sport=12345, th_dport=443, th_seq=1000, th_ack=2000,
                   th_flags=TH_ACK, th_win=65535, th_urp=0, options={}}
    end
    return dis
end

local function connection(udp, kind, payload, ipv6)
    return {dis=packet(udp, ipv6, payload), l7payload=kind, outgoing=true,
            tcp_mss=1460, replay=false,
            track={lua_state={}, pos={direct={pcounter=1}, reverse={pcounter=0}}}}
end

local function execute(d, plan)
    local verdict=VERDICT_PASS
    for i,p in ipairs(plan) do
        if payload_match_filter(d.l7payload,p.payload_filter) and pos_check_range(d,p.range) then
            apply_execution_plan(d,p)
            if p.func=='circular' then
                d.plan={}
                for j=i+1,#plan do d.plan[#d.plan+1]=deepcopy(plan[j]) end
                -- Stable host key; keep production per-host/per-connection counters.
                d.arg.hostkey='runtime_test_hostkey'
                return verdict_aggregate(verdict,circular(nil,d))
            end
            verdict=verdict_aggregate(verdict,_G[p.func](nil,d))
        end
    end
    return verdict
end
function runtime_test_hostkey() return 'test-host' end

local failures=0
local function check(name, fn)
    local ok,err=pcall(fn)
    if ok then print('PASS '..name) else
        failures=failures+1
        print('FAIL '..name..': '..tostring(err))
    end
end

check('UDP rotates on real unanswered traffic, but sends only on first packet',function()
    autostate=nil
    local plan=PLANS.NFQWS_ARGS_UDP
    for c=1,5 do
        local d=connection(true,'stun',string.rep('x',120))
        for n=1,6 do
            d.track.pos.direct.pcounter=n
            sent={}
            execute(d,plan)
            if n==1 then
                assert(#sent==1, 'first packet must run one fake action')
                local expected=c<=2 and string.rep('\0',4) or
                               c<=4 and quic_initial2 or zero64
                assert(sent[1].payload==expected, 'wrong strategy in connection '..c)
            else
                assert(#sent==0, 'fake sent past packet 1')
            end
        end
    end
end)

local function strategy(plan, n)
    local selected={}
    for _,p in ipairs(plan) do
        if tonumber(p.arg.strategy)==n then selected[#selected+1]=p end
    end
    return selected
end

for _,ipv6 in ipairs({false,true}) do
    for _,failure in ipairs({0,1,2}) do
        check('QUIC fragments IPv'..(ipv6 and '6' or '4')..' send failure='..failure,function()
            sent={}; fail_at=failure~=0 and failure or nil
            local d=connection(true,'quic_initial',quic_initial,ipv6)
            local verdict=execute(d,strategy(PLANS.NFQWS_ARGS_QUIC,2))
            -- Stock send + drop discards the original even when sending fails.
            assert(verdict==VERDICT_DROP, 'original packet was not dropped')
            assert(#sent==(failure==1 and 1 or 2), 'wrong number of fragments')
            if not ipv6 then
                assert(sent[1].ip.ip_off==IP_MF)
                if #sent==2 then assert(sent[2].ip.ip_off==11) end
            else
                assert(sent[1].ip6.exthdr[1].type==IPPROTO_FRAGMENT)
                if #sent==2 then assert(sent[2].ip6.exthdr[1].type==IPPROTO_FRAGMENT) end
            end
        end)
    end
end
fail_at=nil

check('QUIC replacement leaves incoming traffic alone',function()
    sent={}
    local d=connection(true,'quic_initial',quic_initial)
    d.outgoing=false
    assert(execute(d,strategy(PLANS.NFQWS_ARGS_QUIC,2))==VERDICT_PASS)
    assert(#sent==0, 'incoming packet was sent again')
end)

check('MTProto strategy 5 actually splits data without hostname',function()
    sent={}
    local payload=string.rep('m',64)
    local d=connection(false,'mtproto_initial',payload)
    local verdict=execute(d,strategy(PLANS.NFQWS_ARGS,5))
    assert(verdict==VERDICT_DROP, 'original was not replaced')
    assert(#sent==2, 'expected two real TCP segments')
    assert(sent[1].payload..sent[2].payload==payload, 'data changed')
    assert(sent[2].tcp.th_seq==1001, 'wrong second sequence')
end)

check('TLS strategy 5 still sends hostname splits',function()
    sent={}
    local d=connection(false,'tls_client_hello',tls_clienthello)
    assert(execute(d,strategy(PLANS.NFQWS_ARGS,5))==VERDICT_DROP)
    assert(#sent>2, 'hostname split actions did not send packets')
end)

check('intercepted TCP ports match active profile',function()
    local ports={}
    for p in FILTER_PORTS:gmatch('[^,]+') do ports[p]=true end
    for p in PORTS:gmatch('[^,]+') do
        assert(ports[p], 'unused intercepted port '..p)
        ports[p]=nil
    end
    assert(next(ports)==nil, 'profile port is not intercepted')
end)
assert(failures==0, failures..' runtime regression(s)')
