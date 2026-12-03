#!/usr/bin/env python3
"""Linux: python3 tests/test-runtime-strategies.py /path/to/zapret2-v1.0.8

Uses the same build dependencies as test-profile-exclusions.py. Only startup
is instrumented: real Lua actions, detectors, ranges and C bindings run with
network sends intercepted. TEST_CONFIG can select a pre-fix configuration.
"""
import json
import os
import re
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[1]


def lua(value):
    if isinstance(value, dict):
        return "{" + ",".join(f"[{json.dumps(k)}]={lua(v)}" for k, v in value.items()) + "}"
    if isinstance(value, list):
        return "{" + ",".join(map(lua, value)) + "}"
    if isinstance(value, bool):
        return "true" if value else "false"
    return json.dumps(value)


def packet_range(value):
    if value in ("a", "x"):
        start = end = dict(mode=value, pos=0)
        exclusive = False
    else:
        match = re.fullmatch(r"([-<])([ns])([0-9]+)", value)
        assert match, f"Unsupported test range {value}"
        start = dict(mode="a", pos=0)
        end = dict(mode=match[2], pos=int(match[3]))
        exclusive = match[1] == "<"
    return {"from": start, "to": end, "upper_cutoff": exclusive}


def plan(text):
    result = []
    payload = "all"
    ranges = {"in": packet_range("x"), "out": packet_range("a")}
    for token in shlex.split(text, comments=True):
        if token.startswith("--payload="):
            payload = token.split("=", 1)[1]
        elif token.startswith(("--in-range=", "--out-range=")):
            option, value = token.split("=", 1)
            ranges[option[2:-6]] = packet_range(value)
        elif token.startswith("--lua-desync="):
            parts = token.split("=", 1)[1].split(":")
            args = dict((p.split("=", 1) + [""])[:2] for p in parts[1:])
            result.append(dict(func=parts[0], func_n=len(result)+1,
                               func_instance=f"instance_{len(result)+1}", arg=args,
                               payload_filter=payload,
                               range_in=ranges["in"], range_out=ranges["out"]))
    return result


with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    src = work / "nfq2"
    shutil.copytree(Path(sys.argv[1]) / "nfq2", src)
    main = src / "nfqws.c"
    text = main.read_text()
    marker = "\tif (bDry)\n\t{\n"
    assert text.count(marker) == 1
    main.write_text(text.replace(marker, marker + '''
        if (!lua_init()) exit_clean(1);
        if (luaL_dofile(params.L, getenv("TEST_SCRIPT"))) {
            fprintf(stderr, "%s\\n", lua_tostring(params.L, -1));
            exit_clean(1);
        }
        exit_clean(0);
'''))
    subprocess.run(["gcc", "-O0", "-I/usr/include/luajit-2.1",
                    *map(str, src.glob("*.c")), *map(str, (src / "crypto").glob("*.c")),
                    "-lluajit-5.1", "-lz", "-lnetfilter_queue", "-lnfnetlink", "-lmnl", "-lm",
                    "-o", str(work / "nfqws2")], check=True)
    data = work / "data"
    shutil.copytree(repo / "etc/nfqws2", data)
    shutil.copytree(Path(sys.argv[1]) / "lua", data / "lua", dirs_exist_ok=True)
    config = data / "nfqws2.conf"
    config.write_text(Path(os.environ.get("TEST_CONFIG", config)).read_text()
                      .replace("/opt/etc/nfqws2", str(data)).replace("/opt/var/log", str(work)))
    values = {}
    for name in ("NFQWS_ARGS", "NFQWS_ARGS_UDP", "NFQWS_ARGS_QUIC", "TCP_PORTS"):
        values[name] = subprocess.check_output(
            ["sh", "-ac", '. "$1"; printenv "$2"', "sh", str(config), name], text=True).strip()
    tcp_ports = next(t.split("=", 1)[1] for t in shlex.split(values["NFQWS_ARGS"], comments=True)
                     if t.startswith("--filter-tcp="))
    script = work / "test.lua"
    script.write_text("PLANS=" + lua({k: plan(v) for k, v in values.items() if k != "TCP_PORTS"}) +
                      "\nPORTS=" + lua(values["TCP_PORTS"]) + "\nFILTER_PORTS=" + lua(tcp_ports) +
                      "\n" + (repo / "tests/runtime-strategies.lua").read_text())
    args = shlex.split(subprocess.check_output(
        ["sh", "-c", 'CONFFILE="$1"; . "$2"; _startup_args', "sh", str(config),
         str(repo / "etc/init.d/common")], text=True), comments=True)
    args = [a for a in args if not a.startswith("--fastpath-workaround=")]
    result = subprocess.run([str(work / "nfqws2"), "--dry-run", *args],
                            env=dict(os.environ, TEST_SCRIPT=str(script)))
    sys.exit(result.returncode)
