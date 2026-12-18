; Types
[
  (true)
  (false)
] @boolean

(null) @constant.builtin

(number) @number

(string) @string

(escape_sequence) @string.escape

; Object keys are visually distinct from string values
(pair
  key: (string) @property)

; Comments
(comment) @comment
