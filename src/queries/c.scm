; Variables
(identifier) @variable

; Constants named in capitals
((identifier) @constant
  (#lua-match? @constant "^[A-Z][A-Z0-9_]*$"))

; Follow declarator fields, not array sizes, through common pointer and
; array combinations. Parentheses in e.g. int (*matrix)[n] have no field.
(parameter_declaration
  declarator: [
    (identifier) @variable.parameter
    (_ declarator: (identifier) @variable.parameter)
    (_ declarator: (_ declarator: (identifier) @variable.parameter))
    (_ declarator: (_ declarator: (_ declarator: (identifier) @variable.parameter)))
    (parenthesized_declarator (identifier) @variable.parameter)
    (parenthesized_declarator (_ declarator: (identifier) @variable.parameter))
    (_ declarator: (parenthesized_declarator
      (_ declarator: (identifier) @variable.parameter)))
  ])

(preproc_params
  (identifier) @variable.parameter)

; Labels
(statement_identifier) @label

; Fields
(field_identifier) @property

; Types
(type_identifier) @type

(primitive_type) @type.builtin

(sized_type_specifier) @type

(type_definition
  declarator: (type_identifier) @type.definition)

; Literals
[
  (true)
  (false)
] @boolean

[
  (null)
  "nullptr"
  "NULL"
] @constant.builtin

(number_literal) @number

(string_literal) @string

(char_literal) @character

(escape_sequence) @string.escape

; Functions
(call_expression
  function: (identifier) @function.call)

(call_expression
  function: (field_expression
    field: (field_identifier) @function.call))

(function_declarator
  declarator: (identifier) @function)

(function_declarator
  declarator: (pointer_declarator
    declarator: (identifier) @function))

(preproc_function_def
  name: (identifier) @function.macro)

(enumerator
  name: (identifier) @constant)

; Attributes
(attribute
  name: (identifier) @attribute)

(attribute
  prefix: (identifier) @module)

(attribute_specifier
  (argument_list
    (parenthesized_expression
      (identifier) @attribute)))

(attribute_specifier
  (argument_list
    (identifier) @attribute))

; Preprocessor
[
  "#if"
  "#ifdef"
  "#ifndef"
  "#elif"
  "#elifdef"
  "#elifndef"
  "#else"
  "#endif"
] @keyword.directive

"#include" @keyword.import

"#define" @keyword.directive.define

(preproc_directive) @keyword.directive

(preproc_def
  name: (identifier) @constant.macro)

(preproc_ifdef
  name: (identifier) @constant.macro)

(preproc_elifdef
  name: (identifier) @constant.macro)

(preproc_defined
  (identifier) @constant.macro)

(preproc_include
  path: (identifier) @constant.macro)

(preproc_include
  path: (string_literal) @string.special.path)

(preproc_include
  path: (system_lib_string) @string.special.path)

; Keywords
[
  "if"
  "else"
  "switch"
  "case"
  "default"
] @keyword.conditional

[
  "for"
  "while"
  "do"
  "break"
  "continue"
] @keyword.repeat

"return" @keyword.return

[
  "struct"
  "union"
  "enum"
  "typedef"
] @keyword.type

[
  "auto"
  "const"
  "constexpr"
  "extern"
  "inline"
  "register"
  "restrict"
  "static"
  "thread_local"
  "volatile"
  "_Alignas"
  "_Atomic"
  "_Noreturn"
  "_Nonnull"
  "alignas"
  "noreturn"
  "__extension__"
  "__inline"
  "__inline__"
  "__forceinline"
  "__volatile__"
  "__restrict__"
  "__thread"
  "__declspec"
  "__based"
  "__cdecl"
  "__clrcall"
  "__stdcall"
  "__fastcall"
  "__thiscall"
  "__vectorcall"
  "__unaligned"
  "_unaligned"
] @keyword.modifier

[
  (ms_restrict_modifier)
  (ms_signed_ptr_modifier)
  (ms_unsigned_ptr_modifier)
  (ms_unaligned_ptr_modifier)
] @keyword.modifier

[
  "__try"
  "__except"
  "__finally"
  "__leave"
] @keyword.exception

[
  "sizeof"
  "alignof"
  "_Alignof"
  "_alignof"
  "__alignof"
  "__alignof__"
  "offsetof"
  "defined"
] @keyword.operator

[
  "asm"
  "__asm"
  "__asm__"
  "_Generic"
  "goto"
] @keyword

[
  "__attribute"
  "__attribute__"
] @keyword

; Operators
[
  "!"
  "!="
  "%"
  "%="
  "&"
  "&&"
  "&="
  "*"
  "*="
  "+"
  "++"
  "+="
  "-"
  "--"
  "-="
  "->"
  "/"
  "/="
  "<"
  "<<"
  "<<="
  "<="
  "="
  "=="
  ">"
  ">="
  ">>"
  ">>="
  "^"
  "^="
  "|"
  "|="
  "||"
  "~"
  "?"
] @operator

; Punctuation
[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
  "[["
  "]]"
] @punctuation.bracket

[
  ","
  ";"
  "."
  ":"
  "::"
] @punctuation.delimiter

"..." @punctuation.special

; Comments
(comment) @comment

((comment) @comment.documentation
  (#lua-match? @comment.documentation "^/[*][*!]"))

((comment) @comment.documentation
  (#lua-match? @comment.documentation "^//[!/]"))
