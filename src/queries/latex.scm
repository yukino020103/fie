; Control sequences, environments, math and comments for LaTeX.

; Comments and verbatim/raw blocks
[
  (line_comment)
  (block_comment)
] @comment

(comment_environment
  comment: (comment) @comment)

(verbatim_environment
  verbatim: (comment) @markup.raw.block)

(source_code) @markup.raw.block

(todo_command_name) @comment.todo

; Generic control sequences
(command_name) @function

; Variables, parameters and operators
(placeholder) @variable

(key_value_pair
  key: (text) @variable.parameter)

(curly_group_spec
  (text) @variable.parameter)

(brack_group_argc
  value: (argc) @variable.parameter)

[
  (operator)
  "="
  "_"
  "^"
] @operator

(delimiter) @punctuation.delimiter

[
  "["
  "]"
  "{"
  "}"
] @punctuation.bracket

(math_delimiter
  left_command: _ @punctuation.delimiter
  left_delimiter: _ @punctuation.delimiter
  right_command: _ @punctuation.delimiter
  right_delimiter: _ @punctuation.delimiter)

(enum_item
  command: _ @punctuation.special)

; Environments
(begin
  command: _ @module
  name: (curly_group_text
    (text) @label))

(end
  command: _ @module
  name: (curly_group_text
    (text) @label))

; Definitions and references
(new_command_definition
  command: _ @function.macro)

(old_command_definition
  command: _ @function.macro)

(let_command_definition
  command: _ @function.macro)

(environment_definition
  command: _ @function.macro
  name: (curly_group_text
    (text) @label))

(theorem_definition
  command: _ @function.macro
  name: (curly_group_text_list
    (text) @label))

(paired_delimiter_definition
  command: _ @function.macro)

(label_definition
  command: _ @function.macro)

(label_reference
  command: _ @function.macro)

(label_reference_range
  command: _ @function.macro)

(label_number
  command: _ @function.macro)

(citation
  command: _ @function.macro
  keys: (curly_group_text_list
    (text) @label))

(glossary_entry_definition
  command: _ @function.macro
  name: (curly_group_text
    (text) @label))

(glossary_entry_reference
  command: _ @function.macro
  name: (curly_group_text
    (text) @label))

(acronym_definition
  command: _ @function.macro
  name: (curly_group_text
    (text) @label))

(acronym_reference
  command: _ @function.macro
  name: (curly_group_text
    (text) @label))

(color_definition
  command: _ @function.macro
  name: (curly_group_text
    (text) @label))

(color_set_definition
  command: _ @function.macro)

(color_reference
  command: _ @function.macro
  name: (curly_group_text
    (text) @label))

(counter_declaration
  command: _ @function.macro)

(counter_within_declaration
  command: _ @function.macro)

(counter_without_declaration
  command: _ @function.macro)

(counter_value
  command: _ @function.macro)

(counter_definition
  command: _ @function.macro)

(counter_addition
  command: _ @function.macro)

(counter_increment
  command: _ @function.macro)

(counter_typesetting
  command: _ @function.macro)

(changes_replaced
  command: _ @function.macro)

; Labels, paths and URIs
(label) @label
(path) @string.special.path
(uri) @string.special.url
(glob_pattern) @string.regexp

; Captions, text modes and hyperlinks
(caption
  command: _ @function)

(text_mode
  command: _ @function)

(hyperlink
  command: _ @function)

; File inclusion commands
(class_include
  command: _ @keyword.import)

(package_include
  command: _ @keyword.import)

(latex_include
  command: _ @keyword.import)

(verbatim_include
  command: _ @keyword.import)

(import_include
  command: _ @keyword.import)

(bibstyle_include
  command: _ @keyword.import)

(bibtex_include
  command: _ @keyword.import)

(biblatex_include
  "\\addbibresource" @keyword.import)

(graphics_include
  command: _ @keyword.import)

(svg_include
  command: _ @keyword.import)

(inkscape_include
  command: _ @keyword.import)

(tikz_library_import
  command: _ @keyword.import)

; Sectioning
(title_declaration
  command: _ @module)

(title_declaration
  text: (curly_group
    (_) @markup.heading.1))

(title_declaration
  options: (brack_group
    (_) @markup.heading.1))

(author_declaration
  command: _ @module)

(author_declaration
  authors: (curly_group_author_list
    (author) @markup.heading.1))

(part
  command: _ @module)

(part
  text: (curly_group
    (_) @markup.heading.2))

(part
  toc: (brack_group
    (_) @markup.heading.2))

(chapter
  command: _ @module)

(chapter
  text: (curly_group
    (_) @markup.heading.2))

(chapter
  toc: (brack_group
    (_) @markup.heading.2))

(section
  command: _ @module)

(section
  text: (curly_group
    (_) @markup.heading.3))

(section
  toc: (brack_group
    (_) @markup.heading.3))

(subsection
  command: _ @module)

(subsection
  text: (curly_group
    (_) @markup.heading.4))

(subsection
  toc: (brack_group
    (_) @markup.heading.4))

(subsubsection
  command: _ @module)

(subsubsection
  text: (curly_group
    (_) @markup.heading.5))

(subsubsection
  toc: (brack_group
    (_) @markup.heading.5))

(paragraph
  command: _ @module)

(paragraph
  text: (curly_group
    (_) @markup.heading.6))

(paragraph
  toc: (brack_group
    (_) @markup.heading.6))

(subparagraph
  command: _ @module)

(subparagraph
  text: (curly_group
    (_) @markup.heading.6))

(subparagraph
  toc: (brack_group
    (_) @markup.heading.6))

; Beamer frames
(generic_environment
  (begin
    name: (curly_group_text
      (text) @label))
  .
  (curly_group
    (_) @markup.heading)
  (#eq? @label "frame"))

((generic_command
  command: (command_name) @_name
  arg: (curly_group
    (_) @markup.heading))
  (#eq? @_name "\\frametitle"))

((generic_command
  command: (command_name) @_name
  arg: (curly_group
    (_) @markup.italic))
  (#any-of? @_name "\\emph" "\\textit" "\\mathit"))

((generic_command
  command: (command_name) @_name
  arg: (curly_group
    (_) @markup.strong))
  (#any-of? @_name "\\textbf" "\\mathbf"))

; TeX conditionals
((generic_command
  command: (command_name) @keyword.conditional)
  (#lua-match? @keyword.conditional "^\\if[a-zA-Z@]*$"))

((generic_command
  command: (command_name) @keyword.conditional)
  (#any-of? @keyword.conditional "\\else" "\\fi"))

; Math
[
  (displayed_equation)
  (inline_formula)
  (math_environment)
] @markup.math
