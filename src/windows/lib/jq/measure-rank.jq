# One device-local ordering shared by every pool: the same bounded 0..100
# quality the comparison and the POSIX device ranking use (60 reliability,
# 25 latency, 15 throughput). Higher is better; this is the final stage of
# the measurement and build.jq consumes its output and its score field. A
# complete weak-network sample may have no eligible row.
def quality:
  60 * .reliability
  + 25 / (1 + .rtt / 0.5)
  + 15 / (1 + 1048576 / .speed);
map(if .eligible == true then . + {score: quality} else . end)
| sort_by(if .eligible == true then [0, -(.score // 0), (.tag // "")] else [1, 0, ""] end)
