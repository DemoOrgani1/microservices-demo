#!/usr/bin/env bash
# Smoke-test the security fixes against a running Sock Shop (through the edge router / front-end).
#
#   ./security-smoke-test.sh http://localhost
#
# Needs: bash, curl, docker compose (run from anywhere; it uses this script's directory for compose).
# Logs in as the seeded shopper user/password and places a small order (Nerd leg, $7.99), registers a second
# shopper, and checks:
#   - the second shopper can neither read (404) nor cancel (404) the first shopper's order;
#   - reading an order while logged out is refused (401);
#   - the order page only accepts /orders/<24 hex> from ?order= and renders the address as text;
#   - cancelling with a non-JSON content type is refused (415), and the order is untouched;
#   - the session and logged_in cookies are SameSite=Lax;
#   - the orders service's generic Spring Data REST writes (PUT/PATCH/DELETE /orders/{id}) are gone;
#   - the order holds its stock under a reservation id, and cancelling puts the stock back.
# Cancels its order at the end, so stock is left as it was.
set -u

BASE="${1:-http://localhost}"
HERE="$(cd "$(dirname "$0")" && pwd)"
JAR="$(mktemp -t sockshop-owner.XXXXXX)"
JAR2="$(mktemp -t sockshop-other.XXXXXX)"
HEADERS="$(mktemp -t sockshop-headers.XXXXXX)"
trap 'rm -f "$JAR" "$JAR2" "$HEADERS"' EXIT

NERD="a0a4f044-b040-410d-8ead-4de0446aec7e"   # "Nerd leg" socks, $7.99
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

# req JAR METHOD PATH [JSON]  -> sets STATUS and BODY
req() {
  local jar="$1" method="$2" path="$3" data="${4:-}" out
  if [ -n "$data" ]; then
    out=$(curl -s --path-as-is -m 30 -b "$jar" -c "$jar" -X "$method" -H 'Content-Type: application/json' \
          --data "$data" -w $'\n%{http_code}' "$BASE$path")
  else
    out=$(curl -s --path-as-is -m 30 -b "$jar" -c "$jar" -X "$method" -w $'\n%{http_code}' "$BASE$path")
  fi
  STATUS="${out##*$'\n'}"
  BODY="${out%$'\n'*}"
}

field() { printf '%s' "$BODY" | tr -d '\n' | grep -o "\"$1\" *: *[^,}]*" | head -1 | sed 's/^[^:]*: *//' | tr -d ' "'; }

expect_status() { # expect_status WANT LABEL
  if [ "$STATUS" = "$1" ]; then pass "$2 (HTTP $STATUS)"; else fail "$2: expected HTTP $1, got $STATUS: $(printf '%s' "$BODY" | head -c 300)"; fi
}

expect_field() { # expect_field NAME WANT LABEL
  local got; got="$(field "$1")"
  if [ "$got" = "$2" ]; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
}

nerd_stock() { req "$JAR" GET "/catalogue/$NERD"; field count; }

echo "== Security smoke test against $BASE"

# --- 0. The new front-end is up --------------------------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/customer-order.html" | grep -q 'ORDER_PATH'; then break; fi
  sleep 5
done
PAGE="$(curl -s -m 10 "$BASE/customer-order.html")"
if printf '%s' "$PAGE" | grep -qF 'var ORDER_PATH = /^\/orders\/[0-9a-f]{24}$/;'; then
  pass "order page only accepts /orders/<24 hex> from ?order="
else
  fail "customer-order.html has no ?order= check (old front-end image?)"
fi
if printf '%s' "$PAGE" | grep -q 'addressBlock' && ! printf '%s' "$PAGE" | grep -q "data.address.street + '"; then
  pass "order page renders name and address as text"
else
  fail "customer-order.html still builds the address as HTML"
fi

# --- 1. Log in; both cookies are SameSite=Lax ------------------------------------------------------
STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -D "$HEADERS" -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"
if grep -i '^set-cookie: *logged_in=' "$HEADERS" | grep -qi 'samesite=lax'; then pass "logged_in cookie is SameSite=Lax"; else
  fail "logged_in cookie is not SameSite=Lax: $(grep -i '^set-cookie: *logged_in=' "$HEADERS" | tr -d '\r')"; fi
if grep -i '^set-cookie: *md.sid=' "$HEADERS" | grep -qi 'samesite=lax'; then pass "session cookie is SameSite=Lax"; else
  fail "session cookie is not SameSite=Lax: $(grep -i '^set-cookie: *md.sid=' "$HEADERS" | tr -d '\r')"; fi

for i in $(seq 1 60); do
  req "$JAR" GET /membership
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
if [ "$STATUS" = "200" ]; then pass "orders service is up"; else
  fail "orders service not answering after 5 minutes (last HTTP $STATUS)"; echo "== $FAILS check(s) FAILED"; exit 1
fi

# --- 2. Place a small order --------------------------------------------------------------------------
req "$JAR" DELETE /cart
START=$(nerd_stock)
req "$JAR" POST /cart "{\"id\":\"$NERD\"}"
expect_status 201 "add Nerd leg to the basket"
req "$JAR" POST /orders '{}'
expect_status 201 "place an order"
ORDER_ID=$(field id)
if printf '%s' "$ORDER_ID" | grep -qE '^[0-9a-f]{24}$'; then pass "order id $ORDER_ID"; else
  fail "no order id in: $(printf '%s' "$BODY" | head -c 300)"; echo "== $FAILS check(s) FAILED"; exit 1
fi
RESERVATION=$(field reservationId)
if [ -n "$RESERVATION" ] && [ "$RESERVATION" != "null" ]; then pass "order holds its stock under reservation $RESERVATION"; else
  fail "order has no reservationId (old orders image?)"; fi
AFTER_ORDER=$(nerd_stock)
if [ "$AFTER_ORDER" -eq $((START - 1)) ] 2>/dev/null; then pass "Nerd leg stock $START -> $AFTER_ORDER"; else
  fail "Nerd leg stock after the order: '$AFTER_ORDER' (was '$START')"; fi

req "$JAR" GET "/orders/$ORDER_ID"
expect_status 200 "the owner can read their order"
expect_field status PLACED "owner's view"

# --- 3. Another shopper can't see or cancel it -------------------------------------------------------
OTHER="sectest$$$RANDOM"
req "$JAR2" POST /register "{\"username\":\"$OTHER\",\"password\":\"pw-$RANDOM\",\"email\":\"$OTHER@example.com\",\"firstName\":\"Sec\",\"lastName\":\"Test\"}"
expect_status 200 "register a second shopper ($OTHER)"
req "$JAR2" GET "/orders/$ORDER_ID"
expect_status 404 "another shopper reading the order"
if printf '%s' "$BODY" | grep -q 'street\|longNum\|customerId'; then fail "another shopper got order details: $(printf '%s' "$BODY" | head -c 200)"; else
  pass "no order details leaked to another shopper"; fi
req "$JAR2" POST "/orders/$ORDER_ID/cancel" '{}'
expect_status 404 "another shopper cancelling the order"

# --- 4. Logged out ---------------------------------------------------------------------------------
STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' "$BASE/orders/$ORDER_ID")
expect_status 401 "reading an order while logged out"

# --- 5. Cancel only accepts JSON (no cross-site form posts) ------------------------------------------
STATUS=$(curl -s -m 30 -b "$JAR" -o /dev/null -w '%{http_code}' -X POST \
         -H 'Content-Type: application/x-www-form-urlencoded' --data 'customerId=x' "$BASE/orders/$ORDER_ID/cancel")
expect_status 415 "cancelling with a form post"
STATUS=$(curl -s -m 30 -b "$JAR" -o /dev/null -w '%{http_code}' -X POST \
         -H 'Content-Type: text/plain' --data '{}' "$BASE/orders/$ORDER_ID/cancel")
expect_status 415 "cancelling with text/plain"
req "$JAR" GET "/orders/$ORDER_ID"
expect_field status PLACED "order untouched by the refused cancels and the other shopper"

# --- 6. Spring Data REST writes on orders are gone ---------------------------------------------------
# Called from inside the front-end container, the way any service in the network could reach orders.
orders_call() { # orders_call METHOD -> HTTP status from orders
  (cd "$HERE" && docker compose -f docker-compose.yml -f docker-compose.local-coupons.yml exec -T front-end \
     node -e '
       var http = require("http");
       var body = JSON.stringify({status: "SHIPPED", stockRestored: true, total: 0});
       var req = http.request({host: "orders", port: 80, path: "/orders/" + process.argv[1], method: process.argv[2],
         headers: {"Content-Type": "application/json", "Content-Length": Buffer.byteLength(body)}}, function (res) {
         console.log(process.argv[2] === "OPTIONS" ? "ALLOW " + (res.headers.allow || "") : res.statusCode); res.resume();
       });
       req.on("error", function (e) { console.log("ERR " + e.message); });
       req.end(process.argv[2] === "DELETE" || process.argv[2] === "OPTIONS" ? undefined : body);
     ' "$ORDER_ID" "$1" 2>/dev/null) | tail -1 | tr -d '\r'
}
for method in PATCH PUT DELETE; do
  CODE=$(orders_call "$method")
  case "$CODE" in
    4??) pass "orders $method /orders/{id} is refused (HTTP $CODE)";;
    *)   fail "orders $method /orders/{id} answered '$CODE'";;
  esac
done
# A refused PUT/PATCH can fail on its body before the export check runs, so also ask orders which methods
# it allows on an order: Spring Data REST lists only the exported ones.
ALLOW=$(orders_call OPTIONS)
case "$ALLOW" in
  "ALLOW "*GET*) if printf '%s' "$ALLOW" | grep -qE 'PUT|PATCH|DELETE'; then
                   fail "orders still allows writes on /orders/{id}: $ALLOW"
                 else pass "orders allows only reads on /orders/{id} ($ALLOW)"; fi;;
  *) fail "could not read the allowed methods on /orders/{id}: '$ALLOW'";;
esac
req "$JAR" GET "/orders/$ORDER_ID"
expect_status 200 "order still exists"
expect_field status PLACED "order unchanged by the refused writes"

# --- 7. Clean up: the owner cancels, stock comes back --------------------------------------------------
req "$JAR" POST "/orders/$ORDER_ID/cancel" '{}'
expect_status 200 "the owner cancels"
expect_field stockRestored true "cancelled order"
if [ "$(nerd_stock)" = "$START" ]; then pass "Nerd leg stock back to $START"; else fail "Nerd leg stock after cancelling: $(field count) (was $START)"; fi
req "$JAR" DELETE /cart

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL SECURITY CHECKS PASSED"
else
  echo "== $FAILS check(s) FAILED"
  exit 1
fi
