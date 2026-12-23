#!/usr/bin/env bash
# Smoke-test dispatch against a running Sock Shop: orders are handed to shipping only after the cancellation
# window, and a cancelled order is never shipped.
#
#   ./dispatch-smoke-test.sh http://localhost
#
# Expects the local shop's short window (docker-compose.local-coupons.yml: DISPATCH_WINDOW_SECONDS=120,
# DISPATCH_INTERVAL_MS=15000); waits up to 4 minutes. Logs in as user/password, places two orders of
# "Colourful" socks, cancels one, and leaves the cart empty.
set -u

BASE="${1:-http://localhost}"
JAR="$(mktemp -t sockshop-cookies.XXXXXX)"
trap 'rm -f "$JAR"' EXIT

COLOURFUL="3395a43e-2d88-40de-b95f-e00e1502085b"
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

req() {
  local method="$1" path="$2" data="${3:-}" out
  if [ -n "$data" ]; then
    out=$(curl -s --path-as-is -m 30 -b "$JAR" -c "$JAR" -X "$method" -H 'Content-Type: application/json' \
          --data "$data" -w $'\n%{http_code}' "$BASE$path")
  else
    out=$(curl -s --path-as-is -m 30 -b "$JAR" -c "$JAR" -X "$method" -w $'\n%{http_code}' "$BASE$path")
  fi
  STATUS="${out##*$'\n'}"
  BODY="${out%$'\n'*}"
}

field() { printf '%s' "$BODY" | tr -d '\n' | grep -o "\"$1\" *: *[^,}]*" | head -1 | sed 's/^[^:]*: *//' | tr -d ' "'; }

# The order's shipment (as compact text), or empty when it has none. Handles compact and pretty-printed JSON.
# (Spring Data REST doesn't expose the nested shipment's id in /orders/<id>, only its name.)
shipment_id() { printf '%s' "$BODY" | tr -d '\n' | grep -o '"shipment" *: *{[^}]*}' | head -1 | sed 's/"shipment" *: *//' | tr -d ' '; }

expect_status() {
  if [ "$STATUS" = "$1" ]; then pass "$2 (HTTP $STATUS)"; else fail "$2: expected HTTP $1, got $STATUS: $(printf '%s' "$BODY" | head -c 300)"; fi
}

expect_field() {
  local got; got="$(field "$1")"
  if [ "$got" = "$2" ]; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
}

echo "== Dispatch smoke test against $BASE"

STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"
for i in $(seq 1 60); do
  req GET /membership
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
if [ "$STATUS" = "200" ]; then pass "orders service is up"; else
  fail "orders service not answering after 5 minutes (last HTTP $STATUS)"; echo "== $FAILS check(s) FAILED"; exit 1
fi
req DELETE /membership
req DELETE /cart

# --- 1. Checkout no longer ships -----------------------------------------------------------------
req POST /cart "{\"id\":\"$COLOURFUL\"}"
expect_status 201 "add Colourful to the basket"
req POST /orders '{}'
expect_status 201 "place order A"
ORDER_A=$(field id)
expect_field status PLACED "order A"
if [ -z "$(shipment_id)" ]; then pass "order A has no shipment yet"; else fail "order A was shipped at checkout: $(shipment_id)"; fi

req POST /orders '{}'   # the basket still holds Colourful
expect_status 201 "place order B"
ORDER_B=$(field id)
if [ -z "$(shipment_id)" ]; then pass "order B has no shipment yet"; else fail "order B was shipped at checkout"; fi

# --- 2. Cancel B inside the window ---------------------------------------------------------------
req POST "/orders/$ORDER_B/cancel" '{}'
expect_status 200 "cancel order B within the window"
expect_field status CANCELLED "order B"

# --- 3. A is dispatched after the window -----------------------------------------------------------
echo "   waiting for order A to be dispatched (window 2 minutes, checked every 15 s)..."
# Dispatch claims the order (Shipped) a moment before shipping answers and the shipment is saved, so wait for both.
for i in $(seq 1 48); do
  req GET "/orders/$ORDER_A"
  if [ "$(field status)" = "SHIPPED" ] && [ -n "$(shipment_id)" ]; then break; fi
  sleep 5
done
expect_field status SHIPPED "order A after the window"
if [ -n "$(shipment_id)" ]; then pass "order A was handed to shipping (shipment $(shipment_id))"; else
  fail "order A is Shipped but has no shipment: $(printf '%s' "$BODY" | tr -d '\n' | grep -o '"shipment"[^}]*}' | head -1)"
fi

req POST "/orders/$ORDER_A/cancel" '{}'
expect_status 409 "a dispatched order can no longer be cancelled"

# --- 4. B never ships ------------------------------------------------------------------------------
req GET "/orders/$ORDER_B"
expect_field status CANCELLED "order B after the window"
if [ -z "$(shipment_id)" ]; then pass "cancelled order B was never handed to shipping"; else fail "cancelled order B has shipment $(shipment_id)"; fi

req DELETE /cart

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL DISPATCH CHECKS PASSED"
  exit 0
fi
echo "== $FAILS check(s) FAILED"
exit 1
