#!/usr/bin/env bash
# Claude Code PreToolUse hook (matcher: Bash). Makes a Bash command that runs over ssh and signals or stops something ask the user first, even though
# the project allows Bash(*). It never blocks: it returns permissionDecision "ask" with the reason, so the user decides.
#
# Why: on 2026-11-28 a SIGHUP sent to the PID that `pelagos ps` lists for the blackbox exporter hit an intermediate `pelagos` process (the container's parent, with the same command line as the compose supervisor) instead of the exporter, and took the
# exporter down. The check and the kill were in one command, so the check could not stop anything. See home-network/monitoring.md ("Changing the monitoring config").
#
# Matches a command that contains an `ssh` word AND any of:
#   kill / pkill / killall (as commands), systemctl [opts] kill, pelagos stop|kill|restart|rm
# False positives (for example a grep for the word "kill" over ssh) only cost one confirmation. Not covered: kubectl exec ... kill (add it here if wanted),
# local kill without ssh (the problem is signalling production hosts).
# Test: echo '{"tool_input":{"command":"ssh h kill -HUP 1"}}' | scripts/claude-hooks/guard-remote-kill.sh
set -u
cmd=$(jq -r '.tool_input.command // ""' 2>/dev/null) || exit 0
[ -n "$cmd" ] || exit 0
word='(^|[^[:alnum:]_./-])'      # start of a word: not part of a path or a longer name
end='([^[:alnum:]_-]|$)'
printf '%s' "$cmd" | grep -Eq "${word}ssh${end}" || exit 0
what=""
printf '%s' "$cmd" | grep -Eq "${word}(kill|pkill|killall)${end}" && what="kill/pkill/killall"
printf '%s' "$cmd" | grep -Eq "${word}systemctl[[:space:]]+(-[^[:space:]]+[[:space:]]+)*kill${end}" && what="systemctl kill"
printf '%s' "$cmd" | grep -Eq "${word}pelagos[[:space:]]+(stop|kill|restart|rm)${end}" && what="pelagos stop/kill/restart/rm"
[ -n "$what" ] || exit 0
reason="Remote ${what} over ssh. Confirm the target first, in a SEPARATE command: ps -o pid,args -p <PID> must show the process you mean (the PID column of 'pelagos ps' is the container's parent, an intermediate pelagos process whose command line reads 'pelagos compose up ...', not the workload: signalling it kills the container). Prefer a documented path: systemctl restart <owning unit>, an HTTP /-/reload, or the apply script. See home-network/monitoring.md."
jq -n --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
