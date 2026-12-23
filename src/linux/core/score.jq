# One device-local ordering shared by all pools, the comparison and the
# controller's snapshot selection. The bounded 0..100 score is the same
# 60/25/15 quality: 60 reliability, 25 latency, 15 throughput. Higher is
# better; eligible rows come first in descending score order and a complete
# weak-network sample may still have no eligible row.
def quality:
  60 * .reliability
  + 25 / (1 + .rtt / 0.5)
  + 15 / (1 + 1048576 / .speed);
map(if .eligible == true then . + {score: quality} else . end)
| sort_by(if .eligible == true then [0, -(.score // 0), (.tag // "")] else [1, 0, ""] end)
