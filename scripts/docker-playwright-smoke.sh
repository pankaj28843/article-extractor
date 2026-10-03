#!/usr/bin/env bash
set -euo pipefail

image=${1:-article-extractor:test}
container="article-extractor-smoke-$$"
browser="${container}-browser"
mode=${2:-standalone}
cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then
        docker logs --tail 50 "$container" >&2 || true
    fi
    docker rm -f "$container" >/dev/null 2>&1 || true
    docker rm -f "$browser" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# No --init: the image itself must reap orphaned browser processes.
options=()
if [ "$mode" = cdp ]; then
    docker run -d --name "$browser" --cpus 1 \
        --health-cmd 'curl -fsS http://localhost:9222/json/version || exit 1' \
        --health-interval 1s --health-start-period 1s "$image" \
        uv run --no-sync python -c '
import asyncio, signal
from playwright.async_api import async_playwright
async def main():
    stopped = asyncio.Event()
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, stopped.set)
    async with async_playwright() as driver:
        browser = await driver.chromium.launch(args=["--remote-debugging-port=9222", "--remote-debugging-address=127.0.0.1", "--disable-gpu", "--disable-dev-shm-usage", "--no-sandbox"])
        try:
            await stopped.wait()
        finally:
            await browser.close()
asyncio.run(main())' >/dev/null
    for attempt in $(seq 1 60); do
        if [ "$(docker inspect -f '{{.State.Health.Status}}' "$browser")" = healthy ]; then
            break
        fi
        sleep 1
    done
    test "$(docker inspect -f '{{.State.Health.Status}}' "$browser")" = healthy
    options=(--network "container:$browser" -e ARTICLE_EXTRACTOR_CDP_ENDPOINT=http://localhost:9222)
elif [ "$mode" != standalone ]; then
    echo 'Usage: docker-playwright-smoke.sh IMAGE [standalone|cdp]' >&2
    exit 2
fi
docker run -d --name "$container" --cpus 2 \
    "${options[@]}" \
    --health-interval 1s --health-start-period 1s \
    -e PORT=3100 -e WEB_CONCURRENCY=2 "$image" >/dev/null
for attempt in $(seq 1 60); do
    if [ "$(docker inspect -f '{{.State.Health.Status}}' "$container")" = healthy ]; then
        break
    fi
    sleep 1
done
test "$(docker inspect -f '{{.State.Health.Status}}' "$container")" = healthy

docker exec -i -e SMOKE_MODE="$mode" "$container" uv run --no-sync python - <<'PY'
import os
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

import httpx

assert Path('/proc/1/comm').read_text().strip() == 'tini'

class Handler(BaseHTTPRequestHandler):
    cookies = []

    def do_GET(self):
        if self.path.startswith('/article'):
            self.cookies.append(self.headers.get('Cookie'))
        body = ('<html><head><title>Process cleanup</title></head><body><article>'
                '<h1>Process cleanup</h1>' + '<p>Reliable browser extraction preserves '
                'article content and closes resources after every request. Readers '
                'need useful information without leaving abandoned processes behind. '
                'This document exercises the complete extraction service.</p>' * 15
                + '</article></body></html>').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Set-Cookie', 'extraction=previous; Path=/')
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass

server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
Thread(target=server.serve_forever, daemon=True).start()
try:
    with httpx.Client(timeout=60, trust_env=False) as client:
        if os.environ['SMOKE_MODE'] == 'cdp':
            browser_id = client.get('http://localhost:9222/json/version').json()['webSocketDebuggerUrl']
        started = time.monotonic()
        for run in range(5):
            response = client.post('http://127.0.0.1:3100/', json={
                'url': f'http://127.0.0.1:{server.server_port}/article?run={run}',
                'prefer_playwright': True,
            })
            response.raise_for_status()
            assert response.json()['success'], response.text
            assert response.json()['word_count'] > 100
        print(f'Five extractions: {time.monotonic() - started:.2f}s')
        assert len(Handler.cookies) == 5 and not any(Handler.cookies), Handler.cookies
        if os.environ['SMOKE_MODE'] == 'cdp':
            assert client.get('http://localhost:9222/json/version').json()['webSocketDebuggerUrl'] == browser_id
            assert not client.get('http://localhost:9222/json/list').json(), 'Leaked browser tabs'

    # Deliberately orphan grandchildren, as Chromium does during shutdown.
    subprocess.run([sys.executable, '-c', '''
import os, time
for _ in range(20):
    child = os.fork()
    if child == 0:
        if os.fork() == 0:
            time.sleep(0.1)
            os._exit(0)
        os._exit(0)
    os.waitpid(child, 0)
'''], check=True)

    def zombies():
        found = []
        for entry in Path('/proc').iterdir():
            if entry.name.isdigit():
                try:
                    stat = (entry / 'stat').read_text()
                except FileNotFoundError:
                    continue
                if stat[stat.rfind(')') + 2:].split()[0] == 'Z':
                    found.append(entry.name)
        return found

    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        time.sleep(0.1)
        if not zombies():
            break
    assert not zombies(), f'Unreaped processes: {zombies()}'
    print('PASS: alternate-port health, five browser extractions, twenty orphaned children, zero zombies')
finally:
    server.shutdown()
    server.server_close()
PY

docker stop --timeout 15 "$container" >/dev/null
test "$(docker inspect -f '{{.State.ExitCode}}' "$container")" = 0
echo 'PASS: graceful container shutdown'
if [ "$mode" = cdp ]; then
    test "$(docker inspect -f '{{.State.Running}}' "$browser")" = true
    docker stop --timeout 15 "$browser" >/dev/null
    test "$(docker inspect -f '{{.State.ExitCode}}' "$browser")" = 0
    echo 'PASS: borrowed browser survives client shutdown and stops gracefully'
fi
