#!/usr/bin/env bash
#
# zfsPushToZfsRent.sh
#
# Push this host's encryption roots to the off-site pool on zorrothecat.zfs.rent.
# Runs as root on `zorro` or `winston`, and picks its streams by hostname.
#
# Design: vault note "HowTo - zfs.rent Backup". In short:
#   * Raw recursive sends from each encryption root: send -R -w -I @<base>.
#     The slot never holds a key.
#   * Each push takes its own atomic marker, <root>@zfsrent-YYYYMMDD-HHMMSS.
#     Sanoid never prunes it, so the next push always has a base.
#   * The slot's push account has no destroy, rollback or `receive -F`.
#   * `zfs receive` exit codes are unreliable both ways. A push has succeeded
#     only when the new marker's GUID matches on every dataset.
#   * Older markers are destroyed on the source only after that check passes.
#
# Needs: `Host zfsrent` in root's ~/.ssh/config (the key selects the push account).
#
# If a root fails: run it again soon. A partly received dataset whose newest
# snapshot has since been pruned on the source cannot be completed by pushing;
# an admin has to roll it back on the slot.

set -uo pipefail
export PATH="$PATH:/usr/sbin:/sbin"

SSH_HOST="${SSH_HOST:-zfsrent}"
LOCK="${LOCK:-/run/zfsPushToZfsRent.lock}"
MARKER_RE='^zfsrent-(seed-)?[0-9]{8}(-[0-9]{4,6})?$'
DRY_RUN=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [-n] [target-root ...]

  -n, --dry-run   Read-only: show each base and the approximate size to send.
  target-root     Limit to these slot roots, e.g. incus1 or nas_hdd/Home.
                  Default: every root belonging to this host.
EOF
}

log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*"
    logger -t zfsrent-push -- "$*" 2>/dev/null || true
}
die() { log "ERROR: $*" >&2; exit 1; }

# Every gate call that carries no stream uses -n, so ssh never eats our stdin.
gate() { ssh -n -o BatchMode=yes "$SSH_HOST" "$@"; }

# Read the slot's snapshots under one root into SLOT["ds@snap"]=guid and
# SLOT_GUID[guid]=1. Names are relative to the pool.
declare -A SLOT SLOT_GUID
read_slot() {
    local out name guid _txg
    SLOT=() SLOT_GUID=()
    out=$(gate list "$1") || return 1
    while IFS=$'\t' read -r name guid _txg; do
        [ -n "$name" ] || continue
        SLOT["${name#*/}"]=$guid
        SLOT_GUID["$guid"]=1
    done <<<"$out"
}

read_source() {
    SOURCE=$(zfs list -H -p -r -t snapshot -o name,guid,createtxg "$1")
}

# Marker names on the root dataset itself, oldest first, as "txg name".
source_markers() {
    local src=$1 name guid txg
    while IFS=$'\t' read -r name guid txg; do
        [ "${name%@*}" = "$src" ] || continue
        [[ ${name#*@} =~ $MARKER_RE ]] && printf '%s %s\n' "$txg" "${name#*@}"
    done <<<"$SOURCE" | sort -n
}

# Newest marker whose every source GUID is somewhere on the slot. Matched by
# GUID across the whole tree, not by path: a dataset renamed since the last push
# (Incus moving an instance to deleted/) is still under its old name over there.
pick_base() {
    local marker name guid _txg complete
    while read -r _txg marker; do
        complete=1
        while IFS=$'\t' read -r name guid _txg; do
            [ "${name#*@}" = "$marker" ] || continue
            [ -n "${SLOT_GUID[$guid]:-}" ] || { complete=0; break; }
        done <<<"$SOURCE"
        if [ "$complete" = 1 ]; then printf '%s\n' "$marker"; return 0; fi
    done < <(source_markers "$1" | sort -rn)
    return 1
}

# Finish interrupted receives. They block any further receive on that dataset.
resume_tokens() {
    local target=$1 out ds token
    out=$(gate token "$target") || return 1
    [ -n "$out" ] || return 0
    while read -r ds token <&3; do
        log "$target: resuming interrupted receive of $ds"
        zfs send -t "$token" | ssh -o BatchMode=yes "$SSH_HOST" recv "$ds" \
            || log "$target: resume of $ds exited non-zero"
    done 3<<<"$out"
    out=$(gate token "$target") || return 1
    if [ -n "$out" ]; then
        log "$target: ERROR: receive still incomplete. If its source snapshot is gone, an admin must run 'zfs receive -A' on the slot:"
        printf '%s\n' "$out" | while read -r ds token; do log "$target:   rentpool/$ds"; done
        return 1
    fi
}

send_stream() {
    local src=$1 target=$2 base=$3 new=$4
    log "$target: sending @$base -> @$new"
    zfs send -R -w -I "@$base" "$src@$new" | ssh -o BatchMode=yes "$SSH_HOST" recv "$target" \
        || log "$target: send/receive exited non-zero; checking GUIDs"
}

# The only proof of success: the new marker, same GUID, same path, everywhere.
verify() {
    local src=$1 target=$2 new=$3 name guid _txg dst checked=0 bad=0
    read_slot "$target" || { log "$target: cannot list the slot"; return 1; }
    while IFS=$'\t' read -r name guid _txg; do
        [ "${name#*@}" = "$new" ] || continue
        checked=$((checked + 1))
        dst="$target${name#"$src"}"
        if [ "${SLOT[$dst]:-}" != "$guid" ]; then
            log "$target: MISMATCH ${dst%@*}"
            bad=$((bad + 1))
        fi
    done <<<"$SOURCE"
    log "$target: verified $((checked - bad))/$checked datasets at @$new"
    [ "$checked" -gt 0 ] && [ "$bad" -eq 0 ]
}

push_root() {
    local src=$1 target=$2 base new marker txg base_txg

    if [ "$DRY_RUN" = 0 ]; then
        resume_tokens "$target" || return 1
    fi
    read_slot "$target" || { log "$target: cannot list the slot"; return 1; }
    read_source "$src" || { log "$target: cannot list $src"; return 1; }
    base=$(pick_base "$src") || {
        log "$target: ERROR: no marker on $src is complete on the slot. Not attempting a full send."
        return 1
    }

    if [ "$DRY_RUN" = 1 ]; then
        local bytes
        bytes=$(zfs get -H -p -r -t filesystem,volume -o value "written@$base" "$src" \
            | awk '/^[0-9]+$/ {s += $1} END {printf "%.2f", s / 1e9}')
        log "$target: base @$base, about $bytes GB written since (datasets created later not counted)"
        return 0
    fi

    new="zfsrent-$(date +%Y%m%d-%H%M%S)"
    zfs snapshot -r "$src@$new" || return 1
    read_source "$src" || return 1

    send_stream "$src" "$target" "$base" "$new"
    if ! verify "$src" "$target" "$new"; then
        log "$target: retrying once"
        resume_tokens "$target" || return 1
        send_stream "$src" "$target" "$base" "$new"
        verify "$src" "$target" "$new" || return 1
    fi

    # Drop the superseded base and any markers left by failed runs since then.
    # Markers older than the base are left alone.
    base_txg=$(source_markers "$src" | awk -v m="$base" '$2 == m {print $1}')
    while read -r txg marker; do
        [ "$marker" != "$new" ] && [ "$txg" -ge "$base_txg" ] || continue
        zfs destroy -r "$src@$marker" || log "$target: could not destroy $src@$marker"
    done < <(source_markers "$src")
}

main() {
    local only=() stream src target want w failed=0 status
    local -a streams

    while [ $# -gt 0 ]; do
        case "$1" in
            -n|--dry-run) DRY_RUN=1 ;;
            -h|--help)    usage; exit 0 ;;
            -*)           usage >&2; exit 2 ;;
            *)            only+=("$1") ;;
        esac
        shift
    done

    # source root : slot root (under rentpool)
    case "$(hostname -s)" in
        zorro)   streams=(zorro:zorro incus1:incus1) ;;
        winston) streams=()
                 for w in Home Users TimeMachine Obsidian couchdb nextcloud; do
                     streams+=("naspool1/nas_hdd/$w:nas_hdd/$w")
                 done ;;
        *)       die "no streams defined for host $(hostname -s)" ;;
    esac

    for w in "${only[@]}"; do
        [[ " ${streams[*]} " == *":$w "* ]] || die "$w is not a root on this host"
    done

    [ "$(id -u)" -eq 0 ] || die "run as root"
    exec 9>"$LOCK" || die "cannot open $LOCK"
    flock -n 9 || die "another push is running"

    for stream in "${streams[@]}"; do
        src=${stream%%:*} target=${stream#*:} want=1
        if [ ${#only[@]} -gt 0 ]; then
            [[ " ${only[*]} " == *" $target "* ]] || want=0
        fi
        [ "$want" = 1 ] || continue
        push_root "$src" "$target" || { log "$target: FAILED"; failed=1; }
    done

    # A loaded key on the slot means the design has failed.
    status=$(gate status) || die "slot status check failed"
    grep -qx 'keys_loaded 0' <<<"$status" || die "slot reports a loaded key, or status is unreadable"

    [ "$failed" = 0 ] || die "one or more roots failed"
    log "done"
}

main "$@"
