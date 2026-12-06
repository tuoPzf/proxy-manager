# One device-local ordering shared by every pool: the same three weights the
# POSIX device ranking uses (0.4 latency, 0.4 speed, 0.2 reliability). This is
# the final stage of the measurement; build.jq consumes its output and its
# score field. An input with no eligible row is an error, not an empty pool: the
# caller records a failed measurement and the running service is left alone.
map(select(.eligible)) as $good |
if ($good | length) == 0 then error("no eligible measurements; keep current config") else
($good | map(.rtt) | min) as $br |
($good | map(.speed) | max) as $bs |
map(if .eligible then . + {score: (
    0.4 * (.rtt / $br) +
    0.4 * ($bs / .speed) +
    0.2 * (1 / ([.reliability, 0.1] | max)))} else . end) |
sort_by(if .eligible then [0, .score] else [1, 0] end)
end
