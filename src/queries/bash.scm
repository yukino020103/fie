; Comments

(comment) @comment

((program
   .
   (comment) @keyword.directive)
 (#lua-match? @keyword.directive "^#!"))

; Strings and heredocs

[
  (string)
  (raw_string)
  (ansi_c_string)
  (translated_string)
  (heredoc_body)
] @string

[
  (heredoc_start)
  (heredoc_end)
] @label

[
  (regex)
  (extglob_pattern)
] @string.regexp

; Numbers

(number) @number
(file_descriptor) @number

; Variables

(special_variable_name) @variable.builtin

(variable_name) @variable

((variable_name) @variable.builtin
 (#any-of? @variable.builtin
   "BASH" "BASHOPTS" "BASHPID" "BASH_ALIASES" "BASH_ARGC" "BASH_ARGV"
   "BASH_ARGV0" "BASH_CMDS" "BASH_COMMAND" "BASH_LINENO" "BASH_REMATCH"
   "BASH_SOURCE" "BASH_SUBSHELL" "BASH_VERSINFO" "BASH_VERSION" "CDPATH"
   "COLUMNS" "DIRSTACK" "EUID" "FUNCNAME" "GROUPS" "HOME" "HOSTNAME"
   "HOSTTYPE" "IFS" "LANG" "LC_ALL" "LC_COLLATE" "LC_CTYPE" "LC_MESSAGES"
   "LC_NUMERIC" "LC_TIME" "LINENO" "LINES" "MACHTYPE" "OLDPWD" "OPTARG"
   "OPTIND" "OSTYPE" "PATH" "PIPESTATUS" "PPID" "PS1" "PS2" "PS3" "PS4"
   "PWD" "RANDOM" "REPLY" "SECONDS" "SHELL" "SHELLOPTS" "SHLVL" "SRANDOM"
   "TERM" "TMPDIR" "UID" "USER"))

; Functions and commands

(function_definition name: (word) @function)

(command_name (word) @function.call)

((command_name (word) @function.builtin)
 (#any-of? @function.builtin
   "." ":" "alias" "bg" "bind" "break" "builtin" "caller" "cd" "command"
   "compgen" "complete" "compopt" "continue" "coproc" "dirs" "disown"
   "echo" "enable" "eval" "exec" "exit" "fc" "fg" "getopts" "hash" "help"
   "history" "jobs" "kill" "let" "logout" "mapfile" "popd" "printf" "pushd"
   "pwd" "read" "readarray" "return" "set" "shift" "shopt" "source"
   "suspend" "test" "time" "times" "trap" "type" "typeset" "ulimit"
   "umask" "unalias" "wait"))

((command_name (word) @boolean)
 (#any-of? @boolean "true" "false"))

; Keywords

[
  "if"
  "then"
  "else"
  "elif"
  "fi"
  "case"
  "in"
  "esac"
] @keyword.conditional

[
  "for"
  "do"
  "done"
  "select"
  "until"
  "while"
] @keyword.repeat

"function" @keyword.function

"export" @keyword.import

[
  "declare"
  "typeset"
  "readonly"
  "local"
] @keyword.modifier

[
  "unset"
  "unsetenv"
] @keyword

; Operators

(test_operator) @operator

[
  "!"
  "+" "-" "*" "/" "%" "**"
  "++" "--"
  "=" "+=" "-=" "*=" "/=" "%=" "**=" "<<=" ">>=" "&=" "^=" "|="
  "==" "!=" "=~" "<" ">" "<=" ">=" "<<" ">>"
  "&" "|" "^" "~" "&&" "||" "|&"
  "&>" "&>>" "<&" ">&" ">|" "<&-" ">&-" "<<-" "<<<"
  ".." "-a" "-o"
] @operator

(expansion
  operator: [
    "!" "#" "##" "%" "%%" "*" "+" "," ",," "-" "/" "/#" "/%" "//" ":"
    ":+" ":-" ":=" ":?" "=" "?" "@" "A" "E" "K" "L" "P" "Q" "U" "^" "^^"
    "a" "k" "u"
  ] @operator)

(ternary_expression
  "?" @keyword.conditional.ternary
  ":" @keyword.conditional.ternary)

; Punctuation

[
  "(" ")" "((" "))" "{" "}" "[" "]" "[[" "]]"
] @punctuation.bracket

[
  ";" ";;" ";&" ";;&" ","
] @punctuation.delimiter

(simple_expansion "$" @punctuation.special)

(expansion
  "${" @punctuation.special
  "}" @punctuation.special)

(command_substitution "$(" @punctuation.special)
(command_substitution "$`" @punctuation.special)
(command_substitution "`" @punctuation.special)

(process_substitution
  ["<(" ">("] @punctuation.special)

(arithmetic_expansion "$((" @punctuation.special)
(arithmetic_expansion "$[" @punctuation.special)
