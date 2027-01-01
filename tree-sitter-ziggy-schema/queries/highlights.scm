
[
  "any"
  "struct"
  "union"
  "$"
] @keyword

[
  "?"
  "[]"
  "{:}"
] @type


(struct
  name: (_) @type)
(union
  name: (_) @type)

(expr (identifier) @type)
(identifier) @identifier

[
  "bool"
  "bytes"
  "int"
  "float"
] @constant.builtin

[
  (true)
  (false)
] @constant.builtin.boolean

(null) @constant.builtin
(number) @constant.numeric
(enum) @constant
(string) @string
(line_string) @string
(escape_sequence) @constant.character.escape

(doc_comment) @comment.line.documentation

(ERROR) @error

"," @punctuation.delimiter

[ "=" ":" ] @punctuation

[
  "{"
  "}"
  "("
  ")"
  "["
  "]"
] @punctuation.bracket
