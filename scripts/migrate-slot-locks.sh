#!/usr/bin/env bash
# migrate-slot-locks — move laptop-slot lock files to a new directory without a
# gap in locking.
#
#   migrate-slot-locks.sh [--from DIR] [--to DIR] [--dry-run]
#
# Defaults: --from ~/audit-1202-verify (where the inline wrapper kept its slot
# files), --to $TRELLIS_SLOT_LOCK_DIR, else ~/scratch/trellis/locks (the
# laptop-slot.sh default). Migrates .laptop.lock, .laptop.slot*, slot<N> and
# project-*.lock.
#
# flock(2) locks belong to the inode, not the name. For each file this script
# hard-links the inode into the new directory, then atomically renames a
# symlink to the new path over the old name. At every instant both names open
# the same inode: a job that holds the lock keeps it, a job that opens the old
# name later (an unchanged wrapper) locks the same inode through the symlink,
# and a job that opens the new name does too. A copy, or a move across file
# systems, would make a new inode and let two holders in at once, so the hard
# link is the guard: it fails across file systems before anything changes.
#
# Re-running is safe: a name that is already a symlink to the lock file in --to
# is skipped. Both directories are compared as physical paths, so --from and
# --to naming the same directory (directly, through a symlink, or with trailing
# slashes) is refused before anything changes. A different file, or any
# symlink, already at the new path is a conflict and stops the run.
#
# Exit: 0 migrated, nothing to do, or dry run; 2 usage; 3 conflict or a failed
# step (files already migrated stay migrated; the failing one is unchanged).

set -euo pipefail

usage() {
  sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
}

die() { printf 'migrate-slot-locks: %s\n' "$2" >&2; exit "$1"; }

from="${HOME:?HOME is unset}/audit-1202-verify"
to="${TRELLIS_SLOT_LOCK_DIR:-$HOME/scratch/trellis/locks}"
dry_run=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --from) [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 '--from requires a value'; from="$2"; shift 2 ;;
    --to) [ "$#" -ge 2 ] && [ -n "$2" ] || die 2 '--to requires a value'; to="$2"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die 2 "unexpected argument: $1" ;;
  esac
done
case "$from" in /*) ;; *) from="$PWD/$from" ;; esac
case "$to" in /*) ;; *) to="$PWD/$to" ;; esac
[ -d "$from" ] || die 2 "--from is not a directory: $from"

# ino PATH: device:inode of what PATH resolves to (perl: one stat for macOS and Linux).
ino() { perl -e '@s = stat($ARGV[0]) or exit 1; print "$s[0]:$s[1]\n"' "$1"; }

# phys PATH: PATH with symlinks resolved in its longest existing directory
# prefix and empty components dropped; fails on . or .. in the part that does
# not exist yet, which mkdir -p would resolve differently.
phys() {
  local p="$1" rest="" part
  while [ ! -d "$p" ]; do
    part="${p##*/}"
    case "$part" in .|..) return 1 ;; '') ;; *) rest="/$part$rest" ;; esac
    p="${p%/*}"
    [ -n "$p" ] || p=/
  done
  p="$(CDPATH='' cd -P -- "$p" && pwd -P)" || return 1
  printf '%s%s\n' "${p%/}" "$rest"
}

from="$(phys "$from")" || die 2 "cannot resolve --from: $from"
to="$(phys "$to")" || die 2 "--to has . or .. after its last existing directory: $to"
if [ "$from" = "$to" ] || { [ -d "$to" ] && [ "$(ino "$to")" = "$(ino "$from")" ]; }; then
  die 2 "--from and --to are the same directory: $from"
fi

names=()
for path in "$from"/.laptop.lock "$from"/.laptop.slot* "$from"/slot[0-9]* "$from"/project-*.lock; do
  [ -e "$path" ] || [ -L "$path" ] || continue
  name="${path##*/}"
  if [ -L "$path" ]; then
    # Migrated when it opens the regular file at the new path (any spelling of it).
    [ -f "$to/$name" ] && [ ! -L "$to/$name" ] && [ "$(ino "$path")" = "$(ino "$to/$name")" ] ||
      die 3 "$path is a symlink somewhere else: $(readlink "$path")"
    echo "already migrated: $path"
    continue
  fi
  [ -f "$path" ] || die 3 "$path is not a regular file"
  # A symlink at the new path (say, back to the old file) would end as a loop.
  [ ! -L "$to/$name" ] || die 3 "$to/$name is a symlink; refusing to create a symlink loop"
  if [ -e "$to/$name" ] && [ "$(ino "$to/$name")" != "$(ino "$path")" ]; then
    die 3 "$to/$name already exists and is a different file; refusing to split the lock"
  fi
  names+=("$name")
done
if [ "${#names[@]}" -eq 0 ]; then
  echo "nothing to migrate in $from"
  exit 0
fi
if [ "$dry_run" -eq 1 ]; then
  for name in "${names[@]}"; do echo "would migrate: $from/$name -> $to/$name"; done
  exit 0
fi

mkdir -p -- "$to"
# Same .keep as laptop-slot.sh: ~/scratch/reap.sh must never trash held locks.
scratch="$(phys "$HOME/scratch")" || scratch="$HOME/scratch"
case "$to" in
  "$scratch/"?*)
    rel="${to#"$scratch/"}"
    entry="$scratch/${rel%%/*}"
    [ -e "$entry/.keep" ] || [ -L "$entry/.keep" ] ||
      printf '%s\n' 'laptop-slot.sh lock files; holders keep their flock on these inodes, never reap' > "$entry/.keep"
    ;;
esac

for name in "${names[@]}"; do
  old="$from/$name" new="$to/$name" tmp="$from/.$name.migrate.$$"
  [ -e "$new" ] || ln -- "$old" "$new" || die 3 "cannot hard-link $old to $new (another file system?); $old is unchanged"
  ln -s -- "$new" "$tmp" || die 3 "cannot create $tmp; $old is unchanged"
  perl -e 'rename($ARGV[0], $ARGV[1]) or die "$!\n"' "$tmp" "$old" ||
    { rm -f -- "$tmp"; die 3 "cannot rename $tmp over $old; $old is unchanged"; }
  [ -L "$old" ] && [ -f "$new" ] && [ ! -L "$new" ] && [ "$(ino "$old")" = "$(ino "$new")" ] ||
    die 3 "post-check failed for $old"
  echo "migrated: $old -> $new"
done
