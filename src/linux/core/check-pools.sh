#!/bin/sh
# Usage: check-pools.sh CONFIG RULES [socks5h://127.0.0.1:PORT]
# Read-only. Three exit states, same as platform/windows/health.ps1:
#   0 = every enabled pool was proved by its own probe (and the local rule);
#   2 = degraded: some populated pool is unverified (no pool-owned probe
#       evidence), or a fallback / fail-closed pool is empty by design;
#   1 = a real failure (probe unreachable or answered wrongly, invalid input).
# HEALTH/POOLS/PROTECTED retain the v2 shape; SITE adds one line per pool and
# UNVERIFIED lists the populated pools that 0 could not stand for.
# Diversity is unverified (0 lower bound).
#
# Probe paths, in order of preference:
#   - populated pool with a pm:probe:<name> path ahead of pm:health: the pool's
#     own balancer carries the probe, so a 200 proves that pool is usable.
#   - populated pool without that path: reported as unverified, never healthy,
#     so the check is degraded (2) instead of claiming a clean 0.
#     The auto health listener cannot stand in for a site pool.
#   - fallback pool (no site rule): pool traffic really goes to auto, so the
#     auto probe is the pool's own path.
#   - empty fail-closed pool (empty_policy=block): structure only, no HTTP.
#     A 200 through auto says nothing about a blackholed pool.
set -u
JQ=${JQ:-jq}
CURL=${CURL:-curl}
fail() { printf '%s\n' 'HEALTH openai=unknown claude=unknown local=invalid'; exit 1; }
[ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail
cfg=$1 rules=$2
port=$("$JQ" -er '[.inbounds[] | select(.tag=="pm-health-socks")] | select(length==1) | .[0]
    | select(.listen=="127.0.0.1" and .protocol=="socks" and .settings.auth=="noauth" and .settings.udp==false)
    | .port | select(type=="number" and floor==. and .>=1 and .<=65535)' "$cfg" 2>/dev/null) || fail
proxy=socks5h://127.0.0.1:$port
[ "${3:-$proxy}" = "$proxy" ] || fail

# Structural plan. Every enabled pool must be accountable: a fail-closed pool
# needs its blackhole guard and no member, a populated pool needs its own
# balancer plus a member set that the selector actually covers. Any structural
# mismatch is a real fault (exit 1), never a silent skip.
plan=$("$JQ" -er --slurpfile r "$rules" '
  def one: select(length==1)|.[0];
  def members($c;$n):
    [$c.outbounds[]? | select((.tag|type)=="string")
     | select(.tag|startswith("pm-"+$n+"-"))
     | select(.protocol != "blackhole" and .tag != ("pm-"+$n+"-blocked"))];
  . as $c | ($r|one) as $p | select(($p.pools|type)=="array")
  | select([$c.routing.balancers[]? | select(.tag=="auto")] | length==1)
  | select(any($c.routing.rules[]; .ruleTag=="pm:health"))
  | select(any($c.routing.rules[]; .ruleTag=="pm:default"))
  | ([$c.routing.rules[] | .ruleTag] | index("pm:health")) as $health_ix
  | [$p.pools[] | select(.enabled != false) | . as $s | $s.name as $n
     | ("pm:site:"+$n) as $rt
     | [$c.routing.rules[] | select(.ruleTag==$rt)] as $rule
     | (members($c;$n)) as $m
     | [$c.routing.balancers[]? | select(.tag==$n)] as $b
     | [$c.routing.rules[] | select(.ruleTag==("pm:probe:"+$n))] as $pr
     | if ($rule|length)==0 then
         if ($s.empty_policy // "fallback") == "block" then error("missing fail-closed site rule")
         else {name:$n,mode:"fallback",probe:"auto",num:0} end
       elif ($rule|length)!=1 then error("invalid site rule count")
       elif (($rule[0]|keys) - ["type","domain","balancerTag","outboundTag","ruleTag"] | length)!=0
       then error("invalid site rule shape")
       elif (($rule[0].balancerTag // null) == $n) then
         if ($m|length)==0 then error("populated pool without members")
         elif ($b|length)!=1 then error("missing pool balancer")
         elif ($b[0].selector|type)!="array" or ($b[0].selector|length)==0 then error("invalid selector")
         elif ([$b[0].selector[]|strings]|sort) != ([$m[].tag]|sort) then error("selector does not cover members")
         elif ($b[0].strategy.type // "") != "leastPing" then error("invalid balancer strategy")
         elif ($pr|length)==0 then {name:$n,mode:"populated",probe:"none",num:($m|length)}
         elif ($pr|length)!=1
           or $pr[0].inboundTag != ["pm-health-socks"]
           or $pr[0].balancerTag != $n
           or $pr[0].domain != $rule[0].domain
           or ([$c.routing.rules[] | .ruleTag] | index("pm:probe:"+$n)) >= $health_ix
         then error("invalid probe path")
         else {name:$n,mode:"populated",probe:"path",num:($m|length)} end
       elif (($rule[0].outboundTag // null) == ("pm-"+$n+"-blocked"))
            and ([$c.outbounds[] | select(.tag==("pm-"+$n+"-blocked") and .protocol=="blackhole")]|length)==1
            and ($m|length)==0
       then {name:$n,mode:"blocked",probe:"none",num:0}
       else error("invalid site rule") end] as $sites
  | [($sites[] | [.name,.mode,.probe,(.num|tostring)] | @tsv)] | join("\n")' "$cfg" 2>/dev/null) || fail

probe() {
    rc=0
    code=$("$CURL" --disable --globoff --silent --noproxy '' --proxy "$proxy" \
        --max-time 8 -o /dev/null -w '%{http_code}' -- "$1" 2>/dev/null) || rc=$?
}
site_url() {
    "$JQ" -er --arg n "$1" '.pools[] | select(.name==$n) | .site.url
        | select(type=="string" and startswith("https://"))' "$rules" 2>/dev/null
}
# A probe only proves its pool if the request host really falls inside the
# probed rule domain list; otherwise the request takes another path (auto) and
# the answer must not be attributed to this pool.
host_covered() {
    "$JQ" -e --arg n "$1" --arg u "$2" '
      def m($h;$d):
        if ($d|startswith("domain:")) then ($d|ltrimstr("domain:")) as $x
          | $h==$x or ($h|endswith("."+$x))
        elif ($d|startswith("full:")) then $h == ($d|ltrimstr("full:"))
        else $h==$d or ($h|endswith("."+$d)) end;
      ($u|capture("^https://(?<h>[^/:]+)").h) as $h
      | (.pools[] | select(.name==$n) | .domains) as $ds
      | ($ds|type)=="array" and any($ds[]; m($h;.))' "$rules" >/dev/null 2>&1
}
url=$("$JQ" -er '.probe.latency_url | select(type=="string" and startswith("https://"))' "$rules" 2>/dev/null) || fail
probe "$url"
result=0 local_status=healthy
if [ "$rc" -ne 0 ] || { [ "$code" != 200 ] && [ "$code" != 204 ]; }; then
    result=1 local_status=unreachable
fi
openai=unknown claude=unknown extra= pools= details= unv=
tab=$(printf '\t')
while IFS="$tab" read -r name mode pkind count; do
    [ -n "$name" ] || continue
    status=
    case $mode in
        blocked)
            # No HTTP probe: an empty fail-closed pool answers nothing itself,
            # and any 200 through auto belongs to another route.
            status=empty
            [ "$result" -ne 0 ] || result=2
            ;;
        fallback)
            url=$(site_url "$name") || fail
            probe "$url"
            if [ "$rc" -eq 0 ] && "$JQ" -e --arg n "$name" --arg c "$code" \
                '.pools[] | select(.name==$n) | any(.site.codes[];tostring==$c)' "$rules" >/dev/null 2>&1; then
                status=fallback
                [ "$result" -ne 0 ] || result=2
            else
                status=unreachable
                result=1
            fi
            ;;
        populated)
            url=$(site_url "$name") || fail
            if [ "$pkind" != path ] || ! host_covered "$name" "$url"; then
                # No pool-owned probe path (or the URL host is outside the
                # pool domains): this pool is not evidenced by the auto probe.
                # Never healthy, so the whole check is degraded (2); an
                # already-seen real failure (1) keeps its more severe meaning.
                status=unverified
                unv="$unv $name"
                [ "$result" -ne 0 ] || result=2
            else
                probe "$url"
                if [ "$rc" -eq 0 ] && "$JQ" -e --arg n "$name" --arg c "$code" \
                    '.pools[] | select(.name==$n) | any(.site.codes[];tostring==$c)' "$rules" >/dev/null 2>&1; then
                    status=healthy
                else
                    status=unreachable
                    result=1
                fi
            fi
            ;;
        *)
            fail
            ;;
    esac
    pools="$pools $name=$count/0"
    details="${details:+$details\n}SITE $name mode=$mode path=$pkind status=$status"
    case $name in
        openai) openai=$status ;;
        claude) claude=$status ;;
        *) extra="$extra $name=$status" ;;
    esac
done <<EOF
$plan
EOF
printf 'HEALTH openai=%s claude=%s local=%s\n' "$openai" "$claude" "$local_status"
[ -z "$details" ] || printf '%b\n' "$details"
[ -z "$pools" ] || printf 'POOLS%s\n' "$pools"
[ -z "$extra" ] || printf 'PROTECTED%s\n' "$extra"
[ -z "$unv" ] || printf 'UNVERIFIED%s\n' "$unv"
exit "$result"
