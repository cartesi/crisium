#!/bin/bash
# Runs a PRT player and relaunches it whenever it exits, recording its process id in the first
# argument's file. Stopping the supervisor stops the player. A player that exits with the code of
# a fatal error is not relaunched, since it would fail the same way, and the supervisor exits with
# that code. Relaunches wait 1 second, twice as long after each run shorter than a minute, up to a
# minute.
# Usage: crisium-avert.sh PID_FILE COMMAND [ARGUMENT...]
set -u
# The exit codes of crisium's fatal errors, as the crisium.errors module defines them: crisium was
# launched wrong, its own files are damaged, or the chain contradicts what it recorded.
EXIT_SETUP_ERROR=3
EXIT_STATE_ERROR=4
EXIT_CHAIN_ERROR=5
# Each run of the player leads a process group of its own, which the machine servers it spawns
# join. The group is ended with the player, so no server outlives it.
set -m
pid_file=${1:?missing pid file}
shift
child=
delay=1
trap '[ -z "$child" ] || kill -TERM -- "-$child" 2> /dev/null; exit 0' TERM INT
while :; do
    started=$SECONDS
    "$@" &
    child=$!
    # Renaming replaces the file at once, so a reader sees the previous process id or this one, never
    # an empty file.
    echo "$child" > "$pid_file.tmp"
    mv -f "$pid_file.tmp" "$pid_file"
    status=0
    wait "$child" || status=$?
    kill -KILL -- "-$child" 2> /dev/null
    case $status in
        "$EXIT_SETUP_ERROR" | "$EXIT_STATE_ERROR" | "$EXIT_CHAIN_ERROR")
            echo "Player exited with status $status, which a relaunch cannot fix. Stopping." >&2
            exit "$status"
            ;;
    esac
    if [ $((SECONDS - started)) -ge 60 ]; then
        delay=1
    fi
    echo "Player exited with status $status. Relaunching in $delay seconds." >&2
    sleep "$delay"
    delay=$((delay * 2 > 60 ? 60 : delay * 2))
done
