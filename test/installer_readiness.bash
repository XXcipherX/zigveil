# Sourced via BASH_ENV only for the two-worker update in installer_e2e.py.
unset BASH_ENV

find() {
    if [[ "$1" == /proc/*/fd ]]; then
        printf '%s\n' "$1" >> "$PROBE_LOG"
        if (( $(wc -l < "$PROBE_LOG") <= 2 )); then
            # Two observations of one listener, also visible via a duplicate
            # descriptor, must never count as two distinct worker listeners.
            command find "$@" | awk '/^socket:\[/ && !seen++ { print; print }'
            return
        fi
    fi
    command find "$@"
}

sleep() {
    # Restart between the first complete sample and the next poll. The new
    # process must provide two complete samples of its own.
    if [[ -s "$PROBE_LOG" && ! -e "$PROBE_LOG.restarted" ]] && (( $(wc -l < "$PROBE_LOG") == 3 )); then
        docker restart zigveil > "$PROBE_LOG.restarted"
    fi
    command sleep "$@"
}
