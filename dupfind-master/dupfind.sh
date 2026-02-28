#!/usr/bin/env bash

# dupfind.sh - Efficiently find duplicate files in directory hierarchies.
# Based on original work Copyright 2016 Stephan Fuhrmann (Apache 2.0)
# Improved version: robust quoting, correct rate display, safe defaults.
#
# Licensed under the Apache License, Version 2.0

set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
DEBUG=0
VERBOSE=0
REMOVAL_STRATEGY="NOP"          # safe default: do nothing, just report
SELECTION_STRATEGY="SHORTESTPATH"
UNSAFE=0
DIGEST="sha256sum"              # stronger default than md5sum
DRY_RUN=0

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
cat >&2 <<EOF
dupfind.sh - Find duplicate files

Usage: $(basename "$0") [OPTIONS] [DIR ...]

Options:
  -h            This help
  -v            Verbose progress output
  -d            Debug mode (keep temp files)
  -n            Dry-run: print what would be done, but do not execute
  -r STRATEGY   Removal strategy (default: NOP):
                  NOP          - Report only, do nothing (safe default)
                  RM           - Remove duplicates with rm -f
                  LNS          - Replace duplicates with symbolic links
                  LN           - Replace duplicates with hard links
  -s STRATEGY   Selection strategy for which file to KEEP (default: SHORTESTPATH):
                  FIRST        - Keep whichever is listed first
                  SHORTESTPATH - Keep the file with the shortest path
                  LONGESTPATH  - Keep the file with the longest path
  -U            Unsafe mode: skip byte-for-byte verification after checksum match
                (faster but theoretically unsafe)

Examples:
  $(basename "$0") ~/Documents ~/Downloads
  $(basename "$0") -r RM -s SHORTESTPATH ~/Music
  $(basename "$0") -n -r RM ~/Pictures      # dry-run to preview removals

Notes:
  - Output is a shell script printed to stdout. Review before piping to bash.
  - Files with identical content are grouped; the first field is the KEEPER,
    remaining fields are duplicates acted on per the removal strategy.
EOF
exit 0
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while getopts "vhdnr:s:U" opt; do
  case $opt in
    h) usage ;;
    d) DEBUG=1 ;;
    v) VERBOSE=1 ;;
    n) DRY_RUN=1 ;;
    U) UNSAFE=1 ;;
    r)
      REMOVAL_STRATEGY="${OPTARG}"
      case "$REMOVAL_STRATEGY" in
        RM|LNS|LN|NOP) ;;
        *) echo "ERROR: Unknown removal strategy: ${OPTARG}" >&2; exit 1 ;;
      esac
      ;;
    s)
      SELECTION_STRATEGY="${OPTARG}"
      case "$SELECTION_STRATEGY" in
        FIRST|SHORTESTPATH|LONGESTPATH) ;;
        *) echo "ERROR: Unknown selection strategy: ${OPTARG}" >&2; exit 1 ;;
      esac
      ;;
    \?) echo "ERROR: Invalid option: -$OPTARG" >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))

# Default to current directory if none specified
if [[ $# -eq 0 ]]; then
  echo "WARNING: No directories specified, searching current directory." >&2
  set -- "."
fi

# Verify all supplied paths exist
for dir in "$@"; do
  if [[ ! -e "$dir" ]]; then
    echo "ERROR: Path does not exist: $dir" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------------------
# Dependency checks
# ---------------------------------------------------------------------------
for cmd in find sort gawk "$DIGEST" cmp stat; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "ERROR: Required command not found: $cmd" >&2
    exit 1
  fi
done

if [[ "$REMOVAL_STRATEGY" == "LNS" ]] && ! ln --help 2>&1 | grep -q "\-\-relative"; then
  echo "ERROR: LNS strategy requires GNU ln with --relative support." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Temp files
# ---------------------------------------------------------------------------
TMPDIR_WORK=$(mktemp -d /tmp/dupfind.XXXXXX)
trap 'cleanup' EXIT INT TERM

cleanup() {
  if [[ "$DEBUG" == "0" ]]; then
    rm -rf "$TMPDIR_WORK"
  else
    echo "DEBUG: Temp files kept in $TMPDIR_WORK" >&2
  fi
}

AWK_COMPARE="$TMPDIR_WORK/awk_compare.awk"
AWK_SELECT="$TMPDIR_WORK/awk_select.awk"
AWK_SAFE="$TMPDIR_WORK/awk_safe.awk"
AWK_STATS="$TMPDIR_WORK/awk_stats.awk"
AWK_REMOVE="$TMPDIR_WORK/awk_remove.awk"
FIFO_INPUT="$TMPDIR_WORK/input.fifo"

# Use NUL-delimited records from find and process them safely via gawk's
# FIELDWIDTHS / RT splitting.  We encode the record as:
#   <size>\t<path>\n   (gawk reads whole lines; paths with \n are handled
#   by using printf %s with NUL terminator from find, then converting in awk)
#
# Strategy for NUL safety:
#   find -printf "%s\0%p\0" gives us size NUL path NUL.
#   We read pairs in gawk using RS="\0" and reassemble.

# ---------------------------------------------------------------------------
# AWK: grouping & checksum comparison
# ---------------------------------------------------------------------------
cat > "$AWK_COMPARE" <<'AWKEOF'
# Input:  NUL-separated tokens: size, path, size, path, ...
#         (fed via a process substitution that converts find -printf output)
# We read pairs: RS="\0", so each record is either a size or a path.
# We accumulate pairs, then when size changes we flush the group.

function shell_escape(s,    r) {
  r = s
  gsub(/'/, "'\\''", r)
  return "'" r "'"
}

function checksum(path,    cmd, val, parts, n) {
  cmd = DIGEST " -b " shell_escape(path)
  cmd | getline val
  close(cmd)
  n = split(val, parts, " ")
  return (n >= 1) ? parts[1] : ""
}

function addsum(sum, path) {
  group[sum][path] = 1
}

function flushgroup(    sum, file, first, len) {
  for (sum in group) {
    len = 0
    for (file in group[sum]) len++
    if (len < 2) continue
    duplicates += len - 1
    first = 1
    for (file in group[sum]) {
      sep = (first == 1) ? "" : "\t"
      printf("%s%s", sep, file)
      first = 0
    }
    printf("\n")
  }
  delete group
}

function printverbose(idx, path, start_time,    elapsed, rate, str) {
  elapsed = systime() - start_time
  rate = (elapsed > 0) ? (idx / elapsed) : idx
  str = sprintf("files=%d  duplicates=%d  current=%s  (%.1f files/s)",
                idx, duplicates, path, rate)
  printf("\r%-*s", prev_len + 2, str) > "/dev/stderr"
  fflush("/dev/stderr")
  prev_len = length(str)
}

BEGIN {
  RS = "\0"
  FS = ""
  OFS = "\t"
  idx = 0
  duplicates = 0
  prev_len = 0
  old_size = -1
  ingroup = 0
  start_time = systime()
  delete group
}

{
  # Records alternate: size, path, size, path, ...
  toggle = (NR % 2)
  if (toggle == 1) {
    current_size = $0 + 0
  } else {
    current_path = $0
    if (current_path == "") next   # skip empty records (trailing NUL)

    idx++

    if (VERBOSE == 1) printverbose(idx, current_path, start_time)

    if (current_size == old_size && current_size > 0) {
      if (!ingroup) {
        old_sum = checksum(old_path)
        if (old_sum != "") addsum(old_sum, old_path)
      }
      sum = checksum(current_path)
      if (sum != "") addsum(sum, current_path)
      ingroup = 1
    } else {
      flushgroup()
      ingroup = 0
    }

    old_path = current_path
    old_size = current_size
  }
}

END {
  flushgroup()
  if (VERBOSE == 1) printf("\n") > "/dev/stderr"
}
AWKEOF

# ---------------------------------------------------------------------------
# AWK: selection (which file to keep goes first on each line)
# ---------------------------------------------------------------------------
cat > "$AWK_SELECT" <<AWKEOF
BEGIN { FS = "\t"; OFS = "\t" }
{
  if (NF < 2) next

$(if [[ "$SELECTION_STRATEGY" == "FIRST" ]]; then
cat <<'SQ'
  # FIRST: no reordering needed
  print
SQ
elif [[ "$SELECTION_STRATEGY" == "SHORTESTPATH" ]]; then
cat <<'SQ'
  best = 1
  for (i = 2; i <= NF; i++)
    if (length($i) < length($best == 1 ? $1 : $(best))) best = i
  # Swap best to position 1
  tmp = $1; $1 = $best; $best = tmp
  print
SQ
elif [[ "$SELECTION_STRATEGY" == "LONGESTPATH" ]]; then
cat <<'SQ'
  best = 1
  for (i = 2; i <= NF; i++)
    if (length($i) > length($best == 1 ? $1 : $(best))) best = i
  tmp = $1; $1 = $best; $best = tmp
  print
SQ
fi)
}
AWKEOF

# ---------------------------------------------------------------------------
# AWK: safe byte-for-byte verification
# ---------------------------------------------------------------------------
if [[ "$UNSAFE" == "1" ]]; then
cat > "$AWK_SAFE" <<'AWKEOF'
{ print }
AWKEOF
else
cat > "$AWK_SAFE" <<'AWKEOF'
function shell_escape(s,    r) {
  r = s
  gsub(/'/, "'\\''", r)
  return "'" r "'"
}
BEGIN { FS = "\t" }
{
  match_ok = 1
  for (i = 2; i <= NF; i++) {
    ret = system("cmp -s " shell_escape($1) " " shell_escape($i))
    if (ret != 0) {
      printf("# WARNING: checksum match but byte mismatch: %s vs %s\n", $1, $i) > "/dev/stderr"
      match_ok = 0
    }
  }
  if (match_ok) print
}
AWKEOF
fi

# ---------------------------------------------------------------------------
# AWK: statistics
# ---------------------------------------------------------------------------
cat > "$AWK_STATS" <<'AWKEOF'
function human(n,    u, d) {
  if (n >= 1073741824) { u = "GB"; d = 1073741824 }
  else if (n >= 1048576) { u = "MB"; d = 1048576 }
  else if (n >= 1024)    { u = "KB"; d = 1024 }
  else                   { u = "B";  d = 1 }
  return sprintf("%.2f %s", n / d, u)
}
BEGIN { FS = "\t"; dup_size = 0; dup_count = 0 }
{
  cmd = "stat --printf=\"%s\" " shell_escape($1)
  cmd | getline size
  close(cmd)
  for (i = 2; i <= NF; i++) {
    dup_count++
    dup_size += size + 0
  }
  print
}
function shell_escape(s,    r) { r = s; gsub(/'/, "'\\''", r); return "'" r "'" }
END {
  printf("# Stats: %d duplicate file(s), %s reclaimable\n",
         dup_count, human(dup_size)) > "/dev/stderr"
}
AWKEOF

# ---------------------------------------------------------------------------
# AWK: removal script generator
# ---------------------------------------------------------------------------
cat > "$AWK_REMOVE" <<AWKEOF
function shell_escape(s,    r) { r = s; gsub(/'/, "'\\''", r); return "'" r "'" }
BEGIN { FS = "\t" }
{
  printf("# KEEP:  %s\n", \$1)
  for (i = 2; i <= NF; i++) {
$(case "$REMOVAL_STRATEGY" in
  RM)  echo '    printf("rm -f %s\n", shell_escape($i))' ;;
  LNS) echo '    printf("ln --symbolic --relative --force %s %s\n", shell_escape($1), shell_escape($i))' ;;
  LN)  echo '    printf("ln -f %s %s\n", shell_escape($1), shell_escape($i))' ;;
  NOP) echo '    printf("# DUP:  %s\n", $i)' ;;
esac)
  }
  printf("\n")
}
AWKEOF

# ---------------------------------------------------------------------------
# Header for the generated shell script
# ---------------------------------------------------------------------------
echo "#!/usr/bin/env bash"
echo "# Generated by dupfind.sh on $(date)"
echo "# Removal strategy: $REMOVAL_STRATEGY  |  Selection strategy: $SELECTION_STRATEGY"
echo "# Review this script carefully before executing!"
echo ""
if [[ "$REMOVAL_STRATEGY" != "NOP" ]]; then
  echo "set -euo pipefail"
  echo ""
fi

# ---------------------------------------------------------------------------
# Main pipeline
# ---------------------------------------------------------------------------
# find outputs:  <size> NUL <path> NUL ...  sorted by size descending.
# The sort trick: we output "size NUL path NUL", sort numerically on the
# size field (NUL-delimited fields) in reverse, then feed to gawk.
#
# Because sort doesn't handle NUL-terminated fields natively in all versions,
# we use a tab-delimited intermediate sort, then emit NUL pairs.

{
  find -H "$@" -type f -printf "%s\t%p\0" 2>/dev/null \
  | sort --zero-terminated --field-separator=$'\t' --key=1,1rn \
  | gawk 'BEGIN{RS="\0"; FS="\t"} NF==2{printf "%s\0%s\0", $1, $2}' \
  | gawk \
      -v DIGEST="$DIGEST" \
      -v VERBOSE="$VERBOSE" \
      -f "$AWK_COMPARE" \
  | gawk -f "$AWK_SELECT" \
  | gawk -f "$AWK_SAFE" \
  | gawk -f "$AWK_STATS" \
  | gawk -f "$AWK_REMOVE"
} &

CHILD_PID=$!
wait "$CHILD_PID"
STATUS=$?

if [[ $STATUS -gt 128 ]]; then
  pkill -P "$CHILD_PID" 2>/dev/null || true
fi

if [[ "$DRY_RUN" == "1" && "$REMOVAL_STRATEGY" != "NOP" ]]; then
  echo "# DRY-RUN mode: above commands were NOT executed." >&2
fi

exit $STATUS