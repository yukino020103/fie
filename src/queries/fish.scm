; Comments

(comment) @comment

((program
   .
   (comment) @keyword.directive)
 (#lua-match? @keyword.directive "^#!"))

; Strings and literals

[
  (double_quote_string)
  (single_quote_string)
] @string

(escape_sequence) @string.escape

(glob) @string.regexp

(home_dir_expansion) @string.special

[
  (integer)
  (float)
] @number

; Variables

(variable_name) @variable

((variable_name) @variable.builtin
 (#any-of? @variable.builtin
   "argv" "status" "pipestatus" "fish_pid" "last_pid" "hostname" "version"
   "FISH_VERSION" "CMD_DURATION" "history" "SHLVL" "PWD" "OLDPWD" "HOME"
   "USER" "EUID" "TERM" "PATH" "CDPATH" "LANG" "LC_ALL" "LC_COLLATE"
   "LC_CTYPE" "LC_MESSAGES" "LC_MONETARY" "LC_NUMERIC" "LC_TIME" "IFS"
   "COLUMNS" "LINES" "umask" "fish_function_path" "fish_user_paths"
   "fish_color_normal" "fish_color_command" "fish_color_keyword"
   "fish_color_redirection" "fish_color_end" "fish_color_error"
   "fish_color_param" "fish_color_comment" "fish_color_operator"
   "fish_color_escape" "fish_color_autosuggestion" "fish_color_cwd"
   "fish_color_status" "fish_key_bindings" "fish_greeting" "fish_history"
   "fish_trace" "fish_escape_delay_ms" "fish_ambiguous_width"
   "fish_emoji_width" "fish_autosuggestion_enabled" "fish_handle_reflow"
   "fish_complete_path" "fish_cursor_selection_mode" "fish_read_limit"
   "FISH_DEBUG" "FISH_DEBUG_OUTPUT"))

(variable_expansion "$" @punctuation.special)
(command_substitution "$" @punctuation.special)

; Keywords

(if_statement
  ["if" "end"] @keyword.conditional)

(switch_statement
  ["switch" "end"] @keyword.conditional)

(case_clause
  "case" @keyword.conditional)

(else_clause
  "else" @keyword.conditional)

(else_if_clause
  ["else" "if"] @keyword.conditional)

(while_statement
  ["while" "end"] @keyword.repeat)

(for_statement
  ["for" "end"] @keyword.repeat)

(begin_statement
  ["begin" "end"] @keyword)

(function_definition
  ["function" "end"] @keyword.function)

"in" @keyword
(break) @keyword
(continue) @keyword
"return" @keyword.return

[
  "not"
  "and"
  "or"
] @keyword.operator

; Commands and functions

(command name: (word) @function.call)

((command name: (word) @function.builtin)
 (#any-of? @function.builtin
   "." ":" "_" "alias" "argparse" "bg" "bind" "block" "breakpoint"
   "builtin" "cd" "command" "commandline" "complete" "contains" "count"
   "disown" "echo" "emit" "eval" "exec" "exit" "fg" "functions" "history"
   "isatty" "jobs" "math" "path" "printf" "pwd" "random" "read"
   "realpath" "set" "set_color" "source" "status" "string" "test" "time"
   "type" "ulimit" "wait"))

((command name: (word) @punctuation.bracket)
 (#eq? @punctuation.bracket "["))

((command name: (word) @boolean)
 (#any-of? @boolean "true" "false"))

((command
   name: (word) @function.builtin
   argument: (word) @operator)
 (#eq? @function.builtin "test")
 (#any-of? @operator
   "=" "!=" "-eq" "-ne" "-gt" "-lt" "-ge" "-le" "-a" "-o" "-z" "-n"
   "-e" "-f" "-d" "-r" "-w" "-x" "-s" "-L" "-h" "-b" "-c" "-p" "-S"
   "-t" "-u" "-g" "-k" "-O" "-G" "-N"))

(function_definition name: (word) @function)
(function_definition name: (concatenation) @function)

((function_definition option: (word) @variable.parameter)
 (#any-of? @variable.parameter
   "-a" "-d" "-D" "-w" "-S" "-e" "-v" "-j" "-p" "-s" "-V"))

; Operators

[
  "&&"
  "||"
  "|"
  "&|"
  "2>|"
  "&"
  ".."
  "!"
  (direction)
  (stream_redirect)
] @operator

; Punctuation

[
  "["
  "]"
  "{"
  "}"
  "("
  ")"
] @punctuation.bracket

[
  ","
  ";"
] @punctuation.delimiter
