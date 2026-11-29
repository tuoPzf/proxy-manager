# Module; emit exact UTF-8 bytes (no terminal newline):
# jq -L core -jr 'include "canonical-json"; canonical_json' input.json

# Decimal parts with redundant zeros removed. `point` counts the digits before
# the decimal point, relative to the first significant digit.
def _decimal_parts:
  capture("^(?<sign>-?)(?<whole>[0-9]+)(?:\\.(?<frac>[0-9]+))?(?:[eE](?<exp>[+-]?[0-9]+))?$")
  | (.frac // "") as $frac
  | (.whole + $frac) as $raw
  | ($raw | sub("^0+"; "")) as $no_leading
  | {sign, digits: ($no_leading | sub("0+$"; "")),
     point: ((.whole | length) + ((.exp // "0") | tonumber) - ($raw | length) + ($no_leading | length))};

def _decimal_fixed:
  .point as $p | .digits as $d | ($d | length) as $n
  | .sign + (if $p <= 0 then "0." + ("0" * -$p // "") + $d
    elif $p >= $n then $d + ("0" * ($p - $n) // "")
    else $d[:$p] + "." + $d[$p:] end);

def _canonical_number:
  if (isfinite | not) then error("non-finite number") else
    tostring as $text
    | if $text == "-0" then "0"
      elif $text | test("^-?(0|[1-9][0-9]*)$") then $text
      else ($text | _decimal_parts) as $original
      | if $original.digits == "" then "0"
        elif $original.point >= ($original.digits | length) then $original | _decimal_fixed
        # Force jq's shortest binary64 round-trip representation, not spelling
        # preserved by its decimal-literal parser. Use lowercase e, no padded
        # exponent or plus sign; choose fixed notation on equal byte lengths.
        else (. + 0 | tostring | _decimal_parts) as $short
        | if $short.digits == "" then error("number underflows binary64")
          elif $short.point >= ($short.digits | length) then $short | _decimal_fixed
          else ($short | _decimal_fixed) as $fixed
          | ($short | .sign + .digits[:1]
              + (if (.digits | length) > 1 then "." + .digits[1:] else "" end)
              + "e" + (.point - 1 | tostring)) as $scientific
          | if ($fixed | length) <= ($scientific | length) then $fixed else $scientific end
          end
        end
      end
  end;

def canonical_json:
  if type == "object" then
    . as $obj | "{" + ([keys[] as $key | ($key | tojson) + ":" + ($obj[$key] | canonical_json)] | join(",")) + "}"
  elif type == "array" then "[" + (map(canonical_json) | join(",")) + "]"
  elif type == "number" then _canonical_number
  else tojson
  end;

def snapshot_content:
  {schema_version, nodes: [.nodes[] | {tag, source_id, digest, retained}]};
