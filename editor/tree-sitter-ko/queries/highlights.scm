(identifier) @variable
(module_path (identifier) @module)
(type (module_path (identifier) @type))
(declaration (identifier) @function (procedure))
(declaration (identifier) @type [(struct_type) (enum_type)])
(declaration (identifier) @constant (expression))
(external (identifier) @function)
(call_expression (expression (identifier) @function.call))
(field_expression (identifier) @property)
(call_expression (expression (field_expression (identifier) @function.call)))
(parameter (identifier) @variable.parameter)
(field (identifier) @property)
(field_initializer (identifier) @property)
(variant (identifier) @constant)
(expression "." (identifier) @constant)
(pattern "." (identifier) @constant)
(directive (identifier) @attribute)
(number) @number
(string) @string
(character) @character
(line_comment) @comment
["import" "struct" "enum" "defer" "return" "break" "continue"
 "if" "else" "while" "for" "in" "match" "try" "or"] @keyword
["private" "test" "extern"] @keyword.modifier
["true" "false" "none"] @constant.builtin
["(" ")" "{" "}" "[" "]"] @punctuation.bracket
["," ";" "." ":"] @punctuation.delimiter
["::" ":=" "=" "+=" "-=" "*=" "/=" "->" "=>" "|>" ".." "||" "&&"
 "==" "!=" "<" ">" "<=" ">=" "+" "-" "*" "/" "%" "!" "&" "?"] @operator
