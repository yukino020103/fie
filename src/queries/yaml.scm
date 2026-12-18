; Data types
(boolean_scalar) @boolean
(null_scalar) @constant.builtin
(timestamp_scalar) @string.special

[
  (integer_scalar)
  (float_scalar)
] @number

[
  (double_quote_scalar)
  (single_quote_scalar)
  (block_scalar)
  (string_scalar)
] @string

(escape_sequence) @string.escape

(comment) @comment

; Anchors, aliases, tags and directives
[
  (anchor_name)
  (alias_name)
] @label

(tag) @type

[
  (yaml_directive)
  (tag_directive)
  (reserved_directive)
] @attribute

; Mapping keys are visually distinct from scalar values
(block_mapping_pair
  key: (flow_node
    [
      (double_quote_scalar)
      (single_quote_scalar)
    ] @property))

(block_mapping_pair
  key: (flow_node
    (plain_scalar
      [
        (string_scalar)
        (integer_scalar)
        (float_scalar)
        (boolean_scalar)
        (null_scalar)
        (timestamp_scalar)
      ] @property)))

(flow_pair
  key: (flow_node
    [
      (double_quote_scalar)
      (single_quote_scalar)
    ] @property))

(flow_pair
  key: (flow_node
    (plain_scalar
      [
        (string_scalar)
        (integer_scalar)
        (float_scalar)
        (boolean_scalar)
        (null_scalar)
        (timestamp_scalar)
      ] @property)))

[
  "*"
  "&"
  "---"
  "..."
] @punctuation.special
