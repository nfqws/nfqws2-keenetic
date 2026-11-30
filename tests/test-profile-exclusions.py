#!/usr/bin/env python3
"""Linux: python3 tests/test-profile-exclusions.py /path/to/zapret2-v1.0.8

Requires gcc and development packages for LuaJIT, zlib, libnetfilter_queue,
libmnl and libcap.
Builds a temporary copy with a dry-run hook into the real profile selector;
does not open NFQUEUE, send packets, or modify the supplied source tree.
"""
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    src = work / "nfq2"
    shutil.copytree(Path(sys.argv[1]) / "nfq2", src)
    main = src / "nfqws.c"
    text = main.read_text()
    marker = "\tif (bDry)\n\t{\n"
    assert text.count(marker) == 1
    main.write_text(text.replace(marker, marker +
        "\t\textern void test_profile_selection(void);\n"
        "\t\ttest_profile_selection();\n\t\texit_clean(0);\n"))
    with (src / "desync.c").open("a") as out:
        out.write(r'''
void test_profile_selection(void)
{
    struct in_addr ip;
    inet_pton(AF_INET, "203.0.113.10", &ip);
    const char *host = getenv("TEST_HOST");
    if (!*host) host = NULL;
    t_l7proto l7 = l7proto_from_name(getenv("TEST_L7"));
    struct desync_profile *dp = dp_find(&params.desync_profiles,
        l7 == L7_QUIC ? IPPROTO_UDP : IPPROTO_TCP,
        &ip, NULL, NULL, NULL, 443, 0xFF, 0xFF, host, false, l7, NULL, 0);
    printf("TEST_SELECTED=%s ACTION=%d\n", dp ? PROFILE_NAME(dp) : "missing",
        dp && !LIST_EMPTY(&dp->lua_desync));
}
''')
    subprocess.run(["gcc", "-O0", "-I/usr/include/luajit-2.1",
                    *map(str, src.glob("*.c")), *map(str, (src / "crypto").glob("*.c")),
                    "-lluajit-5.1", "-lz", "-lnetfilter_queue", "-lnfnetlink", "-lmnl", "-lm",
                    "-o", str(work / "nfqws2")], check=True)
    (work / "lists").mkdir()
    (work / "lists" / "exclude.list").write_text("excluded.test\n")
    (work / "ips").write_text("203.0.113.0/24\n")
    (work / "auto").write_text("")
    (work / "config").write_text("")
    shell = r'''
CONFFILE="$WORK/config"
. "${TEST_COMMON:-$REPO/etc/init.d/common}"
USER=root NFQUEUE_NUM=300 ISP_INTERFACE=eth0 LOG_LEVEL=0
NFQWS_BASE_ARGS=--fastpath-workaround=0
NFQWS_ARGS='--name=tcp-ip --filter-tcp=443 --filter-l7=tls,mtproto --lua-desync=fake'
NFQWS_ARGS_QUIC='--name=quic-ip --filter-udp=443 --filter-l7=quic --lua-desync=fake'
NFQWS_ARGS_UDP=
NFQWS_ARGS_CUSTOM=
NFQWS_ARGS_IPSET="--ipset=$WORK/ips"
NFQWS_EXTRA_ARGS="--hostlist-exclude=$WORK/lists/exclude.list"
eval "$SETUP"
_startup_args
'''

    def args(setup=""):
        env = dict(os.environ, REPO=str(repo), WORK=str(work), SETUP=setup)
        result = subprocess.check_output(["sh", "-c", shell], env=env, text=True)
        # The Keenetic-only option is unrelated to matching and absent upstream.
        return [a for a in shlex.split(result) if not a.startswith("--fastpath-workaround=")]

    def check(label, host, l7, action, profile=None, setup=""):
        env = dict(os.environ, TEST_HOST=host, TEST_L7=l7)
        result = subprocess.run([str(work / "nfqws2"), "--dry-run", *args(setup)],
                                env=env, text=True, capture_output=True)
        assert result.returncode == 0, result.stdout + result.stderr
        selected = next(line for line in result.stdout.splitlines() if line.startswith("TEST_SELECTED="))
        assert selected.endswith(f"ACTION={action}"), (label, selected)
        if profile:
            assert selected.startswith(f"TEST_SELECTED={profile} "), (label, selected)
        print(f"PASS {label}: {selected}")

    for l7 in ("tls", "quic"):
        check(f"{l7}: excluded host on listed IP", "excluded.test", l7, 0)
        check(f"{l7}: excluded subdomain", "sub.excluded.test", l7, 0)
        check(f"{l7}: other host on same IP", "other.test", l7, 1, f"{'tcp' if l7 == 'tls' else 'quic'}-ip")
    check("MTProto without hostname", "", "mtproto", 1, "tcp-ip")
    check("TLS without hostname", "", "tls", 1, "tcp-ip")
    check("custom profile keeps priority", "excluded.test", "tls", 1, "custom",
          "NFQWS_ARGS_CUSTOM='--name=custom --filter-tcp=443 --lua-desync=fake'")
    check("UDP profile keeps priority", "excluded.test", "quic", 1, "udp",
          "NFQWS_ARGS_UDP='--name=udp --filter-udp=443 --lua-desync=fake'")
    check("stock exclusions independent of extra args", "excluded.test", "tls", 0,
          setup="NFQWS_EXTRA_ARGS=")
    check("auto mode exclusion", "excluded.test", "tls", 0,
          setup='NFQWS_EXTRA_ARGS="$NFQWS_EXTRA_ARGS --hostlist-auto=$WORK/auto"')
    check("auto mode MTProto", "", "mtproto", 1, "tcp-ip",
          setup='NFQWS_EXTRA_ARGS="$NFQWS_EXTRA_ARGS --hostlist-auto=$WORK/auto"')
    check("IP profiles disabled", "excluded.test", "tls", 0, setup="NFQWS_ARGS_IPSET=")
    (work / "lists" / "exclude.list").write_text("")
    check("empty exclusion file", "other.test", "tls", 1, "tcp-ip")
    check("empty exclusion file, MTProto", "", "mtproto", 1, "tcp-ip")
