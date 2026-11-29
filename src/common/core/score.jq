# One device-local ordering shared by all pools. The three weights are the
# v2 policy defaults; this generation's rules have no weights override.
map(select(.eligible)) as $good |
if ($good|length)==0 then error("no eligible measurements; keep current config") else
($good|map(.rtt)|min) as $br |
($good|map(.speed)|max) as $bs |
map(if .eligible then . + {score:(
    0.4 * (.rtt/$br) +
    0.4 * ($bs/.speed) +
    0.2 * (1/([.reliability,0.1]|max)))} else . end) |
sort_by(if .eligible then [0,.score] else [1,0] end)
end
