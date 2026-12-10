#!/bin/sh
# Scripted stand-in for an agent CLI in the wip-sandbox-relay take. It reports each state
# change through the real herdr-report shim, the same call an agent's approval hook makes.
# The pauses keep reports apart: the relay restarts its FIFO reader after every report.

report() {
    /tmp/herdr-report report-agent --agent demo --state "$1" --seq "$2" --message "$3"
}

report working 1 'started the task'
echo 'demo agent: working on the task'
sleep 3
report blocked 2 'approval needed for make clean'
sleep 3
printf 'demo agent: run "make clean"? [y/N] '
read -r answer
case $answer in
    y|Y) ;;
    *)
        echo 'demo agent: not approved, stopping'
        report idle 3 'stopped without approval'
        exit 1
        ;;
esac
report working 3 'approved'
echo 'demo agent: approved, continuing'
sleep 3
echo 'demo agent: done'
report idle 4 'finished'
