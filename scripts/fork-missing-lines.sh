#!/bin/zsh
# Usage: fork-missing-lines.sh <base> <fork-tip> <rebased-ref> <old-path>...
# Prints, per old fork path, the fork-added code lines (>= 30 chars, not comments) that
# occur nowhere in the rebased tree.
base=$1; tip=$2; reb=$3; shift 3
tmp=$(mktemp -d)
git archive "$reb" VoiceInk | tar -x -C "$tmp"
cat "$tmp"/VoiceInk/**/*.swift(N) "$tmp"/VoiceInk/**/*.plist(N) 2>/dev/null | sed -E 's/^[[:space:]]+//' | sort -u > "$tmp/all.txt"
for f in "$@"; do
  echo "=== $f"
  git diff -U0 "$base" "$tip" -- "$f" | grep -E '^\+[^+]' | sed -E 's/^\+[[:space:]]*//' \
    | grep -vE '^(//|/\*|\*)' | awk 'length >= 30' | sort -u | grep -Fxv -f "$tmp/all.txt"
done
rm -r "$tmp"
