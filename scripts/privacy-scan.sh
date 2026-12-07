#!/bin/bash
# Search a commit's files for anything private before it is published.
#
#   scripts/privacy-scan.sh [commit]      default: HEAD
#
# Prints each finding as path:line:text and exits 1 if there are any. It looks
# for home folder paths, email addresses, Tailscale names, private network
# addresses, signing identities, key and token shapes, and the author's name
# outside the copyright lines; and it lists every file that isn't text, to be
# looked at by eye.
#
# Nothing in here is specific to one person or machine. Words only you would
# recognise (host names, real session, tab and project names) go one extended
# regular expression per line in .git/info/private-words, which is never part
# of a commit; lines starting with # are skipped.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
COMMIT="${1:-HEAD}"
git rev-parse --verify --quiet "$COMMIT^{commit}" >/dev/null || { echo "privacy-scan: no commit $COMMIT" >&2; exit 2; }
SELF="scripts/privacy-scan.sh"
found=0

# look LABEL PATTERN [ALLOWED]: lines matching PATTERN, minus those matching ALLOWED.
look() {
  local label="$1" pattern="$2" allowed="${3:-}" hits
  hits="$(git grep -n -I -i -E -e "$pattern" "$COMMIT" -- . ":!$SELF" | sed "s|^$COMMIT:||")"
  [[ -n "$allowed" ]] && hits="$(grep -v -E -e "$allowed" <<<"$hits")"
  [[ -z "$hits" ]] && return
  found=1
  echo "== $label"
  cut -c1-240 <<<"$hits"
}

look "home folder paths" '/Users/[A-Za-z0-9._-]+|/home/[a-z0-9._-]+/' '/Users/you/|/home/runner/|"/Users/"'
look "email addresses" '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}' '@example\.(com|org)|[0-9]+\+[A-Za-z0-9-]+@users\.noreply\.github\.com|noreply@anthropic\.com'
look "Tailscale names" 'tail[0-9a-f]{4,}\.ts\.net|[a-z0-9-]+\.ts\.net|tail[0-9a-f]{6}'
look "private network addresses" '(^|[^0-9.])(100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])|192\.168|10\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]{1,3}\.[0-9]{1,3}([^0-9.]|$)'
look "signing identities" '(Apple Development|Developer ID Application|Apple Distribution): [^"'"'"'<>]*\([A-Z0-9]{10}\)'
look "keys and tokens" 'BEGIN [A-Z ]*PRIVATE KEY|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}'
look "the author's name outside the copyright lines" 'david|davidkim' 'com\.davidkim\.munja|Copyright \(c\) [0-9]{4} David Kim|\(MIT, David Kim\)|GIT_(AUTHOR|COMMITTER)_NAME=.David Kim.'

WORDS="$(git rev-parse --git-common-dir)/info/private-words"
if [[ -f "$WORDS" ]]; then
  n=0
  while IFS= read -r word; do
    [[ -z "$word" || "$word" == \#* ]] && continue
    n=$((n + 1))
    look "a private word (line $n of .git/info/private-words)" "$word"
  done < "$WORDS"
  echo "Searched for $n private words from .git/info/private-words."
else
  echo "No .git/info/private-words: only the general patterns were searched."
fi

# Files that aren't text can't be searched: look at each one.
other="$(git grep -L -I -e '' "$COMMIT" -- . 2>/dev/null | sed "s|^$COMMIT:||")"
images="$(git ls-tree -r --name-only "$COMMIT" | grep -i -E '\.(png|jpe?g|gif|heic|tiff?|webp|pdf|mov|mp4|svg|icns|sketch|psd)$')"
if [[ -n "$other$images" ]]; then
  found=1
  echo "== files to look at by eye (images, or not text)"
  { [[ -n "$other" ]] && echo "$other"; [[ -n "$images" ]] && echo "$images"; } | sort -u
fi

count="$(git ls-tree -r --name-only "$COMMIT" | wc -l | tr -d ' ')"
if [[ $found -eq 0 ]]; then echo "Nothing found in the $count files of $COMMIT."; exit 0; fi
echo "Findings above, in the $count files of $COMMIT. Fix them, or add an exception here if one is public on purpose."
exit 1
