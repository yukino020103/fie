; Variables
(identifier) @variable

; Attributes
(attribute
  attribute: (identifier) @property)

; Function calls
(call
  function: (identifier) @function.call)

(call
  function: (attribute
    attribute: (identifier) @function.method.call))

; Constructor and constant naming conventions
((identifier) @constructor
  (#lua-match? @constructor "^[A-Z]"))

((identifier) @constant
  (#lua-match? @constant "^[A-Z][A-Z0-9_]*$"))

; Builtin functions
((call
  function: (identifier) @function.builtin)
 (#any-of? @function.builtin
   "abs"
   "aiter"
   "all"
   "anext"
   "any"
   "ascii"
   "bin"
   "bool"
   "breakpoint"
   "bytearray"
   "bytes"
   "callable"
   "chr"
   "classmethod"
   "compile"
   "complex"
   "delattr"
   "dict"
   "dir"
   "divmod"
   "enumerate"
   "eval"
   "exec"
   "filter"
   "float"
   "format"
   "frozenset"
   "getattr"
   "globals"
   "hasattr"
   "hash"
   "help"
   "hex"
   "id"
   "input"
   "int"
   "isinstance"
   "issubclass"
   "iter"
   "len"
   "list"
   "locals"
   "map"
   "max"
   "memoryview"
   "min"
   "next"
   "object"
   "oct"
   "open"
   "ord"
   "pow"
   "print"
   "property"
   "range"
   "repr"
   "reversed"
   "round"
   "set"
   "setattr"
   "slice"
   "sorted"
   "staticmethod"
   "str"
   "sum"
   "super"
   "tuple"
   "type"
   "vars"
   "zip"
   "__import__"))

; Parameters
(parameters
  (identifier) @variable.parameter)

(lambda_parameters
  (identifier) @variable.parameter)

(typed_parameter
  (identifier) @variable.parameter)

(typed_parameter
  (list_splat_pattern
    (identifier) @variable.parameter))

(typed_parameter
  (dictionary_splat_pattern
    (identifier) @variable.parameter))

(default_parameter
  name: (identifier) @variable.parameter)

(typed_default_parameter
  name: (identifier) @variable.parameter)

(parameters
  (list_splat_pattern
    (identifier) @variable.parameter))

(parameters
  (dictionary_splat_pattern
    (identifier) @variable.parameter))

(lambda_parameters
  (list_splat_pattern
    (identifier) @variable.parameter))

(lambda_parameters
  (dictionary_splat_pattern
    (identifier) @variable.parameter))

(keyword_argument
  name: (identifier) @variable.parameter)

; Builtin variables
((identifier) @variable.builtin
  (#any-of? @variable.builtin "self" "cls"))

; Types
(type
  (identifier) @type)

(generic_type
  (identifier) @type)

(member_type
  (identifier) @type)

(splat_type
  (identifier) @type)

((type
  (identifier) @type.builtin)
 (#any-of? @type.builtin
   "bool"
   "bytearray"
   "bytes"
   "complex"
   "dict"
   "float"
   "frozenset"
   "int"
   "list"
   "memoryview"
   "object"
   "range"
   "set"
   "slice"
   "str"
   "tuple"
   "type"))

((generic_type
  (identifier) @type.builtin)
 (#any-of? @type.builtin
   "bool"
   "bytearray"
   "bytes"
   "complex"
   "dict"
   "float"
   "frozenset"
   "int"
   "list"
   "memoryview"
   "object"
   "range"
   "set"
   "slice"
   "str"
   "tuple"
   "type"))

(class_definition
  name: (identifier) @type.definition)

(function_definition
  name: (identifier) @function)

(class_pattern
  (dotted_name
    (identifier) @type))

; Type aliases
(type_alias_statement
  "type" @keyword.type)

(type_alias_statement
  left: (type
    (identifier) @type.definition))

(type_alias_statement
  left: (type
    (generic_type
      (identifier) @type.definition)))

; Modules
(import_statement
  name: (dotted_name
    (identifier) @module))

(import_statement
  name: (aliased_import
    name: (dotted_name
      (identifier) @module)))

(import_from_statement
  module_name: (dotted_name
    (identifier) @module))

(import_from_statement
  module_name: (relative_import
    (dotted_name
      (identifier) @module)))

(future_import_statement
  name: (dotted_name
    (identifier) @module))

(future_import_statement
  name: (aliased_import
    name: (dotted_name
      (identifier) @module)))

; Literals
[
  (true)
  (false)
] @boolean

(none) @constant.builtin

(ellipsis) @constant.builtin

(integer) @number

(float) @number.float

(string) @string

(escape_sequence) @string.escape

(escape_interpolation) @string.escape

(type_conversion) @string.escape

; Keywords
[
  "if"
  "elif"
  "else"
  "match"
  "case"
] @keyword.conditional

[
  "for"
  "while"
  "break"
  "continue"
] @keyword.repeat

[
  "try"
  "except"
  "finally"
  "raise"
] @keyword.exception

"return" @keyword.return

"def" @keyword.function

"lambda" @keyword.function

"import" @keyword.import

(import_from_statement
  "from" @keyword.import)

(future_import_statement
  "from" @keyword.import)

(yield
  "from" @keyword)

(raise_statement
  "from" @keyword.exception)

[
  "async"
  "await"
] @keyword.coroutine

[
  "as"
  "assert"
  "class"
  "del"
  "exec"
  "global"
  "nonlocal"
  "pass"
  "print"
  "with"
  "yield"
] @keyword

[
  "and"
  "or"
  "not"
  "in"
  "is"
  "is not"
  "not in"
] @keyword.operator

; Operators
[
  "!="
  "%"
  "%="
  "&"
  "&="
  "*"
  "**"
  "**="
  "*="
  "+"
  "+="
  "-"
  "-="
  "->"
  "/"
  "//"
  "//="
  "/="
  "<"
  "<<"
  "<<="
  "<="
  "<>"
  "="
  ":="
  "=="
  ">"
  ">="
  ">>"
  ">>="
  "@"
  "@="
  "^"
  "^="
  "|"
  "|="
  "~"
] @operator

; Punctuation
[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
] @punctuation.bracket

[
  ","
  ":"
  "."
  ";"
] @punctuation.delimiter

(line_continuation) @punctuation.special

(interpolation
  "{" @punctuation.special)

(interpolation
  "}" @punctuation.special)

(format_expression
  "{" @punctuation.special)

(format_expression
  "}" @punctuation.special)

; Decorators
(decorator
  "@" @punctuation.special)

(decorator
  (identifier) @attribute)

(decorator
  (call
    function: (identifier) @attribute))

(decorator
  (call
    function: (attribute
      attribute: (identifier) @attribute)))

(decorator
  (attribute
    attribute: (identifier) @attribute))

; Comments
(comment) @comment
