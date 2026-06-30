# Extracts every translatable text item from an Amazon Connect flow.
# Input : the parsed flow JSON (object with .Actions)
# Args  : --argjson types  <list of text-bearing action types>
# Output: one compact JSON object per item:
#   {idx, type, kind, field, container, attr, text}
#   kind = "param"       -> Parameters[field]
#          "attr_flat"   -> Parameters[container][attr]
#          "attr_nested" -> Parameters[container][attr].Value
.Actions
| to_entries[]
| .key as $idx
| .value as $a
| ($a.Type) as $t
| ($a.Parameters // {}) as $p
| (
    # 1) Play prompt / Get customer input -> Text / SSML (skip $. references)
    ( ["Text","SSML"][] as $k
      | select($types | index($t))
      | ($p[$k]) as $v
      | select(($v | type) == "string")
      | select(($v | gsub("\\s";"") | length) > 0)
      | select(($v | startswith("$.")) | not)
      | {idx:$idx, type:$t, kind:"param", field:$k, container:null, attr:null, text:$v}
    ),

    # 2) Set flow attributes -> FlowAttributes[key].Value
    ( select($t == "UpdateFlowAttributes")
      | ($p.FlowAttributes // {}) | to_entries[]
      | .key as $ak | (.value.Value) as $v
      | select(($v | type) == "string")
      | select(($v | gsub("\\s";"") | length) > 0)
      | select(($v | startswith("$.")) | not)
      | {idx:$idx, type:$t, kind:"attr_nested", field:null, container:"FlowAttributes", attr:$ak, text:$v}
    ),

    # 3) Set contact attributes -> Attributes[key] (string) or Attributes[key].Value
    ( select($t == "UpdateContactAttributes" or $t == "UpdateContactData")
      | ($p.Attributes // {}) | to_entries[]
      | .key as $ak | .value as $vv
      | (
          ( select(($vv | type) == "string")
            | select(($vv | gsub("\\s";"") | length) > 0)
            | select(($vv | startswith("$.")) | not)
            | {idx:$idx, type:$t, kind:"attr_flat", field:null, container:"Attributes", attr:$ak, text:$vv}
          ),
          ( select(($vv | type) == "object" and (($vv.Value // null) | type) == "string")
            | ($vv.Value) as $v
            | select(($v | gsub("\\s";"") | length) > 0)
            | select(($v | startswith("$.")) | not)
            | {idx:$idx, type:$t, kind:"attr_nested", field:null, container:"Attributes", attr:$ak, text:$v}
          )
        )
    )
  )
