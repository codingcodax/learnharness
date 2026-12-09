#!/usr/bin/env bash
# smoke-docker.sh — LearnHarness fork Docker smoke (staging/dev only).
#
# Boots an EPHEMERAL container from an already-built image, publishes it on
# loopback only, runs PASS/FAIL gates, exits non-zero on any hard FAIL.
# Never builds or pulls an image. Seeded state: NONE (start-zero).
#
# Usage:
#   IMAGE=learnharness:smoke ./smoke-docker.sh
#   IMAGE=learnharness:<tag> PORT=3001 LH_SMOKE_READONLY=1 ./smoke-docker.sh
#
# Env overrides:
#   IMAGE            image to test (default: learnharness:smoke)
#   CONTAINER        container name (default: lh-smoke-$$; must not pre-exist)
#   VOLUME           scratch volume name (default: lh-smoke-vol-$$; must not pre-exist)
#   PORT             host loopback port (default: 3000)
#   CONTAINER_PORT   port inside container (default: 3000)
#   ALLOWED_HOST     LH_ALLOWED_HOSTS entry + spoofed Host (default: learn.example.com)
#   BOOT_TIMEOUT     seconds to wait for GET / 200 (default: 120)
#   SSE_TIMEOUT      seconds to wait for an SSE frame (default: 35, min 30;
#                    upstream heartbeat is one : ping every 25s)
#   LH_SMOKE_READONLY 1 = start with --read-only --tmpfs /tmp and enable gate 10
#   LH_SMOKE_DATA_DIR  in-container data dir on the scratch volume (default: /var/lib/learnharness/data)
#
# Endpoint/shape sources (inspected upstream fork @ PR #1106 base):
#   app/api/search/route.ts          GET -> Response.json(searchStatus());
#                                    {available,engine,reason}, never a key.
#   app/api/events/route.ts          GET -> eventsResponse()
#   src/server/events-stream.ts:64   heartbeat ": ping\n\n" every 25_000 ms;
#                                    frames "event: <type>\ndata: {...}\n\n",
#                                    Content-Type: text/event-stream.
#   app/api/plugins/route.ts         GET list(); POST refresh {action:"refresh"};
#                                    PUT setCommunityEnabled {enabled:boolean}.
#   app/api/plugins/[id]/route.ts    PUT -> pluginTransport.setEnabled(id, req)
#   src/server/plugin-transport.ts   setEnabled body must be a JSON object with
#                                    boolean `enabled`, else 400; returns the
#                                    full catalog JSON {plugins,directory,...}.
#   src/server/plugin-host.ts:201    stateFile = <data>/plugins-state.json
#                                    (pluginDirectory is <data>/plugins, .. = <data>)
#   src/server/plugin-host.ts:510    enabled defaults false unless
#                                    state.enabled[id] === true exactly.
#   src/server/plugin-host.ts:842    setEnabled writes state.enabled[id] to disk.
#   src/server/desktop-access.ts     browserAPIRefusal: Host must be localhost,
#                                    an IP literal, or in LH_ALLOWED_HOSTS
#                                    (:43-55); writes are refused when
#                                    Sec-Fetch-Site != same-origin or Origin !=
#                                    subscriptionRequestOrigin(request) (:76).
#                                    subscriptionRequestOrigin builds the expected
#                                    origin from the REQUEST URL protocol + Host
#                                    (:30-38) — upstream ignores
#                                    X-Forwarded-Proto, which is exactly the
#                                    "pin" question gate 4 records (see NOTES.md).
#   proxy.ts:19-23                   matcher covers /api/* -> 403 JSON on refusal.
#   config.ts:20-22,118,160-162      LH_DATA_DIR relocates mutable data;
#                                    AUTH_FILE defaults to <root>/auth.json.
#   src/core/plugins.ts:44-57        PluginInfo {id, origin, enabled, status,...};
#                                    GET /api/plugins -> {plugins: PluginInfo[]}.
#   core-plugins.json                "coding-questions" is a core plugin id.
#   src/server/local-stt/worker.cjs:15  require("sherpa-onnx-node") is the only load.
#   src/agent/subagents/headless.ts:109 "/usr/bin/chromium" system candidate;
#                                    package.json depends on puppeteer-core.
#
# Cleanup: the EXIT trap removes ONLY the container/volume this run created
# (tracked by CREATED_CONTAINER / CREATED_VOLUME) plus its own temp dir.

set -u
set -o pipefail

IMAGE="${IMAGE:-${LH_SMOKE_IMAGE:-learnharness:smoke}}"
CONTAINER="${CONTAINER:-lh-smoke-$$}"
VOLUME="${VOLUME:-lh-smoke-vol-$$}"
PORT="${PORT:-3000}"
CONTAINER_PORT="${CONTAINER_PORT:-3000}"
ALLOWED_HOST="${ALLOWED_HOST:-learn.example.com}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-120}"
SSE_TIMEOUT="${SSE_TIMEOUT:-35}"
LH_SMOKE_READONLY="${LH_SMOKE_READONLY:-0}"
# Mirror the production image layout (Dockerfile/compose.yaml): the named
# volume mounts at /var/lib/learnharness (node-owned in the image, so a fresh
# volume inherits writable ownership), data under its data/ subdir, and the
# auth file beside it. Mounting an empty root-owned volume at a fresh path
# (e.g. /data) makes mkdir of <data>/plugins fail with EACCES.
DATA_DIR_CONT="${LH_SMOKE_DATA_DIR:-/var/lib/learnharness/data}"
VOLUME_MOUNT="$(dirname "$DATA_DIR_CONT")"
PLUGIN_ID="coding-questions"
BASE="http://127.0.0.1:${PORT}"
PLUGINS_STATE="${DATA_DIR_CONT}/plugins-state.json"

# SSE heartbeat period is 25s upstream; never wait less than the spec floor.
case "$SSE_TIMEOUT" in
	''|*[!0-9]*) SSE_TIMEOUT=35 ;;
esac
if [ "$SSE_TIMEOUT" -lt 30 ]; then SSE_TIMEOUT=30; fi
case "$BOOT_TIMEOUT" in
	''|*[!0-9]*) BOOT_TIMEOUT=120 ;;
esac
if [ "$BOOT_TIMEOUT" -lt 10 ]; then BOOT_TIMEOUT=10; fi

PASSES=0
FAILS=0
SKIPS=0
CREATED_CONTAINER=0
CREATED_VOLUME=0
WRITE_SUCCEEDED=0
PIN_NEEDED=0

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lh-smoke.XXXXXX")"

cleanup() {
	if [ "$CREATED_CONTAINER" = "1" ]; then
		docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
		CREATED_CONTAINER=0
	fi
	if [ "$CREATED_VOLUME" = "1" ]; then
		docker volume rm "$VOLUME" >/dev/null 2>&1 || true
		CREATED_VOLUME=0
	fi
	if [ -n "${WORK_TMP:-}" ] && [ -d "$WORK_TMP" ]; then
		rm -rf "$WORK_TMP"
	fi
}
trap cleanup EXIT INT TERM

pass() { PASSES=$((PASSES + 1)); printf 'PASS gate %s: %s\n' "$1" "$2"; }
fail() { FAILS=$((FAILS + 1)); printf 'FAIL gate %s: %s\n' "$1" "$2"; }
skip() { SKIPS=$((SKIPS + 1)); printf 'SKIP gate %s: %s\n' "$1" "$2"; }
note() { printf '  .. %s\n' "$1"; }

summary_and_exit() {
	printf 'SUMMARY: PASS=%s FAIL=%s SKIP=%s IMAGE=%s CONTAINER=%s PORT=%s\n' \
		"$PASSES" "$FAILS" "$SKIPS" "$IMAGE" "$CONTAINER" "$PORT"
	if [ "$PIN_NEEDED" = "1" ]; then
		printf 'PIN-NEEDED: https-Origin write was refused (403) while the http control passed — behind a TLS terminator the app needs an X-Forwarded-Proto pin (see gate 4 / NOTES.md).\n'
	fi
	if [ "$FAILS" -gt 0 ]; then
		exit 1
	fi
	exit 0
}

dump_logs() {
	printf '%s\n' '--- container logs (tail) ---'
	docker logs --tail 100 "$CONTAINER" 2>&1 || true
	printf '%s\n' '--- end container logs ---'
}

# start_container: (re)create our ephemeral container on the scratch volume.
# Loopback-only publish; HOSTNAME/PORT per fork contract; data dir forced onto
# the volume via LH_DATA_DIR (config.ts:20-22) so persistence is testable even
# if the image default differs.
start_container() {
	local -a run_args=(
		run -d
		--name "$CONTAINER"
		-p "127.0.0.1:${PORT}:${CONTAINER_PORT}"
		-e "HOSTNAME=0.0.0.0"
		-e "PORT=${CONTAINER_PORT}"
		-e "LH_ALLOWED_HOSTS=${ALLOWED_HOST}"
		-e "LH_DATA_DIR=${DATA_DIR_CONT}"
		-e "LH_AUTH_FILE=${VOLUME_MOUNT}/auth.json"
		-v "${VOLUME}:${VOLUME_MOUNT}"
	)
	if [ "$LH_SMOKE_READONLY" = "1" ]; then
		run_args+=(--read-only --tmpfs /tmp:rw,noexec,nosuid,size=64m)
	fi
	run_args+=("$IMAGE")
	CID="$(docker "${run_args[@]}" 2>"$WORK_TMP/docker-run.err")" || {
		cat "$WORK_TMP/docker-run.err"
		return 1
	}
	CREATED_CONTAINER=1
	printf 'started container %s (%s)\n' "$CONTAINER" "${CID:0:12}"
}

# wait_ready: poll GET / until 200 or BOOT_TIMEOUT; bail early if exited.
wait_ready() {
	local attempts=$((BOOT_TIMEOUT / 2))
	local i=0 code="" running=""
	while [ "$i" -lt "$attempts" ]; do
		running="$(docker inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null || echo false)"
		if [ "$running" != "true" ]; then
			printf 'container not running (state=%s)\n' "$running"
			dump_logs
			return 1
		fi
		code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$BASE/" 2>/dev/null || true)"
		if [ "$code" = "200" ]; then
			return 0
		fi
		i=$((i + 1))
		sleep 2
	done
	printf 'no GET / 200 within %ss (last code=%s)\n' "$BOOT_TIMEOUT" "${code:-none}"
	dump_logs
	return 1
}

# http_code <curl args...>: run curl, body lands in $WORK_TMP/body, print code.
http_code() {
	local code
	code="$(curl -sS -o "$WORK_TMP/body" -w '%{http_code}' --max-time 15 "$@" 2>"$WORK_TMP/curl.err")" || code="000"
	printf '%s' "$code"
}

# check_plugins_disabled: GET /api/plugins -> $PLUGIN_ID present AND enabled:false.
# Parsers in order: host node, jq, grep fallback. Returns non-zero on any miss.
check_plugins_disabled() {
	local code
	code="$(http_code "$BASE/api/plugins")"
	if [ "$code" != "200" ]; then
		printf 'GET /api/plugins -> %s : %s\n' "$code" "$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
		return 1
	fi
	cp "$WORK_TMP/body" "$WORK_TMP/plugins.json"
	if command -v node >/dev/null 2>&1; then
		node -e '
			const fs = require("fs");
			// node -e: argv[1] is the first arg after the script (no script path).
			const d = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
			const list = Array.isArray(d) ? d : d.plugins;
			if (!Array.isArray(list)) { console.error("no plugins array"); process.exit(2); }
			const p = list.find((x) => x && x.id === process.argv[2]);
			if (!p) { console.error(process.argv[2] + " not present"); process.exit(2); }
			console.log(p.id + " enabled=" + p.enabled + " status=" + p.status + " origin=" + p.origin);
			if (p.enabled !== false) process.exit(3);
		' "$WORK_TMP/plugins.json" "$PLUGIN_ID"
		return $?
	elif command -v jq >/dev/null 2>&1; then
		jq -e --arg id "$PLUGIN_ID" \
			'((.plugins // .) | map(select(.id == $id)) | .[0]) | .enabled == false' \
			"$WORK_TMP/plugins.json" >/dev/null
		return $?
	else
		note "node/jq unavailable on host; grep fallback for $PLUGIN_ID enabled:false"
		grep -q "\"$PLUGIN_ID\"" "$WORK_TMP/plugins.json" && \
			grep -Eq '"enabled"[[:space:]]*:[[:space:]]*false' "$WORK_TMP/plugins.json"
		return $?
	fi
}

printf 'LearHarness Docker smoke: IMAGE=%s CONTAINER=%s VOLUME=%s BASE=%s READONLY=%s\n' \
	"$IMAGE" "$CONTAINER" "$VOLUME" "$BASE" "$LH_SMOKE_READONLY"

# --- Preflight (no gate number; wrong-environment failures still exit 1) ---
for tool in docker curl; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		fail "preflight" "$tool not found on host PATH"
		summary_and_exit
	fi
done
if docker container inspect "$CONTAINER" >/dev/null 2>&1; then
	fail "preflight" "container '$CONTAINER' already exists; refusing to adopt/remove it (pick another CONTAINER=)"
	summary_and_exit
fi
if docker volume inspect "$VOLUME" >/dev/null 2>&1; then
	fail "preflight" "volume '$VOLUME' already exists; refusing to adopt/remove it (pick another VOLUME=)"
	summary_and_exit
fi

# --- Gate 1 (image half): linux/arm64 ---
IMG_OS_ARCH="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$IMAGE" 2>"$WORK_TMP/inspect.err")" || {
	fail 1 "image inspect failed for '$IMAGE' (build/tag it first; this script never builds): $(cat "$WORK_TMP/inspect.err")"
	summary_and_exit
}
GATE1_IMAGE_OK=0
if [ "$IMG_OS_ARCH" = "linux/arm64" ]; then
	GATE1_IMAGE_OK=1
	note "image $IMAGE is $IMG_OS_ARCH"
else
	fail 1 "image arch is '$IMG_OS_ARCH', expected linux/arm64"
	GATE1_IMAGE_OK=0
fi

# --- Scratch volume + boot (feeds gates 1-uname and 2) ---
if ! docker volume create "$VOLUME" >/dev/null 2>"$WORK_TMP/vol.err"; then
	fail 2 "docker volume create '$VOLUME' failed: $(cat "$WORK_TMP/vol.err")"
	summary_and_exit
fi
CREATED_VOLUME=1

if ! start_container; then
	fail 2 "docker run failed for '$IMAGE'"
	dump_logs
	summary_and_exit
fi
if ! wait_ready; then
	fail 2 "container did not serve GET / 200 within ${BOOT_TIMEOUT}s"
	fail 1 "uname check skipped: container never became ready"
	summary_and_exit
fi

# --- Gate 1 (inside half): uname matches arm64 image ---
UNAME_M="$(docker exec "$CONTAINER" uname -m 2>/dev/null || true)"
UNAME_S="$(docker exec "$CONTAINER" uname -s 2>/dev/null || true)"
if [ "$GATE1_IMAGE_OK" = "1" ] && [ "$UNAME_S" = "Linux" ] && \
	{ [ "$UNAME_M" = "aarch64" ] || [ "$UNAME_M" = "arm64" ]; }; then
	pass 1 "image linux/arm64 and inside uname ${UNAME_S}/${UNAME_M}"
else
	fail 1 "arch mismatch: image='$IMG_OS_ARCH' inside uname='${UNAME_S}/${UNAME_M}' (want Linux/aarch64)"
fi

# --- Gate 2: boot health -------------------------------------------------
# GET / already proven 200 by wait_ready; re-assert both routes explicitly.
# /api/search keeps the upstream healthcheck contract (key-presence projection,
# never a secret — app/api/search/route.ts).
CODE_ROOT="$(http_code "$BASE/")"
CODE_SEARCH="$(http_code "$BASE/api/search")"
SEARCH_BODY="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
if [ "$CODE_ROOT" = "200" ] && [ "$CODE_SEARCH" = "200" ]; then
	pass 2 "GET / 200 and GET /api/search 200 (loopback-only publish)"
	note "GET /api/search body: $SEARCH_BODY"
else
	fail 2 "GET /=$CODE_ROOT GET /api/search=$CODE_SEARCH (want 200/200); search body: $SEARCH_BODY"
fi

# --- Gate 3: foreign Host + cross-site write refused ---------------------
# proxy.ts covers /api/*; desktop-access refuses disallowed Host on reads and
# cross-site writes. Cross-site probe uses an allowed-Host Origin that WOULD
# match (http://$ALLOWED_HOST) so Sec-Fetch-Site: cross-site is the only
# distinguishing factor vs gate 4's http control.
CODE_FOREIGN="$(http_code -H "Host: evil.example" "$BASE/api/search")"
CODE_XSITE="$(http_code -X PUT \
	-H "Host: $ALLOWED_HOST" \
	-H "Origin: http://${ALLOWED_HOST}" \
	-H "Sec-Fetch-Site: cross-site" \
	-H 'Content-Type: application/json' \
	--data '{"enabled":false}' \
	"$BASE/api/plugins/$PLUGIN_ID")"
XSITE_BODY="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
if [ "$CODE_FOREIGN" = "403" ] && [ "$CODE_XSITE" = "403" ]; then
	pass 3 "foreign Host GET /api/search 403; cross-site PUT (Sec-Fetch-Site) 403"
	note "cross-site refusal body: $XSITE_BODY"
else
	fail 3 "foreign Host=$CODE_FOREIGN cross-site PUT=$CODE_XSITE (want 403/403); body: $XSITE_BODY"
fi

# --- Gate 4: Origin matrix on a safe idempotent write --------------------
# PUT /api/plugins/<id> {enabled:false} — already the desired state, so the
# write is a no-op in effect (plugin-transport setEnabled; default is false
# per plugin-host.ts:510). Records statuses; does NOT hard-fail on the
# https-pin question: 200/400 = gate passed, 403 cross-site = pin needed.
CODE_HTTPS="$(http_code -X PUT \
	-H "Host: $ALLOWED_HOST" \
	-H "Origin: https://${ALLOWED_HOST}" \
	-H 'Sec-Fetch-Site: same-origin' \
	-H "X-Forwarded-Proto: https" \
	-H 'Content-Type: application/json' \
	--data '{"enabled":false}' \
	"$BASE/api/plugins/$PLUGIN_ID")"
BODY_HTTPS="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
CODE_HTTP="$(http_code -X PUT \
	-H "Host: $ALLOWED_HOST" \
	-H "Origin: http://${ALLOWED_HOST}" \
	-H 'Sec-Fetch-Site: same-origin' \
	-H "X-Forwarded-Proto: http" \
	-H 'Content-Type: application/json' \
	--data '{"enabled":false}' \
	"$BASE/api/plugins/$PLUGIN_ID")"
BODY_HTTP="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
# POST probe (informational): POST /api/plugins {action:"refresh"} is the only
# POST on the plugins collection (app/api/plugins/route.ts:6). No POST exists
# on /api/plugins/[id] (PUT only), so do not invent one.
CODE_POST="$(http_code -X POST \
	-H "Host: $ALLOWED_HOST" \
	-H "Origin: https://${ALLOWED_HOST}" \
	-H 'Sec-Fetch-Site: same-origin' \
	-H 'X-Forwarded-Proto: https' \
	-H 'Content-Type: application/json' \
	--data '{"action":"refresh"}' \
	"$BASE/api/plugins")"
if [ "$CODE_HTTPS" = "200" ] || [ "$CODE_HTTP" = "200" ]; then
	WRITE_SUCCEEDED=1
fi
note "PUT $PLUGIN_ID enabled:false https+XFP=https -> $CODE_HTTPS ($BODY_HTTPS)"
note "PUT $PLUGIN_ID enabled:false http+XFP=http (control) -> $CODE_HTTP"
note "POST /api/plugins refresh https+XFP=https (info only) -> $CODE_POST"
if [ "$CODE_HTTPS" = "200" ] || [ "$CODE_HTTP" = "200" ] || \
	[ "$CODE_HTTPS" = "400" ] || [ "$CODE_HTTP" = "400" ]; then
	if [ "$CODE_HTTPS" = "403" ] && [ "$CODE_HTTP" = "200" ]; then
		PIN_NEEDED=1
		pass 4 "origin matrix: http control 200 (gate passed); https 403 = pin needed (app must trust X-Forwarded-Proto behind TLS terminator, or set request URL protocol accordingly)"
	else
		pass 4 "origin matrix: https=$CODE_HTTPS http=$CODE_HTTP (200/400 = gate passed)"
	fi
elif [ "$CODE_HTTPS" = "403" ] && [ "$CODE_HTTP" = "403" ]; then
	PIN_NEEDED=1
	pass 4 "origin matrix: https=403 http=403 = pin needed (cross-site refusal, not hard-failed per spec; a forwarded-proto/origin pin is required in the fork)"
	note "https body: $BODY_HTTPS"
else
	fail 4 "origin matrix: https=$CODE_HTTPS http=$CODE_HTTP (want 200/400, or 403=pin-needed); https body: $BODY_HTTPS | http body: $BODY_HTTP"
fi

# --- Gate 5: SSE ----------------------------------------------------------
# GET /api/events is a never-ending stream (events-stream.ts); idle servers
# only emit ": ping" every 25s. Run curl in background, poll its output file
# for the first frame, then stop it. curl's --max-time bounds the whole gate.
SSE_HEADERS="$WORK_TMP/sse.headers"
SSE_BODY="$WORK_TMP/sse.body"
: >"$SSE_BODY"
curl -sS -N --max-time "$SSE_TIMEOUT" -D "$SSE_HEADERS" -o "$SSE_BODY" \
	"$BASE/api/events" >"$WORK_TMP/sse.curl.log" 2>&1 &
SSE_PID=$!
SSE_FOUND=0
SSE_WAITED=0
while [ "$SSE_WAITED" -lt "$SSE_TIMEOUT" ]; do
	if grep -Eq '^(: ping|data:|event:)' "$SSE_BODY" 2>/dev/null; then
		SSE_FOUND=1
		break
	fi
	if ! kill -0 "$SSE_PID" 2>/dev/null; then
		break
	fi
	sleep 1
	SSE_WAITED=$((SSE_WAITED + 1))
done
if kill -0 "$SSE_PID" 2>/dev/null; then
	kill "$SSE_PID" 2>/dev/null || true
fi
wait "$SSE_PID" 2>/dev/null || true
if grep -Eq '^(: ping|data:|event:)' "$SSE_BODY" 2>/dev/null; then
	SSE_FOUND=1
fi
SSE_STATUS="$(head -n 1 "$SSE_HEADERS" 2>/dev/null)"
SSE_CTYPE="$(grep -i '^content-type:' "$SSE_HEADERS" 2>/dev/null | head -n 1)"
SSE_HEAD="$(head -c 200 "$SSE_BODY" 2>/dev/null)"
if [ "$SSE_FOUND" = "1" ] && printf '%s' "$SSE_STATUS" | grep -q ' 200' && \
	printf '%s' "$SSE_CTYPE" | grep -qi 'text/event-stream'; then
	pass 5 "GET /api/events 200 text/event-stream, frame within ${SSE_TIMEOUT}s (status: $SSE_STATUS)"
	note "first bytes: $SSE_HEAD"
else
	fail 5 "SSE no frame/status/type within ${SSE_TIMEOUT}s (status='$SSE_STATUS' ctype='$SSE_CTYPE'); body head: $SSE_HEAD; curl log: $(cat "$WORK_TMP/sse.curl.log" 2>/dev/null)"
fi

# --- Gate 6: Chromium via puppeteer-core ----------------------------------
CHROMIUM_OUT="$(docker exec "$CONTAINER" node -e '
const puppeteer = require("/app/node_modules/puppeteer-core");
(async () => {
  const browser = await puppeteer.launch({
    executablePath: "/usr/bin/chromium",
    args: ["--no-sandbox", "--disable-dev-shm-usage"],
  });
  try {
    const page = await browser.newPage();
    const v = await page.evaluate(() => 1 + 1);
    console.log("evaluate(1+1)=" + v);
    if (v !== 2) process.exit(2);
  } finally {
    await browser.close();
  }
})().catch((e) => { console.error(e && e.stack || e); process.exit(1); });
' 2>&1)"
CHROMIUM_ST=$?
if [ "$CHROMIUM_ST" = "0" ] && printf '%s\n' "$CHROMIUM_OUT" | grep -q 'evaluate(1+1)=2'; then
	pass 6 "puppeteer-core + /usr/bin/chromium --no-sandbox --disable-dev-shm-usage evaluate(1+1)=2"
else
	fail 6 "chromium launch/evaluate failed (exit=$CHROMIUM_ST): $CHROMIUM_OUT"
fi

# --- Gate 7: sherpa require, python3, node >= 26 --------------------------
GATE7_OK=1
SHERPA_OUT="$(docker exec -w /app "$CONTAINER" node -e 'require("sherpa-onnx-node"); console.log("sherpa-onnx-node require ok")' 2>&1)"
SHERPA_ST=$?
if [ "$SHERPA_ST" != "0" ]; then
	GATE7_OK=0
	note "sherpa require exit=$SHERPA_ST: $SHERPA_OUT"
fi
PYTHON_OUT="$(docker exec "$CONTAINER" python3 --version 2>&1)"
PYTHON_ST=$?
if [ "$PYTHON_ST" != "0" ] || [ -z "$PYTHON_OUT" ]; then
	GATE7_OK=0
	note "python3 --version exit=$PYTHON_ST out='$PYTHON_OUT'"
fi
NODE_VER="$(docker exec "$CONTAINER" node --version 2>&1)"
NODE_ST=$?
NODE_MAJOR="$(printf '%s' "$NODE_VER" | sed 's/^v//; s/\..*//')"
case "$NODE_MAJOR" in
	''|*[!0-9]*) GATE7_OK=0; note "node --version unparsable: '$NODE_VER'" ;;
	*) if [ "$NODE_MAJOR" -lt 26 ]; then GATE7_OK=0; note "node major $NODE_MAJOR < 26 ($NODE_VER)"; fi ;;
esac
if [ "$GATE7_OK" = "1" ]; then
	pass 7 "sherpa-onnx-node require ok; python3: $PYTHON_OUT; node: $NODE_VER (>=26)"
else
	fail 7 "runtime deps: sherpa_exit=$SHERPA_ST python3='$PYTHON_OUT' node='$NODE_VER'"
fi

# --- Gate 8: plugins list — coding-questions present, enabled:false -------
PLUGINS_OUT=""
if PLUGINS_OUT="$(check_plugins_disabled 2>&1)"; then
	pass 8 "GET /api/plugins: $PLUGIN_ID present, enabled:false ($PLUGINS_OUT)"
else
	fail 8 "GET /api/plugins: $PLUGIN_ID missing or enabled!=false ($PLUGINS_OUT)"
fi

# --- Gate 9: secret sweep + persistence across restart --------------------
GATE9_OK=1
# 9 (sweep): auth.json ships at repo root upstream (config.ts AUTH_FILE);
# nothing credential-shaped may be baked into the image under /app.
SWEEP_OUT="$(docker exec "$CONTAINER" sh -c 'find /app -path "*/node_modules" -prune -o \( -name "auth.json*" -o -name "*-credentials.json" \) -print 2>/dev/null' 2>&1)"
SWEEP_ST=$?
if [ "$SWEEP_ST" != "0" ]; then
	GATE9_OK=0
	note "secret sweep find exit=$SWEEP_ST: $SWEEP_OUT"
elif [ -n "$SWEEP_OUT" ]; then
	GATE9_OK=0
	note "secret sweep hits under /app: $SWEEP_OUT"
fi

# 9 (persistence): only meaningful if gate 4's PUT actually wrote (200).
# setEnabled persists synchronously (plugin-host.ts:842) to
# $PLUGINS_STATE (= <LH_DATA_DIR>/plugins-state.json). Restart with the SAME
# volume, then re-check API + state file. No other writes are invented.
if [ "$WRITE_SUCCEEDED" != "1" ]; then
	skip 9 "persistence: no successful PUT in gate 4 (pin-needed or 400), so no write exists to persist; secret sweep $([ "$GATE9_OK" = "1" ] && echo clean || echo FAILED)"
	# Sweep failure alone must still fail the run.
	if [ "$GATE9_OK" != "1" ]; then
		fail 9 "secret sweep failed (see above)"
	fi
else
	docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
	CREATED_CONTAINER=0
	if start_container && wait_ready; then
		PLUGINS_OUT=""
		if PLUGINS_OUT="$(check_plugins_disabled 2>&1)"; then
			note "after restart on same volume: $PLUGINS_OUT"
		else
			GATE9_OK=0
			note "after restart: $PLUGINS_OUT"
		fi
		STATE_OUT="$(docker exec "$CONTAINER" sh -c 'cat "$1"' _ "$PLUGINS_STATE" 2>&1)"
		STATE_ST=$?
		if [ "$STATE_ST" != "0" ]; then
			GATE9_OK=0
			note "state file $PLUGINS_STATE unreadable after restart (exit=$STATE_ST): $STATE_OUT"
		elif printf '%s' "$STATE_OUT" | grep -Eq "\"$PLUGIN_ID\"[[:space:]]*:[[:space:]]*false"; then
			note "state file $PLUGINS_STATE persists \"$PLUGIN_ID\":false"
		else
			GATE9_OK=0
			note "state file $PLUGINS_STATE lacks \"$PLUGIN_ID\":false; content head: $(printf '%s' "$STATE_OUT" | head -c 300)"
		fi
	else
		GATE9_OK=0
		note "restart on same volume failed; logs:"
		dump_logs
	fi
	if [ "$GATE9_OK" = "1" ]; then
		pass 9 "secret sweep clean under /app; restart on same volume keeps $PLUGIN_ID enabled:false (API + $PLUGINS_STATE)"
	else
		fail 9 "secret sweep and/or restart persistence failed (see notes above)"
	fi
fi

# --- Gate 10: read-only rootfs (only when started read-only) --------------
if [ "$LH_SMOKE_READONLY" != "1" ]; then
	skip 10 "read-only rootfs not requested (set LH_SMOKE_READONLY=1 to start --read-only and check touch /app/x fails)"
else
	if docker exec "$CONTAINER" sh -c 'touch /app/x' >/dev/null 2>&1; then
		docker exec "$CONTAINER" rm -f /app/x >/dev/null 2>&1 || true
		fail 10 "touch /app/x SUCCEEDED under --read-only (rootfs writable)"
	else
		pass 10 "touch /app/x fails under --read-only"
	fi
fi

# --- Gate 11: ChatGPT paste-back callback (web sign-in) ---------------------
# POST /api/subscriptions {providerId:"chatgpt",op:"login"} (same-origin +
# x-learnharness-subscriptions: 1) starts a pending sign-in and returns only a
# one-use browserAction path — never the auth.openai.com URL. The pasted
# callback (op:"callback") runs the listener's own state/origin/one-time
# checks: a wrong-state paste is rejected without consuming the attempt and
# without echoing the pasted address in the response or the container logs.
GATE11_OK=1
SENTINEL="lh-smoke-sentinel-9c41wrongstate"
SUBS_HEADERS=(-H "Host: $ALLOWED_HOST" -H "Origin: http://${ALLOWED_HOST}" -H 'Sec-Fetch-Site: same-origin' -H 'X-Forwarded-Proto: http' -H 'x-learnharness-subscriptions: 1' -H 'Content-Type: application/json')

CODE_SUB_LOGIN="$(http_code -X POST "${SUBS_HEADERS[@]}" --data '{"providerId":"chatgpt","op":"login"}' "$BASE/api/subscriptions")"
LOGIN_BODY="$(cat "$WORK_TMP/body" 2>/dev/null)"
BROWSER_ACTION="$(printf '%s' "$LOGIN_BODY" | sed -n 's/.*"browserAction"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
if [ "$CODE_SUB_LOGIN" != "200" ] || ! printf '%s' "$LOGIN_BODY" | grep -Eq '"pending"[[:space:]]*:[[:space:]]*true' || \
	[ -z "$BROWSER_ACTION" ] || printf '%s' "$LOGIN_BODY" | grep -q 'auth.openai.com'; then
	GATE11_OK=0
	note "chatgpt login -> $CODE_SUB_LOGIN browserAction='$BROWSER_ACTION' body: $(printf '%s' "$LOGIN_BODY" | head -c 300)"
else
	note "chatgpt login pending + browserAction present, no auth.openai.com in body"
fi

# Redeem the one-use browserAction (same-origin navigation) and parse the
# provider redirect target: redirect_uri gives the listener origin+path the
# paste must match, state is the expected state. Optional subcheck below;
# without a parse, the wrong-state probe still runs (origin mismatch rejects
# with the same generic error) but the valid-state probe is skipped.
BA_PARSED=0
REDIR_URI=""
EXPECTED_STATE=""
if [ -n "$BROWSER_ACTION" ]; then
	BA_CODE="$(curl -sS -o "$WORK_TMP/body" -D "$WORK_TMP/ba.headers" -w '%{http_code}' --max-time 15 \
		-H "Host: $ALLOWED_HOST" -H 'Sec-Fetch-Site: same-origin' \
		"$BASE$BROWSER_ACTION" 2>"$WORK_TMP/curl.err")" || BA_CODE="000"
	LOCATION="$(grep -i '^location:' "$WORK_TMP/ba.headers" 2>/dev/null | head -n 1 | tr -d '\r' | sed 's/^[^:]*:[[:space:]]*//')"
	REDIR_ENC="$(printf '%s' "$LOCATION" | sed -n 's/.*[?&]redirect_uri=\([^&]*\).*/\1/p')"
	EXPECTED_STATE="$(printf '%s' "$LOCATION" | sed -n 's/.*[?&]state=\([^&]*\).*/\1/p')"
	if [ -n "$REDIR_ENC" ]; then
		REDIR_URI="$(printf '%b' "$(printf '%s' "$REDIR_ENC" | sed 's/%/\\x/g')")"
	fi
	if [ "$BA_CODE" = "303" ] && [ -n "$REDIR_URI" ] && [ -n "$EXPECTED_STATE" ]; then
		BA_PARSED=1
		note "browserAction -> 303; parsed redirect_uri + state from Location (values not printed)"
	else
		note "browserAction redirect parse unavailable (code=$BA_CODE); valid-state subcheck will be skipped"
	fi
fi

WRONG_URL="${REDIR_URI:-http://127.0.0.1:1455/auth/callback}?state=${SENTINEL}&code=${SENTINEL}code"
CODE_WRONG="$(http_code -X POST "${SUBS_HEADERS[@]}" --data "{\"providerId\":\"chatgpt\",\"op\":\"callback\",\"url\":\"$WRONG_URL\"}" "$BASE/api/subscriptions")"
WRONG_BODY="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
if [ "$CODE_WRONG" != "200" ] || ! printf '%s' "$WRONG_BODY" | grep -q 'not from this ChatGPT sign-in' || \
	printf '%s' "$WRONG_BODY" | grep -q "$SENTINEL"; then
	GATE11_OK=0
	note "wrong-state callback -> $CODE_WRONG (want 200 + 'not from this ChatGPT sign-in', no sentinel in body); body: $WRONG_BODY"
else
	note "wrong-state callback -> 200 'not from this ChatGPT sign-in', sentinel absent from body"
fi
if docker logs "$CONTAINER" 2>&1 | grep -q "$SENTINEL"; then
	GATE11_OK=0
	note "sentinel leaked into container logs after wrong-state callback"
fi

OVERSIZE_URL="$(head -c 4097 /dev/zero | tr '\0' 'x')"
for URL_FIELD in "\"$OVERSIZE_URL\"" "7"; do
	CODE_CB="$(http_code -X POST "${SUBS_HEADERS[@]}" --data "{\"providerId\":\"chatgpt\",\"op\":\"callback\",\"url\":$URL_FIELD}" "$BASE/api/subscriptions")"
	CB_BODY="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
	if [ "$CODE_CB" != "200" ] || ! printf '%s' "$CB_BODY" | grep -q 'Unsupported ChatGPT control'; then
		GATE11_OK=0
		note "callback url=${URL_FIELD:0:12}... -> $CODE_CB (want 200 + Unsupported ChatGPT control); body: $CB_BODY"
	fi
done
note "oversize (4097 chars) and non-string callback urls -> Unsupported ChatGPT control"

CODE_BADOP="$(http_code -X POST "${SUBS_HEADERS[@]}" --data '{"providerId":"chatgpt","op":"lh-smoke-bogus"}' "$BASE/api/subscriptions")"
BADOP_BODY="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
if [ "$CODE_BADOP" != "400" ]; then
	GATE11_OK=0
	note "unknown op -> $CODE_BADOP (want 400); body: $BADOP_BODY"
else
	note "unknown op -> 400"
fi

if [ "$BA_PARSED" = "1" ]; then
	VALID_URL="${REDIR_URI}?state=${EXPECTED_STATE}&error=access_denied"
	CODE_VALID="$(http_code -X POST "${SUBS_HEADERS[@]}" --data "{\"providerId\":\"chatgpt\",\"op\":\"callback\",\"url\":\"$VALID_URL\"}" "$BASE/api/subscriptions")"
	VALID_BODY="$(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
	if [ "$CODE_VALID" != "200" ] || ! printf '%s' "$VALID_BODY" | grep -q 'ChatGPT sign-in cancelled'; then
		GATE11_OK=0
		note "valid-state error=access_denied callback -> $CODE_VALID (want 200 + ChatGPT sign-in cancelled); body: $VALID_BODY"
	else
		note "valid-state error=access_denied callback consumed the attempt -> ChatGPT sign-in cancelled"
	fi
else
	note "valid-state error=access_denied subcheck skipped (browserAction redirect parse unavailable)"
fi

CODE_CANCEL="$(http_code -X POST "${SUBS_HEADERS[@]}" --data '{"providerId":"chatgpt","op":"cancel"}' "$BASE/api/subscriptions")"
note "cleanup cancel -> $CODE_CANCEL"
if [ "$CODE_CANCEL" != "200" ]; then
	GATE11_OK=0
	note "cleanup cancel body: $(head -c 300 "$WORK_TMP/body" 2>/dev/null)"
fi

if [ "$GATE11_OK" = "1" ]; then
	pass 11 "chatgpt paste-back: login pending + browserAction (no auth.openai.com in body), wrong-state rejected with no sentinel in body/logs, oversize/non-string Unsupported, unknown op 400, cleanup cancel"
else
	fail 11 "chatgpt paste-back subcheck(s) failed (see notes above)"
fi

summary_and_exit
