#!/usr/bin/env bash
# Smoke-test inventory against a running Sock Shop (through the edge router / front-end).
#
#   ./inventory-smoke-test.sh http://localhost
#
# Needs: bash, curl, awk. Logs in as the seeded shopper user/password and uses "Holy" socks, which the
# catalogue seeds with 1 in stock: buys the last pair, checks it sells out everywhere, cancels the order and
# checks the stock comes back. Leaves stock, membership (off) and the cart as it found them.
set -u

BASE="${1:-http://localhost}"
JAR="$(mktemp -t sockshop-cookies.XXXXXX)"
trap 'rm -f "$JAR"' EXIT

HOLY="03fef6ac-1896-4ce8-bd69-b798f85c6e0b"   # "Holy" socks, $99.99, seeded stock 1
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

# req METHOD PATH [JSON]  -> sets STATUS and BODY, using the shopper's cookie jar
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

# field NAME -> first JSON scalar for "NAME" in BODY (strings unquoted); handles pretty-printed HAL too
field() { printf '%s' "$BODY" | tr -d '\n' | grep -o "\"$1\" *: *[^,}]*" | head -1 | sed 's/^[^:]*: *//' | tr -d ' "'; }

expect_status() { # expect_status WANT LABEL
  if [ "$STATUS" = "$1" ]; then pass "$2 (HTTP $STATUS)"; else fail "$2: expected HTTP $1, got $STATUS: $(printf '%s' "$BODY" | head -c 300)"; fi
}

expect_field() { # expect_field NAME WANT LABEL
  local got; got="$(field "$1")"
  if [ "$got" = "$2" ]; then pass "$3: $1=$got"; else fail "$3: expected $1=$2, got '$got'"; fi
}

expect_message() { # expect_message TEXT LABEL
  if printf '%s' "$BODY" | grep -qF "$1"; then pass "$2: \"$1\""; else fail "$2: expected \"$1\" in $(printf '%s' "$BODY" | head -c 300)"; fi
}

holy_stock() { req GET "/catalogue/$HOLY"; field count; }

# Must be called directly (not in $(...)) so STATUS/BODY stay visible; sets ORDER_COUNT.
count_orders() { req GET /orders; ORDER_COUNT=$(printf '%s' "$BODY" | grep -o '"customerId"' | wc -l | tr -d ' '); }

echo "== Inventory smoke test against $BASE"

# --- 0. New pages are served ------------------------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/js/client.js" | grep -q 'showStock'; then break; fi
  sleep 5
done
if curl -s -m 10 "$BASE/js/client.js" | grep -q 'showStock'; then pass "client.js shows stock"; else fail "client.js is the old version (old front-end image or shop down)"; fi
if curl -s -m 10 "$BASE/category.html" | grep -q 'data-stock'; then pass "catalogue shows stock"; else fail "category.html has no stock labels"; fi
if curl -s -m 10 "$BASE/detail.html" | grep -q 'stockStatus'; then pass "product page shows stock"; else fail "detail.html has no stock label"; fi
if curl -s -m 10 "$BASE/customer-order.html" | grep -q 'cancelOrderButton'; then pass "order page has a Cancel order button"; else fail "customer-order.html has no Cancel order button"; fi

# --- 1. Log in; wait for orders and the new catalogue -------------------------------------------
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
# Payment declines anything over $100. As a Premium member Holy costs $99.99 - $10.00 = $89.99 with free
# shipping, so it can be bought; membership is cancelled again at the end.
req POST /membership
req DELETE /cart

START=$(holy_stock)
if [ "$START" = "1" ]; then pass "Holy has 1 in stock"; else
  fail "expected Holy to have 1 in stock (the seed value), found '$START'; recreate catalogue-db or cancel the order that took it"
  echo "== $FAILS check(s) FAILED"; exit 1
fi

# --- 2. The basket can't hold more than the stock ---------------------------------------------
req POST /cart "{\"id\":\"$HOLY\"}"
expect_status 201 "add the last Holy to the basket"
req POST /cart "{\"id\":\"$HOLY\"}"
expect_status 409 "adding a second Holy is refused"
expect_message "Only 1 of Holy left." "refusal names the stock left"
req POST /cart/update "{\"id\":\"$HOLY\",\"quantity\":2}"
expect_status 409 "updating Holy to 2 is refused"

# --- 3. Buying the last pair takes it out of stock ---------------------------------------------
req POST /orders '{}'
expect_status 201 "order the last Holy"
expect_field status PLACED "new order"
ORDER_ID=$(field id)
if [ "$(holy_stock)" = "0" ]; then pass "Holy stock is now 0"; else fail "Holy stock after the order: $(field count)"; fi
req GET "/orders/$ORDER_ID"
expect_field status PLACED "order detail"

# --- 4. Sold out everywhere --------------------------------------------------------------------
req POST /cart "{\"id\":\"$HOLY\"}"
expect_status 409 "adding Holy when sold out is refused"
expect_message "Holy is out of stock." "sold-out message"

count_orders; BEFORE=$ORDER_COUNT
req POST /orders '{}'   # the basket still holds the Holy bought above
expect_status 406 "checking out a sold-out Holy is refused"
expect_message "Holy is out of stock." "checkout names the sold-out sock"
count_orders; AFTER=$ORDER_COUNT
if [ "$AFTER" -eq "$BEFORE" ]; then pass "no order created for the sold-out basket"; else fail "order count changed $BEFORE -> $AFTER"; fi

# --- 5. Cancelling puts the stock back, once ---------------------------------------------------
req POST "/orders/$ORDER_ID/cancel" '{}'
expect_status 200 "cancel the order"
expect_field status CANCELLED "cancelled order"
expect_field stockRestored true "cancelled order"
if [ "$(holy_stock)" = "1" ]; then pass "Holy stock is back to 1"; else fail "Holy stock after cancelling: $(field count)"; fi

req POST "/orders/$ORDER_ID/cancel" '{}'
expect_status 409 "cancelling twice is refused"
expect_message "already been cancelled" "second cancel says why"
if [ "$(holy_stock)" = "1" ]; then pass "Holy stock not restored twice"; else fail "Holy stock after the second cancel: $(field count)"; fi

req GET "/orders/$ORDER_ID"
expect_field status CANCELLED "order detail after cancelling"

req POST "/orders/000000000000000000000000/cancel" '{}'
expect_status 404 "cancelling an unknown order"
req POST "/orders/not-an-id/cancel" '{}'
expect_status 404 "cancelling a malformed order id"

# An order from before statuses existed counts as shipped and can't be cancelled.
req GET /orders
LEGACY=""
for id in $(printf '%s' "$BODY" | grep -o '"href":"[^"]*/orders/[0-9a-f]\{24\}"' | grep -o '[0-9a-f]\{24\}' | uniq); do
  req GET "/orders/$id"
  # Old orders read back with "status" : null (or without the field).
  if [ -z "$(field status)" ] || [ "$(field status)" = "null" ]; then LEGACY="$id"; break; fi
done
if [ -n "$LEGACY" ]; then
  req POST "/orders/$LEGACY/cancel" '{}'
  expect_status 409 "an order from before statuses existed can't be cancelled"
  expect_message "already shipped" "legacy order counts as shipped"
else
  echo "SKIP: no order from before statuses existed in this shopper's history"
fi

STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data '{}' \
         "$BASE/orders/$ORDER_ID/cancel")
expect_status 401 "cancelling while logged out"

# --- 6. Leave things as we found them ----------------------------------------------------------
req DELETE /cart
req DELETE /membership

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL INVENTORY CHECKS PASSED"
  exit 0
fi
echo "== $FAILS check(s) FAILED"
exit 1
