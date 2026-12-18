; Table headers
[
  (table
    [
      (bare_key)
      (quoted_key)
      (dotted_key)
    ] @type)
  (table_array_element
    [
      (bare_key)
      (quoted_key)
      (dotted_key)
    ] @type)
]

; Pair keys
(pair
  [
    (bare_key)
    (quoted_key)
    (dotted_key)
  ] @property)

; Literals
(boolean) @boolean

(string) @string

(escape_sequence) @string.escape

[
  (integer)
  (float)
] @number

[
  (offset_date_time)
  (local_date_time)
  (local_date)
  (local_time)
] @string.special

(comment) @comment

"=" @operator
