#!/usr/bin/env bash
# bash scripts/consort-scan.test.sh — pins consort-scan.sh's Sonar leg against a
# stub SonarQube that answers like 26.12: api/hotspots/search takes `project=`
# and rejects anything else with 400 (26.12 dropped the `projectKey=` alias).
# A fake sonar-scanner on PATH writes report-task.txt the way the real one does,
# so the leg runs end to end without a real server. Checks: the hotspot query
# uses `project=`, a returned hotspot reaches the findings, no false "hotspot
# fetch FAILED" line, and a genuinely failing hotspot endpoint still reports
# FAILED while the issues come through. The working tree is never touched.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCAN="$HERE/consort-scan.sh"
T="$(mktemp -d)"; trap 'kill "${SRV_PID:-}" 2>/dev/null; rm -rf "$T"' EXIT
fails=0
ok()   { echo "ok   $1"; }
fail() { echo "FAIL $1${2:+ — $2}"; fails=$((fails+1)); }
check() { if eval "$2"; then ok "$1"; else fail "$1" "${3:-}"; fi; }

# ---- stub SonarQube -----------------------------------------------------------
# HOTSPOTS_MODE (read per request from $T/mode): "ok" = 26.12 behaviour,
# "down" = the hotspots endpoint always 500s.
cat > "$T/server.mjs" <<'JS'
import http from 'node:http';
import fs from 'node:fs';
const [, , portFile, logFile, modeFile] = process.argv;
const send = (res, code, body) => { res.writeHead(code, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)); };
const srv = http.createServer((req, res) => {
  const u = new URL(req.url, 'http://x');
  fs.appendFileSync(logFile, `${req.method} ${u.pathname}${u.search}\n`);
  if (u.pathname === '/api/system/status') return send(res, 200, { status: 'UP', version: '26.12.0.136340' });
  if (u.pathname === '/api/ce/task') return send(res, 200, { task: { status: 'SUCCESS' } });
  if (u.pathname === '/api/issues/search') return send(res, 200, {
    total: 1, paging: { total: 1 },
    issues: [{ rule: 'javascript:S2245', component: 'probe:app.js', line: 2, type: 'VULNERABILITY',
               impacts: [{ softwareQuality: 'SECURITY', severity: 'MEDIUM' }], message: 'PRNG use' }] });
  if (u.pathname === '/api/hotspots/search') {
    if (fs.readFileSync(modeFile, 'utf8').trim() === 'down') return send(res, 500, { errors: [{ msg: 'boom' }] });
    if (!u.searchParams.get('project') && !u.searchParams.get('hotspots'))
      return send(res, 400, { errors: [{ msg: "A value must be provided for either parameter 'project' or parameter 'hotspots'" }] });
    return send(res, 200, { paging: { total: 1 }, hotspots: [{ component: 'probe:app.js', line: 3,
      securityCategory: 'insecure-conf', vulnerabilityProbability: 'LOW', message: 'Using http protocol is insecure' }] });
  }
  send(res, 404, { errors: [{ msg: 'unknown' }] });
});
srv.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(srv.address().port)));
JS
echo ok > "$T/mode"
node "$T/server.mjs" "$T/port" "$T/requests.log" "$T/mode" & SRV_PID=$!
for _ in $(seq 1 50); do [ -s "$T/port" ] && break; sleep 0.1; done
[ -s "$T/port" ] || { echo "FAIL stub server did not start"; exit 1; }
HOST="http://127.0.0.1:$(cat "$T/port")"

# ---- fake sonar-scanner + fixture workdir --------------------------------------
mkdir -p "$T/bin" "$T/work"
cat > "$T/bin/sonar-scanner" <<SH
#!/usr/bin/env bash
wd=""
for a in "\$@"; do case "\$a" in -Dsonar.working.directory=*) wd="\${a#*=}";; esac; done
mkdir -p "\$wd"
printf 'projectKey=probe\nceTaskUrl=$HOST/api/ce/task?id=T1\n' > "\$wd/report-task.txt"
SH
chmod +x "$T/bin/sonar-scanner"
printf 'sonar.projectKey=probe\nsonar.sources=.\n' > "$T/work/sonar-project.properties"

run_scan() {
  : > "$T/requests.log"
  PATH="$T/bin:$PATH" SONAR_HOST_URL="$HOST" SONAR_TOKEN=stub-token CONSORT_SCAN_SKIP=trivy \
    bash "$SCAN" "$T/work" > "$T/out.json" 2> "$T/err.log"
}

# ---- 26.12 behaviour: hotspots answered with project= --------------------------
run_scan; rc=$?
check "scan exits 0" '[ "$rc" -eq 0 ]' "rc=$rc; $(cat "$T/err.log")"
check "hotspot query uses project=probe" \
  'grep -q "^GET /api/hotspots/search?project=probe&" "$T/requests.log"' "$(grep hotspots "$T/requests.log")"
check "no projectKey= on the hotspot query" \
  '! grep -q "hotspots/search?.*projectKey=" "$T/requests.log"'
check "no false hotspot FAILED line" '! grep -q "hotspot fetch FAILED" "$T/err.log"' "$(cat "$T/err.log")"
check "hotspot reaches the findings" 'grep -q "sonar hotspot: insecure-conf" "$T/out.json"' "$(cat "$T/out.json")"
check "issue reaches the findings" 'grep -q "javascript:S2245" "$T/out.json"'

# ---- hotspot endpoint really failing: still reported, issues still included ----
echo down > "$T/mode"
run_scan; rc=$?
check "failing hotspot endpoint: exits 0" '[ "$rc" -eq 0 ]' "rc=$rc"
check "failing hotspot endpoint: FAILED reported" 'grep -q "hotspot fetch FAILED" "$T/err.log"' "$(cat "$T/err.log")"
check "failing hotspot endpoint: issues still in findings" 'grep -q "javascript:S2245" "$T/out.json"'
check "failing hotspot endpoint: no hotspot finding" '! grep -q "sonar hotspot:" "$T/out.json"'

echo
if [ "$fails" -eq 0 ]; then echo "consort-scan.test.sh: all passed"; else echo "consort-scan.test.sh: $fails FAILED"; exit 1; fi
