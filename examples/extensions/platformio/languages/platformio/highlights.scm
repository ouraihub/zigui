; General captures come first; later equal-priority captures take precedence.
(section_name (text) @type)
(section_name (text) @label
  (#match? @label "^env:"))

(comment) @comment
["[" "]"] @punctuation.bracket
"=" @operator

(setting_name) @variable
((setting_name) @keyword
  (#match? @keyword "^(platform|platform_packages|framework|board|board_(build|upload)[.][a-zA-Z0-9_]+)$"))
((setting_name) @function
  (#match? @function "^(build_.*|targets)$"))
((setting_name) @constant
  (#match? @constant "^lib_"))
((setting_name) @property
  (#match? @property "^(upload_|monitor_)"))
((setting_name) @operator
  (#match? @operator "^(debug_|test_)"))

(setting_value) @string
((setting_value) @string.escape
  (#match? @string.escape "^[ \\t]*https?://"))
((setting_value) @constant
  (#match? @constant "[$][{][^}]+[}]"))
((setting_value) @boolean
  (#match? @boolean "(?i)^[ \\t]*(true|false|yes|no|on|off)[ \\t\\r]*$"))
((setting_value) @number
  (#match? @number "^[ \\t]*[0-9]+[LlUu]*[ \\t\\r]*$"))
