#!/bin/sh
# upssched CMDSCRIPT inside the NUT container: the on-battery timer fired -> raise FSD on the
# master upsmon so every slave (TrueNAS, the Spark) is told to shut down.
# upssched runs detached from the container's stdout, so write to PID 1's stderr: that is what
# `pelagos logs <container>` shows after an outage.
log() { echo "$(date -Is) upssched-cmd: $*" > /proc/1/fd/2 2>/dev/null || echo "$*" >&2; }
case "$1" in
  fsd)
    log "on battery long enough, raising FSD"
    upsmon -c fsd
    ;;
  *) log "ignoring $1" ;;
esac
