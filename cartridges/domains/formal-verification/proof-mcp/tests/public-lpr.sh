#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
# Run from the registry checkout, with the two pinned upstream checkouts and
# Zig/Elixir toolchains provisioned by proof-checker.yml.
host=$PWD/boj-host
upstream=$PWD/cake-lpr-src
cart=$PWD/cartridges/domains/formal-verification/proof-mcp
out=$PWD/proof-evidence
mkdir -p "$out" "$RUNNER_TEMP/proof-registry" "$RUNNER_TEMP/proof-data"
ln -s "$cart" "$RUNNER_TEMP/proof-registry/proof-mcp"
mkdir -p "$RUNNER_TEMP/schemas"
cp schemas/cartridge-v1.json "$RUNNER_TEMP/schemas/"
(cd "$cart/ffi" && zig build test && zig build)
(cd "$cart/adapter" && zig build)
(cd "$host/ffi/zig" && zig build invoke)
(cd "$host/elixir" && mix deps.get && mix compile)

export BOJ_CARTRIDGES_ROOT="$RUNNER_TEMP/proof-registry"
export BOJ_INVOKE_CLI="$host/ffi/zig/zig-out/bin/boj-invoke"
export BOJ_PORT=17701 BOJ_BIND_IP=127.0.0.1 BOJ_DATA_DIR="$RUNNER_TEMP/proof-data"
(cd "$host/elixir" && exec mix run --no-halt) >"$out/host.log" 2>&1 &
host_pid=$!
"$cart/adapter/zig-out/bin/proof_adapter" >"$out/adapter.log" 2>&1 &
adapter_pid=$!
trap 'kill "$host_pid" "$adapter_pid" 2>/dev/null || true; wait || true' EXIT
host_url=http://127.0.0.1:$BOJ_PORT
adapter_url=http://127.0.0.1:9121
curl -fsS --retry-connrefused --retry 25 --retry-delay 1 "$host_url/health" |
    jq -e '.status=="ok" and .cartridges_loaded==1'
curl -fsS --retry-connrefused --retry 10 --retry-delay 1 "$adapter_url/health" >/dev/null
# An ordinary health request can finish while another client is still writing
# its headers. The listener must also release that connection at its deadline.
node --input-type=module <<'JS'
import {connect} from 'node:net';
import {once} from 'node:events';
const idle = connect(9121, '127.0.0.1');
const deadline = setTimeout(() => { throw Error('idle connection remained open'); }, 15000);
try {
    await once(idle, 'connect');
    const closed = once(idle, 'close');
    idle.write('GET /health HTTP/1.1\r\n');
    const reply = await fetch('http://127.0.0.1:9121/health', {signal: AbortSignal.timeout(3000)});
    if (!reply.ok || (await reply.json()).state !== 'ready') throw Error('concurrent health failed');
    await closed;
} finally {
    clearTimeout(deadline);
    idle.destroy();
}
JS

cp "$upstream/example.cnf" "$out/formula.cnf"
cp "$upstream/example.lpr" "$out/valid.lpr"
# Keep the same obligation and every witness line except the final derivation.
sed '$d' "$out/valid.lpr" > "$out/altered.lpr"
for label in valid altered; do
    jq -n --rawfile cnf "$out/formula.cnf" --rawfile witness "$out/$label.lpr" \
        '{cnf:$cnf,witness:$witness}' > "$out/$label.args.json"
done
post_host() {
    jq '{tool:"proof_check_lpr",arguments:.}' "$1" |
        curl --fail-with-body -sS --max-time 12 -H 'Content-Type: application/json' \
            --data-binary @- "$host_url/cartridge/proof-mcp/invoke"
}

checker=/usr/local/libexec/boj/cake_lpr
test ! -e "$checker"
post_host "$out/valid.args.json" | tee "$out/unavailable.json" |
    jq -e '.verdict==null and .error=="host_error"'
# A process that starts and exits unsuccessfully has a different public error.
sudo install -D -m 0755 /usr/bin/false "$checker"
post_host "$out/valid.args.json" | tee "$out/broken.json" |
    jq -e '.verdict==null and .error=="checker_error"'
# Exercise the deadline after both checker output streams have closed.
printf '%s\n' '#!/bin/sh' 'exec 1>&- 2>&-' 'exec /bin/sleep 30' > "$RUNNER_TEMP/checker-sleep"
sudo install -m 0755 "$RUNNER_TEMP/checker-sleep" "$checker"
post_host "$out/valid.args.json" | tee "$out/timeout.json" |
    jq -e '.verdict==null and .error=="checker_error"'
(cd "$upstream" && sha256sum -c cake_lpr.sha256 && make)
sudo install -D -m 0755 "$upstream/cake_lpr" "$checker"
sha256sum "$checker" "$out/formula.cnf" "$out/valid.lpr" "$out/altered.lpr" > "$out/sha256.txt"
for label in valid altered; do
    expected=verified
    if [[ $label == altered ]]; then expected=rejected; fi
    # Capture both the independent upstream observation and the actual wire responses.
    "$checker" --CML_HEAP_SIZE=32 --CML_STACK_SIZE=8 "$out/formula.cnf" "$out/$label.lpr" \
        >"$out/$label.stdout" 2>"$out/$label.stderr"
    post_host "$out/$label.args.json" >"$out/$label.host.json"
    curl --fail-with-body -sS --max-time 12 -H 'Content-Type: application/json' \
        --data-binary "@$out/$label.args.json" "$adapter_url/tools/proof_check_lpr" >"$out/$label.zig.json"
    {
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"proof-replay","version":"1"}}}'
        printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
        jq -c '{jsonrpc:"2.0",id:2,method:"tools/call",params:{name:"boj_cartridge_invoke",
            arguments:{name:"proof-mcp",params:{tool:"proof_check_lpr",arguments:.}}}}' "$out/$label.args.json"
    } | BOJ_URL="$host_url" BOJ_TRANSPORT=stdio timeout 15 node "$host/mcp-bridge/main.js" \
        >"$out/$label.mcp-wire.jsonl"
    jq -es 'map(select(.id==2)) | select(length==1) | .[0] |
        select(.error==null and .result.isError!=true) | .result.content[0].text | fromjson' \
        "$out/$label.mcp-wire.jsonl" >"$out/$label.mcp.json"
    for route in host zig mcp; do
        jq -ce --arg verdict "$expected" \
            'select(.checker=="cake_lpr" and .verdict==$verdict and (has("error")|not))' "$out/$label.$route.json"
    done
done
printf 's VERIFIED UNSAT\n' | cmp - "$out/valid.stdout"
test ! -s "$out/valid.stderr"
test ! -s "$out/altered.stdout"
printf 'c empty clause not derived at end of proof\n' | cmp - "$out/altered.stderr"
jq -n '{cnf:"p cnf 1 1\n1 0\n",witness:"",extra:true}' > "$out/malformed.args.json"
post_host "$out/malformed.args.json" | tee "$out/malformed.json" | jq -e '.verdict==null and .error=="invalid_input"'
for observation in valid altered malformed broken unavailable; do
    file="$out/$observation.json"
    case "$observation" in valid|altered) file="$out/$observation.host.json" ;; esac
    jq -er --arg name "$observation" 'select(has("verdict")) | [$name, (.verdict | tostring)] | @tsv' "$file"
done > "$out/actual-verdicts.tsv"
diff -u "$cart/tests/verdicts.tsv" "$out/actual-verdicts.tsv"
git rev-parse HEAD > "$out/registry.commit"
git -C "$host" rev-parse HEAD > "$out/host.commit"
git -C "$upstream" rev-parse HEAD > "$out/checker.commit"
