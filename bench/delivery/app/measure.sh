#!/bin/bash
# measure.sh TRACK LABEL: runs the chat scenario, samples the loader's RSS
# (KB) every second into LABEL.rss, output into LABEL.log.
TRACK=$1 taskset -c 6-11 mix stampede.run loadtest/chat.exs > $2.log 2>&1 &
pid=$!
: > $2.rss
while kill -0 $pid 2>/dev/null; do
  ps -o rss= -p $pid >> $2.rss 2>/dev/null
  sleep 1
done
