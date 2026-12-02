#!/usr/bin/env python3
"""python3 tests/test-tls-circular.py /path/to/zapret2-v1.0.8

Requires luajit. Uses upstream circular and plan execution, recording actions
instead of sending packets. Failures are injected to exercise full rotations.
"""
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[1]
def read_plan(variable):
    config = subprocess.check_output(
        ["sh", "-ac", '. "$1"; printenv "$2"', "sh",
         str(repo / "etc/nfqws2/nfqws2.conf"), variable], text=True)
    plan = []
    payload = "all"
    for token in shlex.split(config, comments=True):
        if token.startswith("--payload="):
            payload = token.split("=", 1)[1]
        elif token.startswith("--lua-desync="):
            parts = token.split("=", 1)[1].split(":")
            args = dict((part.split("=", 1) + [""])[:2] for part in parts[1:])
            plan.append(dict(func=parts[0], func_n=len(plan) + 1,
                             func_instance=f"instance_{len(plan) + 1}",
                             arg=args, payload_filter=payload, spec=token.split("=", 1)[1]))
    return plan

plan = read_plan("NFQWS_ARGS")

def lua(value):
    if isinstance(value, dict):
        return "{" + ",".join(f"[{json.dumps(k)}]={lua(v)}" for k, v in value.items()) + "}"
    if isinstance(value, list):
        return "{" + ",".join(map(lua, value)) + "}"
    return json.dumps(value)

original = [
    "fake:blob=tls_clienthello:tls_mod=rnd,dupsid,sni=fonts.google.com:tcp_seq=10000:strategy=1",
    "multisplit:pos=1,midsld:seqovl=1:seqovl_pattern=tls_clienthello:tcp_ts_up:strategy=1",
    "fake:blob=0x00000000:tcp_ack=-66000:tls_mod=rnd,dupsid,sni=www.google.com:repeats=2:strategy=2",
    "multisplit:pos=1,midsld:strategy=2",
    "hostfakesplit:host=ozon.ru:midhost=host-2:seqovl=sniext+3:seqovl_pattern=tls_clienthello:badsum:tcp_md5:tcp_ts_up:strategy=3",
    "hostfakesplit:tcp_md5:tcp_ts_up:strategy=3",
]
first_strategy = [
    "fake:blob=stun2:repeats=8:tcp_ts=-600000:tcp_ts_up:tcp_seq=10000:strategy=1",
    "fake:blob=tls_clienthello2:repeats=8:tcp_ts=-600000:tcp_ts_up:tcp_seq=10000:strategy=1",
    "multisplit:pos=1:seqovl=664:seqovl_pattern=tls_clienthello2:strategy=1",
]
second_strategy = [
    "fake:blob=tls_clienthello:repeats=8:ip_id=zero:tcp_ts=-600000:tcp_ts_up:tcp_seq=10000:strategy=2",
    "multisplit:ip_id=zero:pos=1:seqovl=681:seqovl_pattern=tls_clienthello:strategy=2",
]
expected = first_strategy + second_strategy + [s.rsplit("=", 1)[0] + "=" + str(int(s.rsplit("=", 1)[1]) + 2) for s in original]
assert sum(p["func"] == "circular" for p in plan) == 1
for kind in ("tls_client_hello", "mtproto_initial"):
    assert [p["spec"] for p in plan if kind in p["payload_filter"].split(",") and "strategy" in p["arg"]] == (expected if kind == "tls_client_hello" else expected[:-2] + ["multisplit:pos=1:strategy=5"])
assert [p["spec"] for p in plan if p["payload_filter"] == "http_req"] == [
    "fake:blob=tls_clienthello2:repeats=8:tcp_ts=-600000:tcp_ts_up:tcp_seq=10000",
    "multisplit:pos=1:seqovl=664:seqovl_pattern=tls_clienthello2",
]

script = r'''
local bit = require('bit')
bitnot, bitxor, bitand, bitor = bit.bnot, bit.bxor, bit.band, bit.bor
getpid, gettid, clock_gettime = function() return 1 end, function() return 1 end, function() return 1 end
NFQWS2_COMPAT_VER=6
VERDICT_PASS, VERDICT_MODIFY, VERDICT_DROP, VERDICT_MASK, VERDICT_PRESERVE_NEXT = 0,1,2,3,4
DLOG, DLOG_ERR = function() end, function(s) error(s) end
dofile(arg[1]..'/lua/zapret-lib.lua')
dofile(arg[1]..'/lua/zapret-auto.lua')
-- C boundary and packet sending are replaced; orchestration stays upstream.
function payload_match_filter(payload, filter)
    for p in filter:gmatch('[^,]+') do if p==payload or p=='all' then return true end end
    return false
end
function pos_check_range() return true end
function test_hostkey() return 'same-host' end
function automate_failure_check(desync) return desync.rotate end
local calls={}
for _,name in ipairs({'fake','multisplit','hostfakesplit','http_methodeol','send','drop'}) do
    _G[name]=function(ctx,d) calls[#calls+1]=PLAN[d.func_n].spec; return VERDICT_PASS end
end
for _,kind in ipairs(KINDS) do
    autostate=nil
    for round=1,COUNT+1 do
        calls={}
        local d={l7payload=kind, outgoing=true, track={lua_state={}}, rotate=round>1}
        for i,p in ipairs(PLAN) do
            if payload_match_filter(kind,p.payload_filter) then
                apply_execution_plan(d,p)
                if p.func=='circular' then
                    d.arg.hostkey='test_hostkey'
                    d.plan={}
                    for j=i+1,#PLAN do d.plan[#d.plan+1]=deepcopy(PLAN[j]) end
                    circular(nil,d)
                    break
                else
                    _G[p.func](nil,d)
                end
            end
        end
        local count=COUNT
        local strategy=((round-1)%count)+1
        local expected={}
        for _,p in ipairs(PLAN) do
            if p.func~='circular' and payload_match_filter(kind,p.payload_filter) and (not p.arg.strategy or tonumber(p.arg.strategy)==strategy) then
                expected[#expected+1]=p.spec
            end
        end
        assert(#expected>0 and table.concat(calls,'\n')==table.concat(expected,'\n'), kind..' round '..round)
        print('PASS '..kind..' round '..round..': '..#calls..' actions')
    end
end
'''
def run_plan(plan, kinds, count):
    with tempfile.NamedTemporaryFile(mode="w", suffix=".lua") as out:
        out.write("PLAN=" + lua(plan) + "\nKINDS=" + lua(kinds) + "\nCOUNT=" + str(count) + "\n" + script)
        out.flush()
        subprocess.run([os.environ.get("LUAJIT", "luajit"), out.name, sys.argv[1]], check=True)

run_plan(plan, ["tls_client_hello", "mtproto_initial", "http_req"], 5)
plan = read_plan("NFQWS_ARGS_UDP")
kinds = ["wireguard_initiation", "wireguard_response", "wireguard_cookie", "stun",
         "discord_ip_discovery", "mtproto_initial", "dht", "unknown"]
for kind in kinds:
    second_blob = "quic_initial2" if kind in ("stun", "discord_ip_discovery") else "quic_initial"
    assert [p["spec"] for p in plan if kind in p["payload_filter"].split(",") and "strategy" in p["arg"]] == [
        "fake:blob=0x00000000:repeats=6:strategy=1",
        f"fake:blob={second_blob}:repeats=6:strategy=2",
        "fake:blob=zero64:repeats=6:strategy=3",
    ]
run_plan(plan, kinds, 3)
plan = read_plan("NFQWS_ARGS_QUIC")
assert [p["spec"] for p in plan if "strategy" in p["arg"]] == [
    "fake:blob=quic_initial:repeats=11:strategy=1",
    "send:ipfrag:ipfrag_pos_udp=88:dir=out:strategy=2",
    "drop:dir=out:strategy=2",
]
for kind in ("discord_ip_discovery", "stun", "wireguard_initiation", "dht"):
    assert [p["spec"] for p in plan if kind in p["payload_filter"].split(",")] == ["fake:blob=zero64:repeats=11"]
run_plan(plan, ["quic_initial", "discord_ip_discovery", "stun", "wireguard_initiation", "dht"], 2)
