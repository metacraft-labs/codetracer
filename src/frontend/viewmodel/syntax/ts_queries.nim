## ts_queries.nim — Bundled Tree-sitter `.scm` highlight and injection queries
## for CodeTracer's vendored grammars.
##
## Every query here is compiled at runtime by `ts_query_new` against the real
## vendored `TSLanguage*` in `libcodetracer_tui_grammars.a` and executed over
## strictly viewport-bounded byte ranges via `ts_query_cursor_set_byte_range`.

const
  NimHighlightsScm* = """
; Comments
(comment) @comment

; Literals
(integer_literal) @number
(float_literal) @number.float
(string_literal) @string
(raw_string_literal) @string
(triple_string_literal) @string
(char_literal) @character
(boolean_literal) @constant.builtin
(nil_literal) @constant.builtin
(generalized_string) @string.special

; Identifiers
(identifier) @variable
(quoted_identifier) @variable

(qualified_identifier
  (symbol) @module
  .
  (symbol) @variable)

; Type names
(type_expr
  (qualified_identifier
    (symbol
      (identifier) @type)))

(generic_type
  name: (qualified_identifier
    (symbol
      (identifier) @type)))

; Function definitions
(routine_definition
  kind: (routine_kind) @keyword.function
  name: (exported_symbol
    (symbol
      (identifier) @function.definition)))

(routine_definition
  kind: (routine_kind) @keyword.function
  name: (exported_symbol
    (symbol
      (quoted_identifier) @function.definition)))

(routine_header
  kind: (routine_kind) @keyword.function
  name: (exported_symbol
    (symbol
      (identifier) @function.definition)))

; Function & method calls
(postfix_expr
  (postfixable_primary
    (symbol
      (identifier) @function.call))
  (call_suffix))

(postfix_expr
  (dot_suffix
    (symbol_or_keyword
      (symbol
        (identifier) @function.method))))

(command_expr
  (postfixable_primary
    (symbol
      (identifier) @function.call)))

; Parameters & generics
(param_decl
  (symbol
    (identifier) @variable.parameter))

(param_decl
  modifier: (param_modifier) @keyword.modifier)

(generic_param
  (symbol
    (identifier) @type.parameter))

; Type & field definitions
(type_def
  name: (exported_symbol
    (symbol
      (identifier) @type.definition)))

(enum_field_def
  name: (exported_symbol
    (symbol
      (identifier) @constant)))

(object_field
  name: (exported_symbol
    (symbol
      (identifier) @property)))

(tuple_field
  (symbol
    (identifier) @property))

; Variable definitions
(decl_def
  (exported_symbol
    (symbol
      (identifier) @variable.definition)))

; Operators
(add_operator) @operator
(mul_operator) @operator
(pow_operator) @operator
(cmp_operator) @operator
(amp_operator) @operator
(range_operator) @operator
(arrow_operator) @operator
(assign_operator) @operator
(or_operator) @operator
(and_operator) @operator
(op2_operator) @operator
(type_cmp_operator) @operator
(unary_operator) @operator
(custom_prefix_operator) @operator
(assignment_stmt "=" @operator)

; Punctuation
"(" @punctuation.bracket
")" @punctuation.bracket
"[" @punctuation.bracket
"]" @punctuation.bracket
"{" @punctuation.bracket
"}" @punctuation.bracket
"," @punctuation.delimiter
";" @punctuation.delimiter
":" @punctuation.delimiter
"." @punctuation.delimiter

; Pragmas
(pragma
  "{." @punctuation.special
  ".}" @punctuation.special)
(pragma_item
  (symbol
    (identifier) @attribute))
(exported_symbol "*" @punctuation.special)

; Keywords
["if" "elif" "else" "when" "case" "of"] @keyword.conditional
["while" "for" "in"] @keyword.repeat
["try" "except" "finally" "raise"] @keyword.exception
["break" "continue" "return" "yield"] @keyword.return
["proc" "func" "method" "iterator" "macro" "template" "converter"] @keyword.function
["type" "object" "enum" "concept" "tuple" "distinct"] @keyword.type
["var" "let" "const" "using"] @keyword.storage
["ref" "ptr" "static" "lent" "sink" "out"] @keyword.modifier
["import" "export" "include" "from" "as" "except"] @keyword.import
["block" "defer" "do" "discard" "asm" "bind" "mixin" "cast" "nil"] @keyword
["and" "or" "xor" "not" "div" "mod" "shl" "shr" "is" "isnot" "notin"] @keyword.operator

; Built-in types
((identifier) @type.builtin
  (#any-of? @type.builtin
    "int" "int8" "int16" "int32" "int64"
    "uint" "uint8" "uint16" "uint32" "uint64"
    "float" "float32" "float64"
    "bool" "char" "string" "cstring"
    "void" "auto" "any"
    "seq" "array" "set" "Table" "HashSet"
    "openArray" "varargs" "typedesc" "range"
    "Natural" "Positive" "BiggestInt" "BiggestFloat"))

; Built-in functions
((identifier) @function.builtin
  (#any-of? @function.builtin
    "echo" "debugEcho" "quit" "assert" "doAssert"
    "len" "high" "low" "sizeof" "typeof" "repr"
    "add" "del" "delete" "insert" "pop" "contains"
    "newSeq" "newString" "new" "inc" "dec" "abs" "min" "max" "clamp"
    "ord" "chr" "defined" "declared" "compiles" "move"))

; Special variables
((identifier) @variable.builtin
  (#any-of? @variable.builtin "result" "self" "this"))

; Constants - UPPER_CASE (placed after generic decl_def so `const MAX_COUNT`
; highlights as `@constant` rather than `@variable.definition`)
((identifier) @constant
  (#match? @constant "^[A-Z][A-Z0-9_]+$"))
"""

  NimInjectionsScm* = """
; Nim doc-comments (`##` and `##[ ... ]##`) inject Markdown
((comment) @injection.content
  (#match? @injection.content "^##")
  (#set! injection.language "markdown"))
"""

  AikenHighlightsScm* = """
(identifier) @variable
(type_identifier) @type
(string) @string
(int) @number
(bytes) @string.special
(comment) @comment
(function) @function
(type_alias) @type
(type_enum) @type
(type_struct) @type
(constant) @constant
(validator) @function.special
(test) @function.test
"use" @keyword
"pub" @keyword
"opaque" @keyword
"type" @keyword
"fn" @keyword
"validator" @keyword
"test" @keyword
"let" @keyword
"expect" @keyword
"when" @keyword
"is" @keyword
"if" @keyword
"else" @keyword
"trace" @keyword
"fail" @keyword
"as" @keyword
["!" "-" "+" "*" "/" "%" "==" "!=" "<" "<=" ">" ">=" "&&" "||" "|>" "->"] @operator
"""

  CairoHighlightsScm* = """
(identifier) @variable
(type_identifier) @type
(field_identifier) @property
(comment) @comment
(number) @number
(boolean) @boolean
[(string) (short_string)] @string
[(builtin_type) (primitive_type)] @type.builtin
(function_definition "fn" (identifier) @function.definition)
(function_definition "func" (identifier) @function.definition)
(call_expression function: (identifier) @function.call)
(parameter (identifier) @variable.parameter)
["use" "mod" "as"] @keyword.import
["struct" "enum" "trait" "impl" "type" "let" "const" "mut" "ref" "of"] @keyword
["fn" "func" "end"] @keyword.function
"return" @keyword.return
["if" "else" "match"] @keyword.conditional
["loop"] @keyword.repeat
["+" "-" "*" "/" "==" "!=" "=" "+=" "-=" "<" "<=" ">" ">=" "&&" "||" "!"] @operator
["(" ")" "{" "}" "[" "]"] @punctuation.bracket
["." "," ":" ";" "->" "=>" "::"] @punctuation.delimiter
"""

  CairoInjectionsScm* = """
((comment) @injection.content
  (#set! injection.language "comment"))
"""

  CircomHighlightsScm* = """
(identifier) @variable
(string) @string
(int_literal) @number
(comment) @comment
(pragma_directive) @tag
(include_directive) @keyword.import
(function_definition name: (identifier) @function.definition)
(template_definition name: (identifier) @function.definition)
(parameter name: (identifier) @variable.parameter)
(member_expression property: (property_identifier) @property)
["public" "signal" "var" "include" "input" "output" "component"] @keyword
["for" "while"] @keyword.repeat
["if" "else"] @keyword.conditional
["return"] @keyword.return
["function" "template"] @keyword.function
["(" ")" "[" "]" "{" "}"] @punctuation.bracket
["." ","] @punctuation.delimiter
["&&" "||" "+" "-" "*" "/" "%" "==" "!=" "<" "<=" ">" ">="] @operator
"""

  TolkHighlightsScm* = """
(identifier) @variable
(type_identifier) @type
(string_literal) @string
(number_literal) @number
(boolean_literal) @constant.builtin
(comment) @comment
(annotation) @attribute
(function_declaration name: (identifier) @function.definition)
(method_declaration name: (identifier) @function.definition)
(function_call callee: (identifier) @function.call)
["do" "if" "as" "fun" "asm" "get" "try" "var" "val" "lazy" "else" "enum"
 "true" "tolk" "const" "false" "throw" "redef" "while" "catch" "return"
 "assert" "import" "global" "repeat" "mutate"] @keyword
["=" "+=" "-=" "*=" "/=" "==" "<" ">" "<=" ">=" "!=" "-" "+" "*" "/" "&&" "||" "->"] @operator
"""

func highlightsQueryFor*(langId: string): string =
  case langId
  of "nim": NimHighlightsScm
  of "aiken": AikenHighlightsScm
  of "cairo": CairoHighlightsScm
  of "circom": CircomHighlightsScm
  of "tolk": TolkHighlightsScm
  else: ""

func injectionsQueryFor*(langId: string): string =
  case langId
  of "nim": NimInjectionsScm
  of "cairo": CairoInjectionsScm
  else: ""
