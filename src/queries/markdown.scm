; Block-level Markdown highlighting for tree-sitter-markdown.
; Inline parsing is separate and not enabled here.

(atx_heading (atx_h1_marker)) @markup.heading.1
(atx_heading (atx_h2_marker)) @markup.heading.2
(atx_heading (atx_h3_marker)) @markup.heading.3
(atx_heading (atx_h4_marker)) @markup.heading.4
(atx_heading (atx_h5_marker)) @markup.heading.5
(atx_heading (atx_h6_marker)) @markup.heading.6
(setext_heading (setext_h1_underline)) @markup.heading.1
(setext_heading (setext_h2_underline)) @markup.heading.2

[
  (atx_h1_marker)
  (atx_h2_marker)
  (atx_h3_marker)
  (atx_h4_marker)
  (atx_h5_marker)
  (atx_h6_marker)
  (setext_h1_underline)
  (setext_h2_underline)
] @punctuation.special

(fenced_code_block) @markup.raw.block
(fenced_code_block_delimiter) @punctuation.special
(language) @label
(indented_code_block) @markup.raw.block
(html_block) @markup.raw.block

(block_quote) @markup.quote
(block_quote_marker) @punctuation.special
(block_continuation) @punctuation.special

[
  (list_marker_plus)
  (list_marker_minus)
  (list_marker_star)
  (list_marker_dot)
  (list_marker_parenthesis)
] @markup.list
(task_list_marker_checked) @markup.list.checked
(task_list_marker_unchecked) @markup.list.unchecked

(pipe_table_header) @markup.heading
(pipe_table_delimiter_row) @punctuation.special
(pipe_table_delimiter_cell) @punctuation.delimiter
[
  (pipe_table_align_left)
  (pipe_table_align_right)
] @punctuation.special

(link_label) @markup.link.label
(link_destination) @markup.link.url
(link_title) @string
(thematic_break) @punctuation.special

(backslash_escape) @string.escape
(entity_reference) @string.escape
(numeric_character_reference) @string.escape
