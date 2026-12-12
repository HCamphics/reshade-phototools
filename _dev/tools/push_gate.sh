#!/usr/bin/env bash
#
# push_gate.sh - the push gate for this repo.
#
#   _dev/tools/push_gate.sh ack     print the push rules, run the checks, write .git/push-ack
#   _dev/tools/push_gate.sh check   what .git/hooks/pre-push calls: validate the ack, refuse otherwise
#
# The ack is bound to the current commit, so committing again invalidates it and the hook makes you go through
# the rules once more. That is the whole point: the rules are printed by the thing that unlocks the push.
#
# Install the hook with:
#   cp _dev/tools/git-hooks/pre-push .git/hooks/pre-push && chmod +x .git/hooks/pre-push

set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
RULES="$ROOT/_dev/HOUSE-RULES.md"
ACK="$ROOT/.git/push-ack"
PACK="$ROOT/reshade-shaders/Shaders/HCamphicsPhotoTools"
MAX_AGE_HOURS=6

die() { echo "push gate: $*" >&2; exit 1; }

print_rules() {
    [ -f "$RULES" ] || die "missing $RULES"
    # Everything between the markers, markers stripped.
    sed -n '/<!-- PUSH-RULES -->/,/<!-- \/PUSH-RULES -->/p' "$RULES" \
        | sed '1d;$d' | sed 's/^/  /'
}

head_sha() { git -C "$ROOT" rev-parse HEAD 2>/dev/null || die "not a git repository"; }

run_checks() {
    local failed=0

    if [ -x "$ROOT/_dev/tools/tests/run_tests.py" ] || [ -f "$ROOT/_dev/tools/tests/run_tests.py" ]; then
        echo "-- harness"
        python3 "$ROOT/_dev/tools/tests/run_tests.py" || failed=1
    else
        echo "-- harness: not installed here, skipped"
    fi

    if [ -x "$ROOT/_dev/tools/fxcheck/rescheck" ]; then
        echo "-- rescheck, every effect"
        for f in "$PACK"/*.fx; do
            "$ROOT/_dev/tools/fxcheck/rescheck" "$f" >/dev/null 2>&1 || { echo "   FAIL $(basename "$f")"; failed=1; }
        done
        [ "$failed" -eq 0 ] && echo "   all effects compile"
    else
        echo "-- rescheck: not installed here, skipped"
    fi

    echo "-- declared textures"
    python3 "$ROOT/_dev/tools/check_assets.py" "$ROOT" || failed=1

    echo "-- ASCII sources"
    local bad
    bad=$(LC_ALL=C grep -c -P '[^\x00-\x7F]' "$PACK"/*.fx* | awk -F: '$2 != 0 { print $1 }')
    if [ -n "$bad" ]; then echo "   non-ASCII in: $bad"; failed=1; else echo "   clean"; fi

    echo "-- README lists every effect"
    local shipped listed
    shipped=$(find "$PACK" -maxdepth 1 -name '*.fx' | wc -l)
    listed=$(grep -c '^| `HC_[A-Za-z_]*\.fx`' "$ROOT/README.md")
    if [ "$shipped" -ne "$listed" ]; then
        echo "   $shipped .fx ship, $listed are in the README table"; failed=1
    else
        echo "   $listed of $shipped"
    fi

    return $failed
}

case "${1:-}" in
ack)
    print_rules
    echo
    echo "== running the checks =="
    if ! run_checks; then
        rm -f "$ACK"
        die "checks failed - nothing acknowledged, do not push"
    fi
    head_sha > "$ACK"
    date +%s >> "$ACK"
    echo
    echo "acknowledged $(head_sha | cut -c1-7): push is allowed until the next commit."
    ;;
check)
    [ -f "$ACK" ] || {
        print_rules
        echo >&2
        die "no acknowledgement for this tree - run _dev/tools/push_gate.sh ack"
    }

    acked=$(sed -n 1p "$ACK")
    when=$(sed -n 2p "$ACK")
    now=$(date +%s)

    if [ "$acked" != "$(head_sha)" ]; then
        print_rules
        echo >&2
        die "acknowledgement is for ${acked:0:7}, HEAD is $(head_sha | cut -c1-7) - run _dev/tools/push_gate.sh ack"
    fi
    if [ $(( (now - when) / 3600 )) -ge "$MAX_AGE_HOURS" ]; then
        print_rules
        echo >&2
        die "acknowledgement is older than ${MAX_AGE_HOURS}h - run _dev/tools/push_gate.sh ack"
    fi

    echo "push gate: acknowledged for $(head_sha | cut -c1-7)"
    ;;
*)
    die "usage: push_gate.sh ack|check"
    ;;
esac
