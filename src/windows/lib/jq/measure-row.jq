# One measurement row, byte-for-byte the shape core/sample.sh publishes.
#
# jq -n -c -e --argjson i INDEX --argjson rounds N
#    --rawfile lat lat.txt --rawfile down down.txt --rawfile trace trace.txt
#    --slurpfile default default-sites.json --slurpfile sites site-results.ndjson
#    -f measure-row.jq
#
# lat/down hold one number per successful request; trace is the raw body of the
# country lookup (loc=/ip= lines); site-results is one {key,value} per enabled
# pool. The row is keyed by the snapshot index and carries exactly the scoring
# input fields the shared ordering reads: rtt, speed, latency_successes,
# download_successes, reliability, eligible, country, ip and the per-pool
# reachability maps.
def numbers: split("\n") | map(select(length > 0) | tonumber) | sort;
def median: length as $n | if $n == 0 then null elif $n % 2 == 1 then .[($n / 2 | floor)]
    else (.[($n / 2) - 1] + .[($n / 2)]) / 2 end;
def traceval($k): [$trace | split("\n")[] | rtrimstr("\r") | select(startswith($k)) | ltrimstr($k)]
    | if length == 1 then .[0] else "" end;
($lat | numbers) as $l | ($down | numbers) as $d |
($default[0] + ($sites | from_entries)) as $s | ($l | median) as $r | ($d | median) as $b |
{key: ($i | tostring), value: {
    measured: true, probe_addr: null,
    country: (traceval("loc=") | if test("^[A-Z]{2}$") then . else "" end),
    ip: (traceval("ip=") | if test("^([0-9]{1,3}\\.){3}[0-9]{1,3}$|^[0-9A-Fa-f.]*:[0-9A-Fa-f.:]+$") then . else "" end),
    rtt: $r, speed: $b,
    latency_successes: ($l | length), download_successes: ($d | length),
    reliability: ((($l | length) + ($d | length)) / (3 + $rounds)),
    eligible: (($l | length) >= 1 and ($d | length) >= 1 and $r > 0 and $b > 0),
    sites: ($s | map_values(.ok)), http: ($s | map_values(.code)),
    site_attempts: ($s | map_values(.attempts)), site_successes: ($s | map_values(.successes))}}
