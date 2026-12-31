// Monarch language definitions for Web3 & ZK languages rendered in the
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

export const solidityLanguage = {
  tokenPostfix: '.solidity',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'pragma', 'solidity', 'import', 'as', 'from', 'contract', 'interface',
    'library', 'abstract', 'is', 'using', 'for', 'struct', 'enum', 'event',
    'error', 'modifier', 'function', 'constructor', 'fallback', 'receive',
    'public', 'private', 'internal', 'external', 'pure', 'view', 'payable',
    'constant', 'immutable', 'anonymous', 'indexed', 'virtual', 'override',
    'memory', 'storage', 'calldata', 'returns', 'return', 'if', 'else',
    'while', 'do', 'break', 'continue', 'try', 'catch', 'revert', 'emit',
    'new', 'delete', 'unchecked', 'assembly', 'type', 'mapping', 'this', 'super',
  ],
  typeKeywords: [
    'address', 'bool', 'string', 'bytes', 'byte',
    'uint', 'uint8', 'uint16', 'uint32', 'uint64', 'uint128', 'uint256',
    'int', 'int8', 'int16', 'int32', 'int64', 'int128', 'int256',
    'bytes1', 'bytes4', 'bytes8', 'bytes16', 'bytes20', 'bytes32',
  ],
  builtins: ['require', 'assert', 'keccak256', 'sha256', 'ecrecover', 'abi', 'msg', 'block', 'tx'],
  constants: ['true', 'false', 'wei', 'gwei', 'ether', 'seconds', 'minutes', 'hours', 'days'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/\/[^\r\n]*/, 'comment.doc'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/"/, 'string', '@string'],
      [/'/, 'string', '@sstring'],
      [/\b(?:function|contract|interface|library|modifier|event|error)\b/, 'keyword', '@afterDecl'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*(?:e[+-]?[0-9]+)?/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@keywords': 'keyword',
          '@builtins': 'support.function',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/=>|==|!=|<=|>=|&&|\|\||<<|>>|\+=|-=|\*=|\/=|[=+\-*/%&|^~!<>?:]/, 'operator'],
      [/[,;.:]/, 'delimiter'],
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

export const cairoLanguage = {
  tokenPostfix: '.cairo',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'fn', 'let', 'mut', 'const', 'pub', 'use', 'mod', 'struct', 'enum',
    'trait', 'impl', 'of', 'for', 'while', 'loop', 'if', 'else', 'match',
    'return', 'break', 'continue', 'ref', 'extern', 'type', 'nopanic',
    'as', 'in', 'where', 'self', 'Self', 'super', 'crate',
  ],
  typeKeywords: [
    'felt252', 'bool', 'u8', 'u16', 'u32', 'u64', 'u128', 'u256',
    'i8', 'i16', 'i32', 'i64', 'i128', 'usize', 'ByteArray',
    'ContractAddress', 'ClassHash', 'StorageAddress', 'Span', 'Array', 'Option', 'Result',
  ],
  builtins: ['assert', 'panic', 'print', 'println'],
  constants: ['true', 'false', 'None', 'Some', 'Ok', 'Err'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/\/[^\r\n]*/, 'comment.doc'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/#\[[^\]]*\]/, 'meta'],
      [/"/, 'string', '@string'],
      [/'[^'\\]*'/, 'string'],
      [/\bfn\b/, 'keyword', '@afterFn'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*(?:_?(?:u8|u16|u32|u64|u128|u256|i8|i16|i32|i64|i128|felt252))?/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@constants': 'constant',
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@keywords': 'keyword',
          '@builtins': 'support.function',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/->|=>|::|==|!=|<=|>=|&&|\|\||<<|>>|\+=|-=|\*=|\/=|[=+\-*/%&|^~!<>?:@]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterFn: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    string: doubleQuotedString,
  },
};

export const moveLanguage = {
  tokenPostfix: '.move',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'module', 'script', 'address', 'public', 'entry', 'friend', 'package',
    'fun', 'native', 'inline', 'macro', 'struct', 'enum', 'has', 'copy',
    'drop', 'store', 'key', 'const', 'let', 'mut', 'use', 'as', 'if', 'else',
    'while', 'loop', 'for', 'match', 'return', 'abort', 'break', 'continue',
    'move', 'acquires', 'spec', 'schema', 'invariant', 'ensures', 'requires',
    'aborts_if', 'phantom',
  ],
  typeKeywords: [
    'bool', 'u8', 'u16', 'u32', 'u64', 'u128', 'u256',
    'signer', 'vector', 'Option', 'String', 'UID', 'ID', 'TxContext',
  ],
  builtins: ['assert', 'borrow_global', 'borrow_global_mut', 'move_to', 'move_from', 'exists'],
  constants: ['true', 'false'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/\/[^\r\n]*/, 'comment.doc'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/#\[[^\]]*\]/, 'meta'],
      [/b"/, 'string', '@string'],
      [/"/, 'string', '@string'],
      [/\bfun\b/, 'keyword', '@afterFn'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*(?:u8|u16|u32|u64|u128|u256)?/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@keywords': 'keyword',
          '@builtins': 'support.function',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/->|=>|::|==|!=|<=|>=|&&|\|\||<<|>>|\+=|-=|\*=|\/=|[=+\-*/%&|^~!<>?:@]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterFn: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    comment: cBlockComment,
    string: doubleQuotedString,
  },
};

export const circomLanguage = {
  tokenPostfix: '.circom',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'pragma', 'circom', 'include', 'template', 'component',
    'function', 'for', 'while', 'if', 'else', 'return',
    'public', 'parallel', 'custom', 'main', 'bus', 'do',
  ],
  typeKeywords: ['signal', 'input', 'output', 'var'],
  builtins: ['assert', 'log'],
  constants: ['true', 'false'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/"/, 'string', '@string'],
      [/\b(?:template|function)\b/, 'keyword', '@afterDecl'],
      [/<==|<--|==>|-->|===|==|!=|<=|>=|&&|\|\||<<|>>|\+=|-=|\*=|\/=|\+\+|--/, 'operator'],
      [/0[xX][0-9a-fA-F]+/, 'number.hex'],
      [/[0-9]+/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, 'type.identifier'],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@keywords': 'keyword',
          '@builtins': 'support.function',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/[,;.:]/, 'delimiter'],
      [/[=+\-*/%\\&|^~!<>?]/, 'operator'],
    ],
    afterDecl: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    comment: cBlockComment,
    string: doubleQuotedString,
  },
};

export const leoLanguage = {
  tokenPostfix: '.leo',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'program', 'transition', 'async', 'function', 'finalize', 'inline',
    'record', 'struct', 'mapping', 'import', 'let', 'const', 'mut',
    'for', 'in', 'if', 'else', 'return', 'public', 'private', 'constant',
    'as', 'then', 'self', 'block',
  ],
  constants: ['true', 'false'],
  typeKeywords: [
    'u8', 'u16', 'u32', 'u64', 'u128',
    'i8', 'i16', 'i32', 'i64', 'i128',
    'field', 'group', 'scalar', 'address', 'signature', 'bool', 'Future',
  ],
  builtins: [
    'assert', 'assert_eq', 'assert_neq',
    'Mapping', 'BHP256', 'BHP512', 'BHP768', 'BHP1024',
    'Pedersen64', 'Pedersen128', 'Poseidon2', 'Poseidon4', 'Poseidon8',
    'Keccak256', 'SHA3_256',
  ],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/"/, 'string', '@string'],
      [/\baleo1[a-z0-9]{10,}\b/, 'string'],
      [/\bsign1[a-z0-9]{10,}\b/, 'string'],
      [/\b(?:function|transition)\b/, 'keyword', '@afterFn'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*(?:u8|u16|u32|u64|u128|i8|i16|i32|i64|i128|field|group|scalar)?/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@builtins': 'support.function',
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@keywords': 'keyword',
          '@constants': 'constant',
          '@typeKeywords': 'keyword.type',
          '@builtins': 'support.function',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/::/, 'delimiter'],
      [/->|=>|\.\.|==|!=|<=|>=|&&|\|\||[+\-*/%=<>!&|^?:]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterFn: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    comment: cBlockComment,
    string: doubleQuotedString,
  },
};

export const masmLanguage = {
  tokenPostfix: '.masm',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'proc', 'export', 'begin', 'end', 'use', 'const', 'adv_map',
    'if', 'else', 'while', 'repeat',
  ],
  constants: ['true', 'false'],
  builtins: [
    'exec', 'call', 'syscall', 'dynexec', 'dyncall', 'procref',
    'adv_push', 'adv_loadw', 'adv_pipe',
    'assert', 'assertz', 'assert_eq', 'assert_eqw', 'err', 'debug',
  ],
  opcodes: [
    'push', 'pop', 'drop', 'dropw', 'dup', 'dupw', 'swap', 'swapw',
    'movup', 'movdn', 'movupw', 'movdnw', 'padw', 'nop',
    'loc_load', 'loc_store', 'loc_loadw', 'loc_storew', 'locaddr',
    'mem_load', 'mem_store', 'mem_loadw', 'mem_storew',
    'add', 'sub', 'mul', 'div', 'neg', 'inv', 'pow2',
    'eq', 'neq', 'lt', 'lte', 'gt', 'gte', 'not', 'and', 'or', 'xor',
    'u32lt', 'u32lte', 'u32gt', 'u32gte', 'u32add', 'u32sub', 'u32mul',
    'u32div', 'u32mod', 'u32divmod', 'u32and', 'u32or', 'u32xor',
    'u32checked_add', 'u32checked_sub', 'u32checked_mul', 'u32checked_div',
    'u32wrapping_add', 'u32wrapping_sub', 'u32overflowing_add', 'u32overflowing_sub',
    'hmerge', 'hperm', 'mtree_get', 'mtree_set',
  ],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/#![^\r\n]*/, 'comment.doc'],
      [/#[^\r\n]*/, 'comment'],
      [/"/, 'string', '@string'],
      [/\b(?:proc|export)\b/, 'keyword', '@afterProc'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*/, 'number'],
      [/[A-Za-z_][A-Za-z0-9_]*/, {
        cases: {
          '@keywords': 'keyword',
          '@constants': 'constant',
          '@builtins': 'support.function',
          '@opcodes': 'type.identifier',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/::|\.|->|=|[+\-*/]/, 'operator'],
      [/[,;:]/, 'delimiter'],
    ],
    afterProc: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_.]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    string: doubleQuotedString,
  },
};

export const swayLanguage = {
  tokenPostfix: '.sway',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'contract', 'script', 'predicate', 'library', 'abi', 'storage',
    'configurable', 'fn', 'let', 'mut', 'const', 'pub', 'use', 'mod',
    'struct', 'enum', 'trait', 'impl', 'for', 'while', 'if', 'else',
    'match', 'return', 'break', 'continue', 'ref', 'as', 'in', 'where',
    'self', 'Self', 'super', 'asm', 'deref', 'type',
  ],
  typeKeywords: [
    'bool', 'u8', 'u16', 'u32', 'u64', 'u256', 'b256', 'str', 'raw_ptr',
    'raw_slice', 'Address', 'AssetId', 'ContractId', 'Identity', 'Option',
    'Result', 'Vec', 'Bytes', 'StorageMap', 'StorageVec',
  ],
  builtins: ['require', 'revert', 'assert', 'assert_eq', 'log', 'msg_sender', 'msg_amount'],
  constants: ['true', 'false', 'None', 'Some', 'Ok', 'Err'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/\/[^\r\n]*/, 'comment.doc'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/#\[[^\]]*\]/, 'meta'],
      [/"/, 'string', '@string'],
      [/\bfn\b/, 'keyword', '@afterFn'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*(?:u8|u16|u32|u64|u256)?/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@constants': 'constant',
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@keywords': 'keyword',
          '@builtins': 'support.function',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/->|=>|::|==|!=|<=|>=|&&|\|\||<<|>>|\+=|-=|\*=|\/=|[=+\-*/%&|^~!<>?:]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterFn: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    comment: cBlockComment,
    string: doubleQuotedString,
  },
};

export const aikenLanguage = {
  tokenPostfix: '.aiken',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'validator', 'spend', 'mint', 'withdraw', 'publish', 'vote', 'propose',
    'fn', 'let', 'expect', 'when', 'is', 'if', 'else',
    'and', 'or', 'not', 'type', 'opaque', 'pub', 'const',
    'use', 'test', 'fail', 'trace', 'todo', 'as', 'via', 'bench', 'once',
  ],
  typeKeywords: [
    'Int', 'Bool', 'ByteArray', 'String', 'Data', 'Option', 'List', 'Pair',
    'Void', 'Never', 'Ordering',
  ],
  constants: ['True', 'False', 'None', 'Some'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/\/[^\r\n]*/, 'comment.doc'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/@"/, 'string', '@string'],
      [/#"/, 'string', '@string'],
      [/"/, 'string', '@string'],
      [/0[xX][0-9A-Fa-f_]+/, 'number.hex'],
      [/[0-9][0-9_]*/, 'number'],
      [/\b(?:fn|validator|test)\b/, 'keyword', '@afterDecl'],
      [/\btype\b/, 'keyword', '@afterType'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@constants': 'constant',
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@keywords': 'keyword',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/->|\|>|==|!=|<=|>=|\|\||&&|[=+\-*/%<>!?:.]/, 'operator'],
      [/[,;]/, 'delimiter'],
    ],
    afterDecl: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    afterType: [
      [/[ \t]+/, 'white'],
      [/[A-Z][A-Za-z0-9_]*/, 'type.identifier', '@pop'],
      ['', '', '@pop'],
    ],
    string: doubleQuotedString,
  },
};

export const cadenceLanguage = {
  tokenPostfix: '.cadence',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'access', 'all', 'self', 'contract', 'account', 'fun', 'let', 'var',
    'resource', 'struct', 'event', 'emit', 'create', 'destroy', 'import',
    'from', 'return', 'if', 'else', 'while', 'for', 'in', 'pre', 'post',
    'init', 'entitlement', 'attachment', 'interface', 'transaction',
    'prepare', 'execute', 'pub', 'priv', 'as', 'is', 'view', 'break',
    'continue', 'switch', 'case', 'default', 'auth', 'type', 'alias',
    'attach', 'remove', 'to',
  ],
  typeKeywords: [
    'UFix64', 'Fix64', 'UInt256', 'UInt128', 'UInt64', 'UInt32', 'UInt16', 'UInt8', 'UInt',
    'Int256', 'Int128', 'Int64', 'Int32', 'Int16', 'Int8', 'Int',
    'Word64', 'Word32', 'Word16', 'Word8', 'Address', 'String', 'Character',
    'Bool', 'AnyStruct', 'AnyResource', 'Void', 'Never', 'Type', 'Path',
    'StoragePath', 'PublicPath', 'PrivatePath', 'Capability',
  ],
  builtins: ['panic', 'assert', 'log', 'getAccount', 'getCurrentBlock'],
  constants: ['true', 'false', 'nil'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/\/[^\r\n]*/, 'comment.doc'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/"/, 'string', '@string'],
      [/\bfun\b/, 'keyword', '@afterFn'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*(?:\.[0-9_]+)?/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@keywords': 'keyword',
          '@constants': 'constant',
          '@builtins': 'support.function',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/<-|->|\?\?|==|!=|<=|>=|&&|\|\||[=+\-*/%&|^~!<>?:@]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterFn: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    comment: cBlockComment,
    string: doubleQuotedString,
  },
};

export const tolkLanguage = {
  tokenPostfix: '.tolk',
  defaultToken: '',
  brackets: standardBrackets,
  keywords: [
    'tolk', 'import', 'fun', 'get', 'var', 'val', 'const', 'global', 'type',
    'struct', 'enum', 'return', 'if', 'else', 'while', 'do', 'repeat', 'until',
    'match', 'try', 'catch', 'throw', 'break', 'continue', 'mutate', 'redef',
    'as', 'is', 'asm', 'builtin', 'lazy', 'private', 'readonly', 'self',
  ],
  typeKeywords: [
    'int', 'bool', 'cell', 'slice', 'builder', 'tuple', 'coins', 'coin',
    'address', 'void', 'never', 'null', 'uint8', 'uint16', 'uint32', 'uint64',
    'uint128', 'uint256', 'int8', 'int16', 'int32', 'int64', 'int128', 'int256',
    'bits256', 'dict', 'map',
  ],
  builtins: ['assert', 'throwIf', 'throwUnless', 'beginCell', 'createMessage', 'blockchain'],
  constants: ['true', 'false', 'null'],
  tokenizer: {
    root: [
      [/[ \t\r\n]+/, 'white'],
      [/\/\/\/[^\r\n]*/, 'comment.doc'],
      [/\/\/[^\r\n]*/, 'comment'],
      [/\/\*/, 'comment', '@comment'],
      [/@[A-Za-z_][A-Za-z0-9_]*/, 'meta'],
      [/"/, 'string', '@string'],
      [/\bfun\b/, 'keyword', '@afterFn'],
      [/0[xX][0-9a-fA-F_]+/, 'number.hex'],
      [/[0-9][0-9_]*/, 'number'],
      [/[A-Z][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@default': 'type.identifier',
        },
      }],
      [/[a-z_][A-Za-z0-9_]*/, {
        cases: {
          '@typeKeywords': 'keyword.type',
          '@keywords': 'keyword',
          '@builtins': 'support.function',
          '@constants': 'constant',
          '@default': 'identifier',
        },
      }],
      [/[{}()\[\]]/, '@brackets'],
      [/->|=>|==|!=|<=|>=|&&|\|\||<<|>>|\+=|-=|\*=|\/=|[=+\-*/%&|^~!<>?:]/, 'operator'],
      [/[,;.]/, 'delimiter'],
    ],
    afterFn: [
      [/[ \t]+/, 'white'],
      [/[A-Za-z_][A-Za-z0-9_]*/, 'entity.name.function', '@pop'],
      ['', '', '@pop'],
    ],
    comment: cBlockComment,
    string: doubleQuotedString,
  },
};
