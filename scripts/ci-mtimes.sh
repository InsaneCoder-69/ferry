#!/bin/bash
# CI's Swift build cache (12-15). A fresh checkout gives every file a new time, so Swift would rebuild all of it even
# with .build restored. `save` records each tracked file's git blob hash and time in .build/ci-mtimes.txt; `restore`
# gives every file whose content is unchanged (same blob hash) its old time back, so only changed files compile.
# A changed file keeps its new time and is rebuilt; nothing is ever skipped for a file whose content differs.
set -euo pipefail
cd "$(dirname "$0")/.."
LIST=.build/ci-mtimes.txt
case "${1:-}" in
  save)
    mkdir -p .build
    git ls-files -s -- Sources Package.swift | perl -ne 'chomp; my ($meta, $path) = split(/\t/, $_, 2); my $blob = (split(/ /, $meta))[1];
        my @s = stat($path) or next; print "$blob $s[9] $path\n"' > "$LIST"
    echo "ci-mtimes: saved $(wc -l < "$LIST" | tr -d ' ') files" ;;
  restore)
    [ -f "$LIST" ] || { echo "ci-mtimes: no saved list (cold build)"; exit 0; }
    # A file edited but not committed (never on a fresh CI checkout) keeps its own time: git's blob hash is the
    # committed content, not what is on disk.
    git ls-files -s -- Sources Package.swift | perl -e '
        my %dirty = map { chomp; ($_, 1) } `git ls-files -m -o --exclude-standard -- Sources Package.swift`;
        open(my $f, "<", $ARGV[0]) or die; my %old;
        while (<$f>) { chomp; my ($blob, $t, $path) = split(/ /, $_, 3); $old{$path} = [$blob, $t]; }
        my ($same, $changed) = (0, 0);
        while (<STDIN>) { chomp; my ($meta, $path) = split(/\t/, $_, 2); my $blob = (split(/ /, $meta))[1];
            if (!$dirty{$path} && $old{$path} && $old{$path}[0] eq $blob) { utime($old{$path}[1], $old{$path}[1], $path); $same++ } else { $changed++ } }
        print "ci-mtimes: $same files unchanged (old times back), $changed new or changed\n";' "$LIST" ;;
  *) echo "usage: scripts/ci-mtimes.sh save|restore" >&2; exit 2 ;;
esac
