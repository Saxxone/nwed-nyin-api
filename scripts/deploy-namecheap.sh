#!/bin/bash
# Deploys the API on the Namecheap plan. A cPanel cron job runs a copy of this
# file at ~/deploy-nwed/deploy.sh; it pulls from GitHub, so no server password
# or key is stored anywhere.
#
#   deploy.sh           deploy master if it is new and its tests passed
#   deploy.sh --check   report what it would do; changes nothing in the app
#
# It does nothing until ~/deploy-nwed/enabled exists.
set -uo pipefail

REPO="${REPO:-Saxxone/nwed-nyin-api}"
REPO_URL="${REPO_URL:-https://github.com/$REPO.git}"
APP="${APP:-$HOME/api.nwednyin.org/nwed-nyin-api}"
WORK="${WORK:-$HOME/deploy-nwed}"
NODE_BIN="${NODE_BIN:-/opt/alt/alt-nodejs22/root/usr/bin}"
SITE="${SITE:-https://api.nwednyin.org}"
WAIT="${WAIT:-5}"
BUILD="$WORK/build"
OLD="$WORK/previous"
MODE="${1:-}"

mkdir -p "$WORK"
export PATH="$NODE_BIN:$PATH"
say() { echo "$(date -u '+%F %T') $*"; }
stop() { say "STOPPED: $*"; exit 1; }

exec 9>"$WORK/lock"
flock -n 9 || exit 0
[ "$MODE" = "--check" ] || [ -e "$WORK/enabled" ] || exit 0

new=$(git ls-remote "$REPO_URL" refs/heads/master | cut -f1)
[ -n "$new" ] || stop "GitHub could not be reached"
live=$(cat "$WORK/live-commit" 2>/dev/null || git -C "$APP" rev-parse HEAD) || stop "no app at $APP"

tests_passed() {
  curl -fsS -m 30 "https://api.github.com/repos/$REPO/commits/$1/check-runs?check_name=test" |
    grep -q '"conclusion": *"success"'
}

if [ "$MODE" = "--check" ]; then
  say "live $live, master $new"
  say "node $(node -v 2>&1), npm $(npm -v 2>&1)"
  tests_passed "$new" && say "tests passed" || say "tests not passed"
  [ -f "$APP/.env" ] && say ".env found" || say ".env MISSING"
  [ -e "$WORK/enabled" ] && say "enabled" || say "not enabled"
  exit 0
fi

[ "$new" != "$live" ] || exit 0
# A commit that failed once is not retried; push a new one or delete this file.
[ "$new" != "$(cat "$WORK/failed-commit" 2>/dev/null)" ] || exit 0
tests_passed "$new" || exit 0

fail() { echo "$new" > "$WORK/failed-commit"; stop "$*"; }

say "deploying $new (live: $live)"
rm -rf "$BUILD"
git clone -q "$REPO_URL" "$BUILD" && cd "$BUILD" && git checkout -q "$new" || fail "download failed"
ln -s "$APP/.env" .env
export NODE_OPTIONS=--max-old-space-size=700
SKIP_PRISMA_GENERATE=1 npm ci --no-audit --no-fund || fail "install failed; the live API was not touched"
npm run build || fail "build failed; the live API was not touched"
[ -f dist/src/main.js ] || fail "the build made no dist/src/main.js"
unset NODE_OPTIONS

if ! git cat-file -e "$live" 2>/dev/null || ! git diff --quiet "$live" "$new" -- prisma/migrations; then
  npx --no-install prisma migrate deploy || fail "database update failed; the live code was not touched"
fi

healthy() {
  for _ in 1 2 3 4 5 6 7 8; do
    sleep "$WAIT"
    curl -fsS -m 40 -o /dev/null "$SITE/" &&
      curl -fsS -m 40 -o /dev/null "$SITE/dictionary?page=1" && return 0
  done
  return 1
}
restart() { mkdir -p "$APP/tmp" && touch "$APP/tmp/restart.txt"; }

rm -rf "$OLD" && mkdir -p "$OLD"
swap_ok=1
for d in node_modules dist; do
  mv "$APP/$d" "$OLD/$d" && mv "$BUILD/$d" "$APP/$d" || swap_ok=0
done
restart

if [ $swap_ok = 1 ] && healthy; then
  echo "$new" > "$WORK/live-commit"
  rm -rf "$BUILD"
  say "LIVE: $new"
  exit 0
fi

for d in node_modules dist; do
  [ -e "$OLD/$d" ] || continue
  rm -rf "${APP:?}/$d"
  mv "$OLD/$d" "$APP/$d"
done
restart
healthy && say "previous version is back" || say "previous version is back but NOT answering"
fail "the new version did not answer"
