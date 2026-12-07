#!/bin/bash
# The tracking-cost A/B: three rounds of untracked, tracked without full
# sweeps, and tracked with them, each through measure.sh. The middle runs
# were taken with a switch, TEMP_NO_SWEEP, that only existed in Stampede
# while this was measured. With Stampede as it is, they run like the third.
for i in 1 2 3; do
  ./measure.sh 0 ab_u$i
  TEMP_NO_SWEEP=1 ./measure.sh 1 ab_tn$i
  ./measure.sh 1 ab_ts$i
done
