; Adapted from zed-extensions/astro (see extension.toml).
; Highlight the fences, not the embedded TypeScript body.
(frontmatter "---" @punctuation.delimiter)

(tag_name) @tag

((tag_name) @tag.component
  (#match? @tag.component "^[A-Z]"))

(erroneous_end_tag_name) @keyword

(doctype) @tag.doctype

(attribute_name) @attribute

((attribute_name) @attribute.directive
  (#match? @attribute.directive "^(class|client|define|is|server|set|transition):"))

(comment) @comment

[
  (attribute_value)
  (quoted_attribute_value)
  (attribute_backtick_string)
] @string

"=" @operator

[
  "{"
  "}"
] @punctuation.bracket

[
  "<"
  ">"
  "</"
  "/>"
] @tag.delimiter
