#!/bin/zsh
# Usage: fork-retention.sh <base> <fork-tip> <rebased-ref>
# For every file the fork changed (base..fork-tip), count the fork's added code lines
# (trimmed, >= 30 chars, not comments) and how many of them still occur anywhere in the
# rebased tree. Prints files below 90% retention, worst first.
base=$1; tip=$2; reb=$3
tmp=$(mktemp -d)
git archive "$reb" VoiceInk | tar -x -C "$tmp"
cat "$tmp"/VoiceInk/**/*.swift(N) "$tmp"/VoiceInk/**/*.plist(N) 2>/dev/null | sed -E 's/^[[:space:]]+//' | sort -u > "$tmp/all.txt"
git diff --name-only --diff-filter=AM "$base" "$tip" -- 'VoiceInk/*.swift' | while read -r f; do
  git diff -U0 "$base" "$tip" -- "$f" | grep -E '^\+[^+]' | sed -E 's/^\+[[:space:]]*//' \
    | grep -vE '^(//|/\*|\*)' | awk 'length >= 30' | sort -u > "$tmp/added.txt"
  n=$(wc -l < "$tmp/added.txt" | tr -d ' ')
  [[ $n -eq 0 ]] && continue
  k=$(grep -Fxc -f "$tmp/added.txt" "$tmp/all.txt")
  pct=$(( k * 100 / n ))
  [[ $pct -lt 90 ]] && printf '%3d%%  %4d/%-4d %s\n' $pct $k $n "$f"
done | sort -n
rm -r "$tmp"
