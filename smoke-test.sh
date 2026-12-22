#!/usr/bin/env bash
# Container smoke checks per smoke-test-plan.md. Synthetic fixture only;
# no live CDN. Usage: ./smoke-test.sh [base_url]
set -euo pipefail
BASE="${1:-http://localhost:8000}"
echo "== health =="; curl -fsS "$BASE/v1/health"; echo
echo "== features =="; curl -fsS "$BASE/v1/features" | head -c 400; echo
echo "== unknown team (expect 404) =="
code=$(curl -s -o /tmp/err.json -w '%{http_code}' "$BASE/v1/teams/XXX/road-trip?from=2026-10-21&days=14")
cat /tmp/err.json; echo; test "$code" = "404"
echo "== road-trip (fixture season) =="
curl -fsS -D - "$BASE/v1/teams/BOS/road-trip?from=2026-10-21&days=14" -o /tmp/rt.json | grep -iE 'etag|cache-control|x-request-id'
head -c 600 /tmp/rt.json; echo
echo "SMOKE OK"
