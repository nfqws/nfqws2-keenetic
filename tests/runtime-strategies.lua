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
        local range=d.outgoing and p.range_out or p.range_in
        if pos_check_range(d,range) and payload_match_filter(d.l7payload,p.payload_filter) then
            apply_execution_plan(d,p)
            if p.func=='circular' then
                d.plan={}
                for j=i+1,#plan do
                    local child=deepcopy(plan[j])
                    child.range=d.outgoing and child.range_out or child.range_in
                    d.plan[#d.plan+1]=child
                end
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

local function host_state(plan)
    for _,p in ipairs(plan) do
        if p.func=='circular' then
            return autostate and autostate[p.func_instance] and autostate[p.func_instance]['test-host']
        end
    end
end

local function tcp_event(kind, outgoing, seq, flags, payload)
    local d=connection(false,kind,payload or '')
    d.outgoing=outgoing
    d.dis.tcp.th_flags=flags or TH_ACK
    d.track.pos.direct.tcp={rseq=seq,pos=1000,uppos_prev=1000}
    return d
end

check('TCP circular counts incoming RST and rotates after two connections',function()
    autostate=nil
    local plan=PLANS.NFQWS_ARGS
    for n=1,2 do
        local d=tcp_event('empty',false,1,TH_RST)
        sent={}
        assert(execute(d,plan)==VERDICT_PASS)
        assert(#sent==0, 'incoming RST triggered a tampering action')
        local h=assert(host_state(plan), 'RST did not reach circular')
        assert(h.nstrategy==(n==1 and 1 or 2), 'wrong RST rotation threshold')
        execute(d,plan)
        assert(h.nstrategy==(n==1 and 1 or 2), 'same connection counted twice')
    end
end)

check('TCP circular sees non-ClientHello retransmissions',function()
    autostate=nil
    local plan=PLANS.NFQWS_ARGS
    for c=1,2 do
        local d=tcp_event('unknown',true,1,nil,'encrypted data')
        for n=1,3 do
            sent={}
            execute(d,plan)
            assert(#sent==0, 'unknown payload triggered a TLS strategy')
            local h=assert(host_state(plan), 'retransmission did not reach circular')
            assert(h.nstrategy==(c==2 and n==3 and 2 or 1), 'wrong retransmission threshold')
        end
    end
end)

check('TCP successful incoming data resets earlier failure',function()
    autostate=nil
    local plan=PLANS.NFQWS_ARGS
    execute(tcp_event('empty',false,1,TH_RST),plan)
    local h=assert(host_state(plan), 'RST did not reach circular')
    assert(h.failure_counter==1)
    sent={}
    execute(tcp_event('unknown',false,4097,nil,'server data'),plan)
    assert(h.failure_counter==nil, 'successful reply did not reset failures')
    assert(#sent==0, 'server data triggered a tampering action')
    execute(tcp_event('empty',false,1,TH_RST),plan)
    assert(h.nstrategy==1 and h.failure_counter==1)
end)

check('HTTP handlers still execute before circular',function()
    autostate=nil; sent={}
    local payload='GET / HTTP/1.1\r\nHost: example.com\r\n\r\n'
    local d=connection(false,'http_req',payload)
    assert(execute(d,PLANS.NFQWS_ARGS)==VERDICT_DROP)
    assert(#sent==3, 'expected HTTP fake and two split segments')
    assert(sent[1].payload==tls_clienthello2)
end)

for _,ipv6 in ipairs({false,true}) do
    for _,timestamps in ipairs({false,true}) do
        check('TCP fake fooling IPv'..(ipv6 and '6' or '4')..' timestamps='..tostring(timestamps),function()
            local checked=0
            for _,p in ipairs(PLANS.NFQWS_ARGS) do
                if p.func=='fake' and p.arg.tcp_ts then
                    sent={}
                    local d=connection(false,'tls_client_hello',tls_clienthello,ipv6)
                    if timestamps then
                        d.dis.tcp.options={{kind=TCP_KIND_TS,data=bu32(700000)..bu32(123)}}
                    end
                    apply_execution_plan(d,p)
                    fake(nil,d)
                    assert(#sent==1, 'fake action did not send')
                    assert(sent[1].tcp.th_seq==11000, 'fake has original sequence without timestamp protection')
                    assert(d.dis.tcp.th_seq==1000, 'original sequence was modified')
                    local idx=find_tcp_option(sent[1].tcp.options,TCP_KIND_TS)
                    if timestamps then
                        assert(idx and u32(sent[1].tcp.options[idx].data)==100000, 'timestamp fooling lost')
                    else
                        assert(not idx, 'timestamp added to a session without timestamps')
                    end
                    checked=checked+1
                end
            end
            assert(checked==4, 'HTTP/TCP timestamp fake coverage changed')
        end)
    end
end

check('UDP 443 independent handlers survive circular on every strategy',function()
    local plan=PLANS.NFQWS_ARGS_QUIC
    for _,kind in ipairs({'discord_ip_discovery','stun','wireguard_initiation','dht'}) do
        autostate=nil
        for c=1,3 do
            local d=connection(true,kind,string.rep('x',120))
            for n=1,10 do
                d.track.pos.direct.pcounter=n
                sent={}
                execute(d,plan)
                assert(#sent==1 and sent[1].payload==zero64, 'independent fake lost or QUIC action leaked')
            end
        end
        assert(host_state(plan).nstrategy==2)
    end
end)

check('QUIC incoming reply resets failures without sending packets',function()
    autostate=nil
    local plan=PLANS.NFQWS_ARGS_QUIC
    local d=connection(true,'unknown','encrypted data')
    d.track.pos.direct.pcounter=10
    execute(d,plan)
    local h=assert(host_state(plan), 'unknown UDP payload did not reach circular')
    assert(h.failure_counter==1)
    d=connection(true,'unknown','server data')
    d.outgoing=false
    sent={}
    assert(execute(d,plan)==VERDICT_PASS and h.failure_counter==1, 'first reply reset failures')
    d.track.pos.direct.pcounter=2
    assert(execute(d,plan)==VERDICT_PASS)
    assert(#sent==0 and h.failure_counter==nil, 'reply was tampered with or not counted as success')
end)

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
