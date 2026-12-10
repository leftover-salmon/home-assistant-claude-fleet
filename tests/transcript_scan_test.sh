#!/usr/bin/env bash
# The hook reads each transcript from where its last run stopped, not from the
# top (a 270MB transcript, grepped whole on every turn in eight sessions, held a
# Mac at a load of 200). This checks the incremental read gives the same answers
# the whole-file read gave: tokens (deduped by response id, today only, a
# subagent's included), PRs dated by their first record, compactions today by
# trigger, context in use, and the title -- across reads that split the file
# anywhere, including mid-line while Claude Code is still writing it.
# Run: tests/transcript_scan_test.sh (needs jq). Exits non-zero on a failure.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
H="$REPO/hooks/claude-ha-status.sh"
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
{
  sed -n '/^scan_new()/,/^}/p' "$H"
  sed -n "/^SCAN_EXTRACT=/,/'\$/p" "$H"
  sed -n "/^SCAN_FOLD=/,/'\$/p" "$H"
  sed -n '/^scan_update()/,/^}/p; /^scan_transcript()/,/^}/p; /^scan_tokens()/,/^}/p' "$H"
} > "$S/fn.sh"
. "$S/fn.sh"
fail=0
check() { # label got want
  [ "$2" = "$3" ] && echo "ok   $1" || { echo "FAIL $1: got '$2' want '$3'"; fail=1; }
}

TODAY=$(date +%F)
NOWZ=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
OLDZ="2020-01-01T12:00:00.000Z"
u() { # id model ts in out read write
  printf '{"type":"assistant","timestamp":"%s","version":"2.1.9","message":{"id":"%s","model":"%s","usage":{"input_tokens":%s,"output_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' \
    "$3" "$1" "$2" "$4" "$5" "$6" "$7"
}
T="$S/sess.jsonl"; mkdir -p "$S/sess/subagents"; SUB="$S/sess/subagents/agent-1.jsonl"

# What the hook computed before: the whole file, every time.
old_tokens() {
  { grep -h '"usage"' "$1" "${1%.jsonl}"/subagents/*.jsonl 2>/dev/null; } \
    | jq -cR --arg today "$2" 'fromjson? | select(.message.usage? and .message.id? and .timestamp?)
        | select((.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strflocaltime("%Y-%m-%d")) == $today)
        | {id: .message.id, m: (.message.model // "unknown"), u: .message.usage}' \
    | jq -sc 'def sums: {input: (map(.u.input_tokens // 0) | add // 0), output: (map(.u.output_tokens // 0) | add // 0),
        cache_read: (map(.u.cache_read_input_tokens // 0) | add // 0),
        cache_write: (map(.u.cache_creation_input_tokens // 0) | add // 0), calls: length};
      unique_by(.id) | sums + {by_model: (map(select(.m != "<synthetic>")) | group_by(.m)
        | map({key: (.[0].m | sub("^claude-"; "") | sub("-[0-9]{8}$"; "")), value: sums}) | from_entries)}'
}
old_prs() {
  grep -F '"pr-link"' "$1" | jq -cR 'fromjson? | select(.prNumber and .timestamp) | {n: "#\(.prNumber)", t: .timestamp}' \
    | jq -sc 'group_by(.n) | map({n: .[0].n, d: (min_by(.t).t | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strflocaltime("%Y-%m-%d"))})'
}
old_compact() {
  grep -F '"compact_boundary"' "$1" | jq -cR --arg today "$2" 'fromjson? | select(.subtype? == "compact_boundary" and .timestamp?)
      | select((.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strflocaltime("%Y-%m-%d")) == $today)
      | (.compactMetadata.trigger? // "auto")' \
    | jq -sc '{auto: map(select(. != "manual")) | length, manual: map(select(. == "manual")) | length}'
}
old_ctx() {
  grep '"cache_read_input_tokens"' "$1" | tail -1 \
    | jq -r '.message.usage | ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0))'
}

scan='{}'
step() { scan=$(scan_transcript "$scan" "$T" "$TODAY"); }

# 1. An old session: yesterday's tokens, an ai-title, a PR opened long ago.
{ u m0 claude-opus-5-5 "$OLDZ" 100 10 0 5
  printf '{"type":"ai-title","aiTitle":"Auto title"}\n'
  printf '{"type":"pr-link","prNumber":7,"timestamp":"%s"}\n' "$OLDZ"
  printf '{"type":"system","subtype":"compact_boundary","timestamp":"%s","compactMetadata":{"trigger":"auto"}}\n' "$OLDZ"
} > "$T"
step
# 2. Today: one response written as three blocks (same id), a line cut mid-write.
{ u m1 claude-opus-5-5-20261101 "$NOWZ" 10 20 300 40
  u m1 claude-opus-5-5-20261101 "$NOWZ" 10 20 300 40 ; } >> "$T"
printf '%s' "$(u m1 claude-opus-5-5-20261101 "$NOWZ" 10 20 300 40 | head -c 60)" >> "$T"
before=$(jq -r '.files["'"$T"'"]' <<<"$scan")
step
check "a read that ends mid-line takes nothing until the line is complete" \
  "$(jq -r '.files["'"$T"'"]' <<<"$scan")" "$before"
# ...and the rest of that line arrives: the third block of m1, a duplicate.
u m1 claude-opus-5-5-20261101 "$NOWZ" 10 20 300 40 | tail -c +61 >> "$T"
{ u m2 claude-haiku-5-5 "$NOWZ" 1 2 3 4
  printf '{"type":"assistant","timestamp":"%s","message":{"id":"syn","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}\n' "$NOWZ"
  printf '{"type":"pr-link","prNumber":7,"timestamp":"%s"}\n' "$NOWZ"
  printf '{"type":"pr-link","prNumber":9,"timestamp":"%s"}\n' "$NOWZ"
  printf '{"type":"system","subtype":"compact_boundary","timestamp":"%s","compactMetadata":{"trigger":"manual"}}\n' "$NOWZ"
  printf '{"type":"system","subtype":"compact_boundary","timestamp":"%s"}\n' "$NOWZ"
  printf '{"type":"custom-title","customTitle":"Renamed"}\n'
  printf '{"type":"user","message":{"content":"mentions \\"usage\\" in passing"}}\n'
} >> "$T"
{ u s1 claude-haiku-5-5 "$NOWZ" 5 6 7 8; u s1 claude-haiku-5-5 "$NOWZ" 5 6 7 8; } > "$SUB"
step
step   # nothing new: a second read changes nothing

check "tokens match the whole-file count" "$(scan_tokens "$scan" | jq -S -c .)" "$(old_tokens "$T" "$TODAY" | jq -S -c .)"
check "PRs dated by their first record" \
  "$(jq -c '(.prs // {}) | to_entries | map({n: .key, d: .value}) | sort_by(.n)' <<<"$scan")" \
  "$(old_prs "$T" | jq -c 'sort_by(.n)')"
check "compactions today, by trigger" "$(jq -c '.compact' <<<"$scan")" "$(old_compact "$T" "$TODAY")"
check "context in use is the last response's" "$(jq -r '.ctx' <<<"$scan")" "$(old_ctx "$T")"
check "the /rename title wins over the auto title" "$(jq -r '.ct // .at' <<<"$scan")" "Renamed"
check "a subagent counts once per response" \
  "$(scan_tokens "$scan" | jq -c '.by_model["haiku-5-5"].calls')" "2"

# 3. A replaced file (smaller than where we stopped) is read from the top.
u m9 claude-opus-5-5 "$NOWZ" 1 1 1 1 > "$T"; rm -f "$SUB"
step
check "a replaced file is read again from the top" \
  "$(jq -r '.files["'"$T"'"]' <<<"$scan")" "$(wc -c <"$T" | tr -d ' ')"

# 4. A new day starts the day's counts again.
scan=$(jq -c '.day = "2000-01-01"' <<<"$scan")
u m10 claude-opus-5-5 "$NOWZ" 2 2 2 2 >> "$T"
step
check "a new day counts only the new day" "$(scan_tokens "$scan" | jq -c '.calls')" "1"

exit $fail
