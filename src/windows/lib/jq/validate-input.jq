# From the package root (use -n to handle empty or malformed first input):
# jq -nc -L core -L schema --arg kind devices -f core/validate-input.jq input.json
# Exit 0 only on success; stdout carries one result object.
include "canonical-json";
import "devices.schema" as $devices_schemas;
import "rules.schema" as $rules_schemas;
import "snapshot.schema" as $snapshot_schemas;

def issue($path; $code): {path: $path, code: $code};
def is_type($t):
  if $t == "integer" then
    if type == "number" and isfinite then
      tostring | _decimal_parts | .digits == "" or .point >= (.digits | length)
    else false end
  elif $t == "number" then type == "number" and isfinite
  else type == $t end;

def utc_date_ok:
  [capture("^(?<y>[0-9]{4})-(?<m>[0-9]{2})-(?<d>[0-9]{2})T(?<h>[0-9]{2}):(?<min>[0-9]{2}):(?<s>[0-9]{2})")]
  | if length != 1 then false else
    .[0] | map_values(tonumber)
    | (.y % 4 == 0 and (.y % 100 != 0 or .y % 400 == 0)) as $leap
    | .d <= ([31, (if $leap then 29 else 28 end), 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][.m - 1] // 0)
      and (.s != 60 or (.h == 23 and .min == 59))
  end;

# Only the draft-07 keywords used by the bundled schemas are implemented here.
# In particular unknown *input* properties are ignored, as in the schemas.
def validate_schema($root; $s; $p):
  . as $value
  | if $s["$ref"] then
      validate_schema($root; ($root | getpath($s["$ref"] | split("/")[1:])); $p)
    elif $s.type and (any(($s.type | if type == "array" then .[] else . end); . as $t | $value | is_type($t)) | not) then
      issue($p; "invalid-type")
    else
      (if ($s | has("const")) and . != $s.const then issue($p; "invalid-const") else empty end),
      (if $s.enum and (any($s.enum[]; . == $value) | not) then issue($p; "not-in-enum") else empty end),
      (if $s.oneOf and ([ $s.oneOf[] as $choice
         | select(isempty($value | validate_schema($root; $choice; $p))) ] | length != 1)
       then issue($p; "one-of") else empty end),
      (if $s.not and isempty(validate_schema($root; $s.not; $p)) then issue($p; "not-allowed") else empty end),
      (if type == "object" then
         ($s.required[]? as $k | if has($k) then empty else issue($p + [$k]; "required") end),
         (($s.properties // {}) | to_entries[] | . as $prop
           | $value | select(has($prop.key)) | .[$prop.key]
           | validate_schema($root; $prop.value; $p + [$prop.key]))
       elif type == "array" then
         if ($s.minItems != null) and length < $s.minItems then issue($p; "min-items")
         elif ($s.maxItems != null) and length > $s.maxItems then issue($p; "max-items")
         else
           (if $s.uniqueItems and length != (unique | length) then issue($p; "duplicate-items") else empty end),
           (if $s.items then to_entries[] | . as $item
            | .value | validate_schema($root; $s.items; $p + [$item.key])
            else empty end)
         end
       elif type == "string" then
         if ($s.minLength != null and length < $s.minLength) or ($s.maxLength != null and length > $s.maxLength)
           then issue($p; "invalid-length")
         # Bundled patterns are whole-string matches. Oniguruma `$` may match
         # before a final newline, unlike draft-07's ECMAScript `$`.
         elif $s.pattern and (length as $n | any(match($s.pattern; "s"); .offset == 0 and .length == $n) | not)
           then issue($p; "invalid-pattern")
         elif $s.format == "date-time" and (utc_date_ok | not) then issue($p; "invalid-date-time")
         else empty end
       elif type == "number" then
         if ($s.minimum != null and . < $s.minimum) or ($s.maximum != null and . > $s.maximum)
           then issue($p; "out-of-range") else empty end
       else empty end)
    end;

# FIPS 180-4 SHA-256, using arithmetic on exact 32-bit words (jq has no
# native bitwise operators). Tables implement bitwise operations by nibble.
def sha_tables:
  [range(33) | pow(2; .)] as $p
  | [range(16) as $a | range(16) as $b
    | reduce range(4) as $i ([0,0];
        ($a / $p[$i] | floor % 2) as $x | ($b / $p[$i] | floor % 2) as $y
        | .[0] += ($x + $y) % 2 * $p[$i] | .[1] += ($x * $y * $p[$i]))] as $lookup
  | {p: $p, xor: ($lookup | map(.[0])), and: ($lookup | map(.[1]))};
def bitop($a; $b; $lut; $p):
  reduce range(0; 32; 4) as $n (0;
    $p[$n] as $w | . + $w * $lut[(($a / $w | floor % 16) * 16) + ($b / $w | floor % 16)]);
def bx($a; $b; $t): bitop($a; $b; $t.xor; $t.p);
def ba($a; $b; $t): bitop($a; $b; $t.and; $t.p);
def shr($x; $n; $p): $x / $p[$n] | floor;
def ror($x; $n; $p): shr($x; $n; $p) + (($x % $p[$n]) * $p[32 - $n]);
def sigma($x; $i; $j; $k; $rotate; $t):
  bx(bx(ror($x; $i; $t.p); ror($x; $j; $t.p); $t);
     (if $rotate then ror($x; $k; $t.p) else shr($x; $k; $t.p) end); $t);

def utf8_bytes:
  [explode[] | if . < 128 then .
    elif . < 2048 then (192 + (. / 64 | floor)), (128 + . % 64)
    elif . < 65536 then (224 + (. / 4096 | floor)), (128 + (. / 64 | floor % 64)), (128 + . % 64)
    else (240 + (. / 262144 | floor)), (128 + (. / 4096 | floor % 64)),
         (128 + (. / 64 | floor % 64)), (128 + . % 64) end];

def sha256($t):
  [1116352408,1899447441,3049323471,3921009573,961987163,1508970993,2453635748,2870763221,
   3624381080,310598401,607225278,1426881987,1925078388,2162078206,2614888103,3248222580,
   3835390401,4022224774,264347078,604807628,770255983,1249150122,1555081692,1996064986,
   2554220882,2821834349,2952996808,3210313671,3336571891,3584528711,113926993,338241895,
   666307205,773529912,1294757372,1396182291,1695183700,1986661051,2177026350,2456956037,
   2730485921,2820302411,3259730800,3345764771,3516065817,3600352804,4094571909,275423344,
   430227734,506948616,659060556,883997877,958139571,1322822218,1537002063,1747873779,
   1955562222,2024104815,2227730452,2361852424,2428436474,2756734187,3204031479,3329325298] as $k
  | $t.p[32] as $mod
  | utf8_bytes | length as $len
  | . + [128] + [range((55 - $len % 64 + 64) % 64) | 0]
      + [range(7; -1; -1) as $i | (8 * $len / pow(256; $i)) | floor % 256]
  | . as $padded
  | reduce range(0; length; 64) as $off (
      [1779033703,3144134277,1013904242,2773480762,1359893119,2600822924,528734635,1541459225];
      . as $state
      | reduce range(16;64) as $j (
          [range($off; $off + 64; 4) as $j | $padded[$j:$j+4] | reduce .[] as $b (0; . * 256 + $b)];
          . + [((.[ $j - 16 ] + sigma(.[ $j - 15 ]; 7; 18; 3; false; $t)
                            + .[ $j - 7 ] + sigma(.[ $j - 2 ]; 17; 19; 10; false; $t)) % $mod)])
      | . as $w
      | reduce range(64) as $j ($state;
          .[0] as $a | .[1] as $b | .[2] as $c | .[3] as $d
          | .[4] as $e | .[5] as $f | .[6] as $g | .[7] as $h
          | bx($g; ba($e; bx($f; $g; $t); $t); $t) as $ch
          | bx(ba($a; $b; $t); ba($c; bx($a; $b; $t); $t); $t) as $maj
          | (($h + sigma($e; 6; 11; 25; true; $t) + $ch + $k[$j] + $w[$j]) % $mod) as $t1
          | ((sigma($a; 2; 13; 22; true; $t) + $maj) % $mod) as $t2
          | [($t1 + $t2) % $mod, $a, $b, $c, ($d + $t1) % $mod, $e, $f, $g])
      | [range(8) as $j | (.[$j] + $state[$j]) % $mod])
  | [ .[] as $x | range(28; -1; -4) as $i | (($x / $t.p[$i]) | floor % 16) ]
  | map(. as $i | "0123456789abcdef"[$i:$i+1]) | join("");

def snapshot_errors:
  (if .snapshot_id != ("v" + (.version | canonical_json) + "-" + .content_hash)
     then issue(["snapshot_id"]; "snapshot-id-mismatch") else empty end),
    (sha_tables as $t
     | (if (snapshot_content | canonical_json | sha256($t) | .[:12]) != .content_hash
        then issue(["content_hash"]; "snapshot-hash-mismatch") else empty end),
       (.nodes | to_entries[] | . as $node | ["nodes", .key, "digest"] as $path
        | (try {computed: (.value.outbound | canonical_json | sha256($t))} catch {}) as $result
        | if $result.computed == null then issue($path; "snapshot-outbound-not-canonicalizable")
          elif $result.computed != $node.value.digest then issue($path; "snapshot-digest-mismatch")
          else empty end));

def inventory_errors:
  .devices | to_entries | group_by(.value.id)[] | select(length > 1)
  | .[] | issue(["devices", .key, "id"]; "duplicate-device-id");

def rules_errors:
  .pools | to_entries | group_by(.value.name)[] | select(length > 1)
  | .[] | issue(["pools", .key, "name"]; "duplicate-pool-name");

# Per-device relay switches. Absent means off. An enabled entry must be
# complete: either the controller-side profile reference (inventory) or the
# fully resolved parameters (published bundle). "Enabled but nothing to dial"
# is an error, never a silent downgrade to a direct chain.
def nonempty_string: (type == "string") and (length > 0);
def relay_params_errors($p; $path):
  if ($p | type) != "object" then issue($path; "relay-incomplete")
  elif (($p.host | nonempty_string) | not) then issue($path + ["host"]; "invalid-relay")
  elif (($p.port | is_type("integer")) | not) or $p.port < 1 or $p.port > 65535
    then issue($path + ["port"]; "invalid-relay")
  elif $p.protocol != "shadowsocks" then issue($path + ["protocol"]; "invalid-relay")
  # Only the method the relay template speaks is accepted.
  elif $p.method != "2022-blake3-aes-256-gcm"
    then issue($path + ["method"]; "invalid-relay")
  # A 32-byte key is exactly 44 base64 characters: 43 data characters + '='.
  elif (($p.password | type) != "string")
       or (($p.password | test("\\A[A-Za-z0-9+/]{43}=\\z")) | not)
    then issue($path + ["password"]; "invalid-relay")
  elif $p.network != "tcp" then issue($path + ["network"]; "invalid-relay")
  else empty end;
def pool_relay_errors:
  (.devices | to_entries[] | .key as $i
   | .value | objects | (.pool_relays // {}) | to_entries[]
   | .key as $pool | .value as $entry
   | ["devices", $i, "pool_relays", $pool] as $path
   | if ($pool | test("^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$") | not)
     then issue($path; "invalid-pool-name")
     elif ($entry | type) != "object" then issue($path; "invalid-relay")
     elif ($entry.enabled | type) != "boolean" then issue($path + ["enabled"]; "invalid-type")
     elif ($entry.enabled | not) then empty
     elif ($entry.relay | type) == "object"
       then relay_params_errors($entry.relay; $path + ["relay"])
     elif ($entry.profile | nonempty_string) then empty
     else issue($path; "relay-incomplete") end);

def verified_device_refs:
  [.devices[] | (.owner_rules, .inbounds, .dns) | objects | .ref // empty] | unique;

def rejected($code): {ok: false, errors: [$code]};
def validate_input($kind; $schema):
  [validate_schema($schema; $schema; [])] as $structural
  | (if $structural != [] then $structural
     elif $kind == "snapshot" then [snapshot_errors]
     elif $kind == "devices" then [inventory_errors, pool_relay_errors]
     elif $kind == "rules" then [rules_errors]
     else [] end)
    as $errors
  | if $errors != [] then {ok: false, errors: ($errors | map(.code) | unique)}
    elif $kind == "devices" and $ARGS.named.emit_refs == "yes" then
      verified_device_refs | if length > 0 then {ok: true, refs: .} else {ok: true} end
    else {ok: true} end;

def documents:
  # Under -n there is no implicit input (line number 0). In default mode
  # retain the first implicit input, even if its JSON value is null.
  if input_line_number == 0 then [limit(2; inputs)]
  else [., limit(1; inputs)] end;

($ARGS.named.kind // "") as $kind
| (if $kind != "devices" and $kind != "rules" and $kind != "snapshot" then
     rejected("missing-or-invalid-kind")
   else
     ({devices: $devices_schemas[0], rules: $rules_schemas[0], snapshot: $snapshot_schemas[0]}[$kind]) as $schema
     | (try documents catch null)
     | if . == null then rejected("invalid-json")
       elif length == 0 then rejected("missing-document")
       elif length > 1 then rejected("multiple-documents")
       else .[0] | try validate_input($kind; $schema) catch rejected("validation-error")
       end
   end)
# Stop jq's outer per-input loop, including on a successful default-mode run.
| if .ok then ., halt else ., ("" | halt_error(1)) end
