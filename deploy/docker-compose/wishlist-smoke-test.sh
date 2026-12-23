#!/usr/bin/env bash
# Smoke-test the wishlist against a running Sock Shop (through the edge router / front-end).
#
#   ./wishlist-smoke-test.sh http://localhost
#
# Needs: bash, curl. Logs in as the seeded shopper user/password and checks that:
#   - the product page, wishlist page and account menu are the new versions;
#   - logged-out shoppers are refused (401);
#   - saving is idempotent, unknown socks are refused (404), bad ids (400) and form posts (415) too;
#   - moving a sock puts exactly one more in the basket and takes it off the wishlist;
#   - a sold-out sock stays on the wishlist, shown unavailable, and can't be moved (409) (SKIP if none is sold out);
#   - simultaneous saves never duplicate an entry or lose one (the carts race fix, against the real Mongo).
# Leaves things as it found them: the shopper's basket quantity is put back and the test socks are
# taken off the wishlist. Places no orders and changes no stock.
set -u

BASE="${1:-http://localhost}"
JAR="$(mktemp -t sockshop-cookies.XXXXXX)"
trap 'rm -f "$JAR"' EXIT

COLOURFUL="3395a43e-2d88-40de-b95f-e00e1502085b"   # "Colourful" socks
NERD_LEG="a0a4f044-b040-410d-8ead-4de0446aec7e"    # "Nerd leg" socks
HOLY="03fef6ac-1896-4ce8-bd69-b798f85c6e0b"        # "Holy" socks
UNKNOWN="00000000-0000-0000-0000-000000000000"
FAILS=0
STATUS=""
BODY=""

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
skip() { echo "SKIP: $*"; }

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

expect_status() { # expect_status WANT LABEL
  if [ "$STATUS" = "$1" ]; then pass "$2 (HTTP $STATUS)"; else fail "$2: expected HTTP $1, got $STATUS: $(printf '%s' "$BODY" | head -c 300)"; fi
}

# objects -> BODY's JSON objects, one per line (flat objects; arrays of strings inside are fine)
objects() { printf '%s' "$BODY" | tr -d '\n' | tr '}' '\n'; }

# on_wishlist ID -> the wishlist object for ID ("" when not on it); calls GET /wishlist
on_wishlist() { req GET /wishlist; objects | grep "\"id\" *: *\"$1\"" | head -1; }

# count_on_wishlist ID -> how many entries for ID
count_on_wishlist() { req GET /wishlist; objects | grep -c "\"id\" *: *\"$1\""; }

# in_basket ID -> quantity of ID in the shopper's basket (0 when absent)
in_basket() {
  req GET /cart
  local q; q=$(objects | grep "\"itemId\" *: *\"$1\"" | grep -o '"quantity" *: *[0-9]*' | head -1 | grep -o '[0-9]*$')
  echo "${q:-0}"
}

page_has() { # page_has PATH TEXT LABEL
  if curl -s -m 10 "$BASE$1" | grep -q -- "$2"; then pass "$3"; else fail "$3 ($1 has no '$2')"; fi
}

echo "== Wishlist smoke test against $BASE"

# --- 0. Shop is up and serving the new pages --------------------------------------------------
for i in $(seq 1 60); do
  if curl -s -m 5 "$BASE/js/client.js" | grep -q 'addToWishlist'; then break; fi
  sleep 5
done
page_has /js/client.js 'moveWishlistItemToCart' "client.js has the wishlist helpers"
page_has /detail.html 'id="buttonWishlist"' "product page has a working Add to wishlist button"
page_has /customer-wishlist.html 'id="wishlistItems"' "wishlist page is the live version"
if curl -s -m 10 "$BASE/customer-orders.html" | grep -qE '^ *<a href="customer-wishlist.html">'; then
  pass "account menu links to the wishlist"
else
  fail "customer-orders.html has no (uncommented) wishlist link"
fi

# --- 1. Logged-out shoppers are refused --------------------------------------------------------
STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' "$BASE/wishlist")
expect_status 401 "wishlist refused when logged out"
STATUS=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
         --data "{\"id\":\"$COLOURFUL\"}" "$BASE/wishlist")
expect_status 401 "saving refused when logged out"

# --- 2. Log in and wait for carts (slow JVM start under emulation) ----------------------------
STATUS=$(curl -s -m 30 -b "$JAR" -c "$JAR" -u user:password -o /dev/null -w '%{http_code}' "$BASE/login")
expect_status 200 "login as user"
for i in $(seq 1 60); do
  req GET /wishlist
  if [ "$STATUS" = "200" ]; then break; fi
  sleep 5
done
if [ "$STATUS" = "200" ]; then pass "carts answers wishlist requests"; else
  fail "carts not answering wishlist requests after 5 minutes (last HTTP $STATUS: $BODY)"
  echo "== $FAILS check(s) FAILED"; exit 1
fi

# Start clean: the test socks off the wishlist (left over from an interrupted run).
for id in "$COLOURFUL" "$NERD_LEG" "$HOLY"; do req DELETE "/wishlist/$id"; done

# A sock with at least 2 in stock, to move; and a sold-out one, if any.
req GET '/catalogue?size=200'
MOVABLE=$(objects | grep -E '"count" *: *([2-9]|[1-9][0-9]+)' | grep -o '"id" *: *"[^"]*"' | head -1 | grep -o '[0-9a-f-]\{36\}')
SOLD_OUT=$(objects | grep -E '"count" *: *0( |,|$)' | grep -o '"id" *: *"[^"]*"' | head -1 | grep -o '[0-9a-f-]\{36\}')
MOVABLE="${MOVABLE:-$COLOURFUL}"

# --- 3. Save, idempotently; bad input refused --------------------------------------------------
req DELETE "/wishlist/$MOVABLE"
req POST /wishlist "{\"id\":\"$MOVABLE\"}"
expect_status 201 "save a sock"
req POST /wishlist "{\"id\":\"$MOVABLE\"}"
expect_status 200 "saving it again is harmless"
if [ "$(count_on_wishlist "$MOVABLE")" = "1" ]; then pass "saved once, listed once"; else fail "sock listed $(count_on_wishlist "$MOVABLE") times"; fi
if on_wishlist "$MOVABLE" | grep -q '"available" *: *true'; then pass "saved sock shown as available"; else fail "saved sock: $(on_wishlist "$MOVABLE")"; fi

req POST /wishlist "{\"id\":\"$UNKNOWN\"}"
expect_status 404 "unknown sock refused"
req POST /wishlist '{"id":"../carts/someone-else"}'
expect_status 400 "malformed id refused"
STATUS=$(curl -s -m 30 -b "$JAR" -o /dev/null -w '%{http_code}' -X POST --data "id=$MOVABLE" "$BASE/wishlist")
expect_status 415 "form post (what a cross-site form can send) refused"

# --- 4. Move to the basket: one more in the basket, off the wishlist --------------------------
BASKET_BEFORE=$(in_basket "$MOVABLE")
req POST "/wishlist/$MOVABLE/move" '{}'
expect_status 201 "move to basket"
if printf '%s' "$BODY" | grep -q '"removedFromWishlist" *: *true'; then pass "move took it off the wishlist"; else fail "move reply: $BODY"; fi
BASKET_AFTER=$(in_basket "$MOVABLE")
if [ "$BASKET_AFTER" -eq $((BASKET_BEFORE + 1)) ]; then pass "basket went $BASKET_BEFORE -> $BASKET_AFTER"; else fail "basket went $BASKET_BEFORE -> $BASKET_AFTER (expected +1)"; fi
if [ -z "$(on_wishlist "$MOVABLE")" ]; then pass "moved sock no longer on the wishlist"; else fail "moved sock still listed"; fi

# Put the basket back as it was.
if [ "$BASKET_BEFORE" -eq 0 ]; then
  req DELETE "/cart/$MOVABLE"
else
  req POST /cart/update "{\"id\":\"$MOVABLE\",\"quantity\":$BASKET_BEFORE}"
fi
if [ "$(in_basket "$MOVABLE")" -eq "$BASKET_BEFORE" ]; then pass "basket restored to $BASKET_BEFORE"; else fail "basket not restored: $(in_basket "$MOVABLE")"; fi

# --- 5. A sold-out sock stays on the wishlist and can't be moved ------------------------------
if [ -n "$SOLD_OUT" ]; then
  req DELETE "/wishlist/$SOLD_OUT"
  req POST /wishlist "{\"id\":\"$SOLD_OUT\"}"
  expect_status 201 "a sold-out sock can be saved"
  if on_wishlist "$SOLD_OUT" | grep -q '"reason" *: *"Out of stock"'; then pass "sold-out sock shown as Out of stock"; else fail "sold-out sock: $(on_wishlist "$SOLD_OUT")"; fi
  BASKET_BEFORE=$(in_basket "$SOLD_OUT")
  req POST "/wishlist/$SOLD_OUT/move" '{}'
  expect_status 409 "moving a sold-out sock refused"
  if [ -n "$(on_wishlist "$SOLD_OUT")" ]; then pass "refused sock still on the wishlist"; else fail "refused sock was taken off the wishlist"; fi
  if [ "$(in_basket "$SOLD_OUT")" -eq "$BASKET_BEFORE" ]; then pass "basket unchanged by the refused move"; else fail "basket changed by a refused move"; fi
  req DELETE "/wishlist/$SOLD_OUT"
  expect_status 202 "remove the sold-out sock"
else
  skip "no sold-out sock in the catalogue right now: sold-out handling not exercised"
fi

# --- 6. Simultaneous saves (the carts race fix, against the real Mongo) -----------------------
for id in "$COLOURFUL" "$NERD_LEG" "$HOLY"; do req DELETE "/wishlist/$id"; done
for i in 1 2 3 4 5; do
  curl -s -m 30 -b "$JAR" -o /dev/null -X POST -H 'Content-Type: application/json' \
       --data "{\"id\":\"$NERD_LEG\"}" "$BASE/wishlist" &
done
wait
if [ "$(count_on_wishlist "$NERD_LEG")" = "1" ]; then pass "5 simultaneous saves of one sock -> 1 entry"; else fail "5 simultaneous saves -> $(count_on_wishlist "$NERD_LEG") entries"; fi

req DELETE "/wishlist/$NERD_LEG"
for id in "$COLOURFUL" "$NERD_LEG" "$HOLY"; do
  curl -s -m 30 -b "$JAR" -o /dev/null -X POST -H 'Content-Type: application/json' \
       --data "{\"id\":\"$id\"}" "$BASE/wishlist" &
done
wait
KEPT=0
req GET /wishlist
for id in "$COLOURFUL" "$NERD_LEG" "$HOLY"; do
  if objects | grep -q "\"id\" *: *\"$id\""; then KEPT=$((KEPT + 1)); fi
done
if [ "$KEPT" -eq 3 ]; then pass "3 simultaneous saves of different socks -> all 3 kept"; else fail "3 simultaneous saves -> only $KEPT kept"; fi

# --- 7. Remove, and leave the wishlist as we found it -----------------------------------------
for id in "$COLOURFUL" "$NERD_LEG" "$HOLY"; do
  req DELETE "/wishlist/$id"
  expect_status 202 "remove $id"
done
LEFT=0
for id in "$COLOURFUL" "$NERD_LEG" "$HOLY" "$MOVABLE"; do
  if [ -n "$(on_wishlist "$id")" ]; then LEFT=$((LEFT + 1)); fi
done
if [ "$LEFT" -eq 0 ]; then pass "test socks all off the wishlist"; else fail "$LEFT test sock(s) left on the wishlist"; fi

if [ "$FAILS" -eq 0 ]; then
  echo "== ALL WISHLIST CHECKS PASSED"
  exit 0
fi
echo "== $FAILS check(s) FAILED"
exit 1
