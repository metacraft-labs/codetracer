// Monarch language definitions for PHP and Elixir rendered in the
// desktop SharedEditor (`monarch_desktop_languages.json` via
// `scripts/monarch-languages.mjs`).
//
// Each definition uses standard Monarch tokens mapped by
// `token_class.classForMonacoToken` and regexes supported by both Monaco and
// `src/frontend/viewmodel/syntax/monarch.nim` (`js_regex.nim`).

const cBlockComment = [
  [/[^/*]+/, 'comment'],
  [/\*\//, 'comment', '@pop'],
  [/[/*]/, 'comment'],
];

const doubleQuotedString = [
  [/[^\\"]+/, 'string'],
  [/\\./, 'string.escape'],
  [/"/, 'string', '@pop'],
];

const singleQuotedString = [
  [/[^\\']+/, 'string'],
  [/\\./, 'string.escape'],
  [/'/, 'string', '@pop'],
];

const standardBrackets = [
  { open: '{', close: '}', token: 'delimiter.curly' },
  { open: '[', close: ']', token: 'delimiter.square' },
  { open: '(', close: ')', token: 'delimiter.parenthesis' },
];

export const phpLanguage = {
  tokenPostfix: '.php',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'abstract', 'and', 'array', 'as', 'break', 'callable', 'case', 'catch',
    'class', 'clone', 'const', 'continue', 'declare', 'default', 'do', 'echo',
    'else', 'elseif', 'empty', 'enddeclare', 'endfor', 'endforeach', 'endif',
    'endswitch', 'endwhile', 'enum', 'eval', 'exit', 'extends', 'final',
    'finally', 'fn', 'for', 'foreach', 'function', 'global', 'goto', 'if',
    'implements', 'include', 'include_once', 'instanceof', 'insteadof',
    'interface', 'isset', 'list', 'match', 'namespace', 'new', 'or', 'print',
    'private', 'protected', 'public', 'readonly', 'require', 'require_once',
    'return', 'static', 'switch', 'throw', 'trait', 'try', 'unset', 'use',
    'var', 'while', 'xor', 'yield', 'strict_types',
  ],
  typeKeywords: [
    'int', 'float', 'string', 'bool', 'void', 'mixed', 'never', 'object',
    'iterable', 'self', 'parent',
  ],
  constants: ['true', 'false', 'null', 'TRUE', 'FALSE', 'NULL'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/<\?php\b|<\?=|<\?|\?>/, 'keyword'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/#[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/"/, 'string', '@string'],
      [/'/, 'string', '@sstring'],
      [/\$[A-Za-z_][A-Za-z0-9_]*/, 'variable'],
      [/\b(?:function|class|interface|trait|enum)\b/, 'keyword', '@afterDecl'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*\.[0-9_]+(?:[eE][+-]?[0-9]+)?/, 'number.float'],
      [/[0-9][0-9_]*/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@constants': 'constant',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@keywords': 'keyword',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/===|!==|<=>|=>|->|::|\?\?|==|!=|<=|>=|&&|\|\||\+=|-=|\.=|[=+\-*/%&|^~!<>?:]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterDecl: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    comment: cBlockComment,
    string: doubleQuotedString,
    sstring: singleQuotedString,
  },
};

export const elixirLanguage = {
  tokenPostfix: '.elixir',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'def', 'defp', 'defn', 'defnp', 'defmodule', 'defstruct', 'defimpl',
    'defprotocol', 'defexception', 'defmacro', 'defmacrop', 'defguard',
    'defguardp', 'defdelegate', 'alias', 'import', 'require', 'use',
    'do', 'end', 'fn', 'if', 'unless', 'else', 'case', 'cond', 'with',
    'for', 'in', 'when', 'try', 'catch', 'rescue', 'after', 'raise',
    'throw', 'receive', 'quote', 'unquote', 'unquote_splicing', 'super',
    'and', 'or', 'not', 'plug', 'pipe_through', 'scope', 'pipeline',
  ],
  constants: ['true', 'false', 'nil'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/#[^\r\n]*/, 'comment'],
      [/"""/, 'string', '@heredoc'],
      [/"/, 'string', '@string'],
      [/'/, 'string', '@sstring'],
      [/@[a-z_][A-Za-z0-9_]*/, 'meta'],
      [/:[a-zA-Z_][A-Za-z0-9_]*[?!]?/, 'constant'],
      [/\b(?:def|defp|defn|defnp|defmacro|defmacrop|defguard|defguardp|defmodule|defprotocol|defimpl)\b/, 'keyword', '@afterDecl'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/0[bB][01_]+/, 'number.binary'],
      [/0[oO][0-7_]+/, 'number.octal'],
      [/[0-9][0-9_]*\.[0-9_]+(?:[eE][+-]?[0-9]+)?/, 'number.float'],
      [/[0-9][0-9_]*/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, 'type.identifier'],
      [/[a-z_][A-Za-z0-9_]*[?!]?/, {
        cases: {
          '@keywords': 'keyword',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/\|>|<>|<-|->|=>|===|!==|==|!=|<=|>=|&&|\|\||\+\+|--|[=+\-*/%&|^~!<>?:\\]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterDecl: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_.]*[?!]?/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    heredoc: [
      [/"""/, 'string', '@pop'],
      [/[^"\\]+/, 'string'],
      [/\\./, 'string.escape'],
      [/"/, 'string'],
    ],
    string: doubleQuotedString,
    sstring: singleQuotedString,
  },
};
