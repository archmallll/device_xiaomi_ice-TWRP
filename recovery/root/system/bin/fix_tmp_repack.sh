#!/system/bin/sh

LOG_FILE=/tmp/fix_tmp_repack.log

log() {
    if [ -L "$LOG_FILE" ] || { [ -e "$LOG_FILE" ] && [ ! -f "$LOG_FILE" ]; }; then
        printf '%s\n' "WARNING: not writing to non-regular log path $LOG_FILE" >&2
    else
        printf '%s\n' "$*" >> "$LOG_FILE"
    fi
    printf '%s\n' "$*"
}

is_mounted() {
    awk -v path="$1" '$2 == path { found = 1 } END { exit !found }' /proc/mounts
}

df_values() {
    df -k "$1" 2>/dev/null | awk 'NR == 2 { print $2, $4; found = 1 } END { if (!found) exit 1 }'
}

directory_nonempty() {
    for child in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        if [ -e "$child" ] || [ -L "$child" ]; then
            return 0
        fi
    done
    return 1
}

tmp_status() {
    mount_info=$(awk '$2 == "/tmp" { print $3, $4; exit }' /proc/mounts)
    set -- $mount_info
    mount_type=${1:-not-mounted}
    mount_options=${2:-}
    values=$(df_values /tmp) || values="unknown unknown"
    set -- $values
    log "tmp: type=$mount_type options=$mount_options total_kb=${1:-unknown} available_kb=${2:-unknown}"
}

mounted_type() {
    awk -v path="$1" '$2 == path { print $3; exit }' /proc/mounts
}

directory_in_use() {
    checked_dir=$1
    for proc_entry in /proc/[0-9]*; do
        [ -d "$proc_entry" ] || continue
        for ref in "$proc_entry"/cwd "$proc_entry"/root "$proc_entry"/fd/*; do
            [ -L "$ref" ] || continue
            ref_target=$(readlink "$ref" 2>/dev/null) || continue
            case "$ref_target" in
                "$checked_dir"|"$checked_dir"/*) return 0 ;;
            esac
        done
    done
    return 1
}

clean_directory() {
    clean_dir=$1
    if is_mounted "$clean_dir"; then
        log "WARNING: keeping mounted directory $clean_dir"
        return 1
    fi
    if [ -L "$clean_dir" ]; then
        log "WARNING: keeping symlink $clean_dir"
        return 1
    fi
    [ -d "$clean_dir" ] || return 0
    if directory_in_use "$clean_dir"; then
        log "WARNING: keeping directory in use: $clean_dir"
        return 1
    fi
    special_files=$(find "$clean_dir" ! -type f ! -type d -print 2>/dev/null)
    if [ -n "$special_files" ]; then
        log "WARNING: keeping directory with special files: $clean_dir"
        return 1
    fi
    rm -rf "$clean_dir" || {
        log "ERROR: failed to remove $clean_dir"
        return 1
    }
    log "Removed stale directory $clean_dir"
    return 0
}

boot_mode() {
    tmp_status
    mount_type=$(mounted_type /tmp)
    if [ "$mount_type" != tmpfs ]; then
        log "Skipping tmpfs remount: /tmp is not a separate tmpfs mount"
        return 0
    fi

    mem_total=$(awk '$1 == "MemTotal:" { print $2; exit }' /proc/meminfo)
    case "$mem_total" in
        ''|*[!0-9]*)
            log "ERROR: unable to read MemTotal from /proc/meminfo"
            return 1
            ;;
    esac

    target_kb=$((mem_total / 2))
    [ "$target_kb" -lt 262144 ] && target_kb=262144
    [ "$target_kb" -gt 524288 ] && target_kb=524288
    current_values=$(df_values /tmp) || {
        log "ERROR: unable to read /tmp capacity with df"
        return 1
    }
    set -- $current_values
    current_kb=$1
    case "$current_kb" in
        ''|*[!0-9]*)
            log "ERROR: invalid /tmp capacity reported by df"
            return 1
            ;;
    esac

    if [ "$current_kb" -lt "$target_kb" ]; then
        log "Remounting /tmp tmpfs to ${target_kb}k (MemTotal=${mem_total}kB)"
        if ! mount -o "remount,size=${target_kb}k" /tmp; then
            log "ERROR: failed to remount /tmp"
            return 1
        fi
    else
        log "Keeping /tmp size ${current_kb}k; target is ${target_kb}k"
    fi
    tmp_status
}

clean_mode() {
    clean_status=0
    clean_directory /tmp/orangefox || clean_status=1
    clean_directory /tmp/repackorig || clean_status=1
    return "$clean_status"
}

bind_data_mode() {
    values=$(df_values /tmp) || {
        printf '%s\n' "ERROR: unable to read free space on /tmp" >&2
        return 1
    }
    set -- $values
    tmp_available_kb=$2
    case "$tmp_available_kb" in
        ''|*[!0-9]*)
            printf '%s\n' "ERROR: invalid free-space value for /tmp" >&2
            return 1
            ;;
    esac
    if [ "$tmp_available_kb" -ge 196608 ]; then
        printf '%s\n' "Not binding: /tmp has at least 192 MB free (${tmp_available_kb} KB)"
        return 0
    fi

    data_mount=$(awk '$2 == "/data" { print $3, $4; exit }' /proc/mounts)
    set -- $data_mount
    data_type=${1:-}
    data_options=${2:-}
    case "$data_type" in
        f2fs|ext4) ;;
        *)
            printf '%s\n' "ERROR: /data must be mounted as f2fs or ext4 and decrypted (found: ${data_type:-not mounted})" >&2
            return 1
            ;;
    esac
    case ",$data_options," in
        *,rw,*) ;;
        *)
            printf '%s\n' "ERROR: /data is not mounted read-write; decrypt /data first" >&2
            return 1
            ;;
    esac
    if is_mounted /tmp/repackorig; then
        printf '%s\n' "ERROR: /tmp/repackorig is already a mount point" >&2
        return 1
    fi
    if [ -L /data/local/tmp/repackorig ] || [ -L /tmp/repackorig ]; then
        printf '%s\n' "ERROR: refusing to use a symlink as the repack directory" >&2
        return 1
    fi
    if [ -e /tmp/repackorig ] && [ ! -d /tmp/repackorig ]; then
        printf '%s\n' "ERROR: /tmp/repackorig exists and is not a directory" >&2
        return 1
    fi

    values=$(df_values /data) || {
        printf '%s\n' "ERROR: unable to read free space on /data" >&2
        return 1
    }
    set -- $values
    available_kb=$2
    case "$available_kb" in
        ''|*[!0-9]*)
            printf '%s\n' "ERROR: invalid free-space value for /data" >&2
            return 1
            ;;
    esac
    if [ "$available_kb" -lt 262144 ]; then
        printf '%s\n' "ERROR: /data needs at least 256 MB free (available: ${available_kb} KB)" >&2
        return 1
    fi
    if [ ! -d /data/local/tmp ] || [ ! -w /data/local/tmp ]; then
        printf '%s\n' "ERROR: /data/local/tmp is unavailable or not writable; decrypt /data first" >&2
        return 1
    fi
    if [ -d /tmp/repackorig ] && directory_nonempty /tmp/repackorig; then
        printf '%s\n' "ERROR: /tmp/repackorig is not empty; run --clean first" >&2
        return 1
    fi

    mkdir -p /data/local/tmp/repackorig /tmp/repackorig || {
        printf '%s\n' "ERROR: unable to create repack directories" >&2
        return 1
    }
    probe_file=/data/local/tmp/repackorig/.write-test-$$
    if ! (umask 077; : > "$probe_file") || ! rm -f "$probe_file"; then
        printf '%s\n' "ERROR: /data/local/tmp/repackorig is not writable" >&2
        return 1
    fi
    if ! mount -o bind /data/local/tmp/repackorig /tmp/repackorig; then
        printf '%s\n' "ERROR: failed to bind mount repack directory" >&2
        return 1
    fi
    df -h /tmp/repackorig
}

unmount_mode() {
    if is_mounted /tmp/repackorig; then
        if ! umount /tmp/repackorig; then
            printf '%s\n' "ERROR: failed to unmount /tmp/repackorig; keeping data directory" >&2
            return 1
        fi
    fi
    if is_mounted /data/local/tmp/repackorig; then
        printf '%s\n' "ERROR: /data/local/tmp/repackorig is itself a mount point; keeping it" >&2
        return 1
    fi
    if [ -L /data/local/tmp/repackorig ]; then
        printf '%s\n' "ERROR: refusing to remove symlink /data/local/tmp/repackorig" >&2
        return 1
    fi
    if [ -d /data/local/tmp/repackorig ]; then
        special_files=$(find /data/local/tmp/repackorig ! -type f ! -type d -print 2>/dev/null)
        if [ -n "$special_files" ]; then
            printf '%s\n' "ERROR: special files found; keeping /data/local/tmp/repackorig" >&2
            return 1
        fi
        rm -rf /data/local/tmp/repackorig || {
            printf '%s\n' "ERROR: failed to remove /data/local/tmp/repackorig" >&2
            return 1
        }
    fi
    printf '%s\n' "Repack bind mount removed and data directory cleaned"
}

case "${1:---clean}" in
    --boot) boot_mode ;;
    --clean) clean_mode ;;
    --bind-data) bind_data_mode ;;
    --unmount) unmount_mode ;;
    *)
        printf '%s\n' "Usage: $0 [--boot|--clean|--bind-data|--unmount]" >&2
        exit 2
        ;;
esac
