use crate::{
    lang::Lang,
    source_access::{HOST_READS_REFUSED, SourceAccessHandle},
    task::{
        Branch, BranchExtent, BranchId, BranchState, CoreTrace, Location, LoopShape, LoopShapeId, NO_BRANCH_ID,
        NO_POSITION, Position,
    },
};
use codetracer_trace_types::Line;
use log::{debug, info, trace, warn};
use once_cell::sync::Lazy;
use std::collections::HashMap;
use std::error::Error;
use std::fs;
use std::path::{Component, Path, PathBuf};

#[cfg(feature = "syntax-highlight")]
use tree_sitter::{Node, Parser, Tree}; // Language,
#[cfg(feature = "syntax-highlight")]
use tree_sitter_traversal2::{Order, traverse_tree};

#[cfg(feature = "syntax-highlight")]
#[derive(Debug, Clone)]
pub struct NodeNames {
    if_conditions: Vec<String>,
    else_conditions: Vec<String>,
    loops: Vec<String>,
    branches_body: Vec<String>,
    functions: Vec<String>,
    branches: Vec<String>,
    values: Vec<String>,
    comments: Vec<String>,
}

/// Languages whose name extractor names every variable a line uses, so a
/// line of an analysed file with no names has none: the flow shows nothing
/// for it rather than falling back to the recorded frame's locals
/// ([`ExprLoader::get_expr_list`]).
///
/// - Solidity: an EVM recording's frame also carries the contract's storage
///   (state variables), which are not locals of the function.
/// - Python: a module frame's locals are its globals — every import, every
///   function, and `__builtins__`, the whole builtins module. The fallback
///   copied them, at full depth, into each name-less module-level step: the
///   first-stop flow of `py_sudoku_solver` was 16.7 MB, 15.2 MB of it
///   `__builtins__` (codetracer-pm issue
///   `2026-11-04-python-first-stop-load-flow-returns-14-mb-twice-and-stalls-the-vscode-extension-host`).
///   Inside a function the fallback showed every local on a line such as
///   `pass` or `print("…")`, which mentions none of them.
/// - Rust: the fallback reads the frame's locals from the replay worker with
///   no depth limit, so each name-less line of a loop (`print!(". ")`,
///   `println!()`, a closing `}`) carried a full copy of every local. In the
///   flow of `print_board` in the Rust sudoku solver (a 9×9 `board`), 61 such
///   steps carried 2.1 MB of the 3.4 MB `ct/updated-flow`, and their `LoadLocals`
///   queries were the slowest the walk made (codetracer-pm issue
///   `2026-11-15-mcr-rust-sudoku-load-flow-takes-19-to-48-seconds`). The Rust
///   extractor names the variables a macro's arguments use (`print!("{} ", val)`
///   names `val`), so an empty list means the line uses none.
/// - PHP: PHP variables are syntactically distinct (`$name`), so the tree-sitter
///   extractor names every local variable a line touches. A line with no `$var`
///   references (`return;`, `ct_annotate('http.route', '/api/checkout');`,
///   `json_response(500, [`) uses none; without this entry `get_expr_list`
///   returned `None` and the flow walker fell back to `load_locals()`, listing
///   every live frame variable on every unrelated line.
const LINE_NAMES_ARE_AUTHORITATIVE: &[Lang] = &[Lang::Solidity, Lang::PythonDb, Lang::Rust, Lang::Php];

#[cfg(feature = "syntax-highlight")]
static NODE_NAMES: Lazy<HashMap<Lang, NodeNames>> = Lazy::new(|| {
    let mut m = HashMap::new();
    m.insert(
        Lang::RubyDb,
        NodeNames {
            if_conditions: vec!["if".to_string()],
            else_conditions: vec!["elsif".to_string(), "else".to_string()],
            loops: vec!["while".to_string(), "until".to_string(), "for".to_string()],
            branches_body: vec!["then".to_string(), "call".to_string()],
            branches: vec!["then".to_string(), "call".to_string()],
            functions: vec!["method".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    let c_node_names = NodeNames {
        if_conditions: vec!["if_statement".to_string()],
        else_conditions: vec!["else_clause".to_string()],
        loops: vec![
            "for_statement".to_string(),
            "while_statement".to_string(),
            "do_statement".to_string(),
        ],
        branches_body: vec!["compound_statement".to_string()],
        branches: vec!["compound_statement".to_string()],
        functions: vec!["function_definition".to_string()],
        values: vec!["identifier".to_string()],
        comments: vec!["//".to_string()],
    };
    m.insert(Lang::C, c_node_names);

    let cpp_node_names = NodeNames {
        if_conditions: vec!["if_statement".to_string()],
        else_conditions: vec!["else_clause".to_string()],
        loops: vec![
            "for_statement".to_string(),
            "while_statement".to_string(),
            "do_statement".to_string(),
        ],
        branches_body: vec!["compound_statement".to_string()],
        branches: vec!["compound_statement".to_string()],
        functions: vec!["function_definition".to_string()],
        values: vec!["identifier".to_string()],
        comments: vec!["//".to_string()],
    };
    m.insert(Lang::Cpp, cpp_node_names);

    let pascal_node_names = NodeNames {
        if_conditions: vec!["ifElse".to_string()],
        else_conditions: vec!["else".to_string()],
        loops: vec!["for".to_string()],
        branches_body: vec!["block".to_string()],
        branches: vec!["block".to_string()],
        functions: vec!["defProc".to_string()],
        values: vec!["identifier".to_string()],
        comments: vec!["comment".to_string()],
    };
    m.insert(Lang::Pascal, pascal_node_names);

    let rust_node_names = NodeNames {
        if_conditions: vec!["if_expression".to_string()],
        else_conditions: vec!["else_clause".to_string()],
        loops: vec![
            "for_expression".to_string(),
            "loop_expression".to_string(),
            "while_expression".to_string(),
        ],
        branches_body: vec!["block".to_string()],
        branches: vec!["block".to_string()],
        functions: vec!["function_item".to_string()],
        // NOTE: `.values` is used for other languages inside `is_variable_node` now.
        // However there is custom logic for Rust there
        values: vec!["identifier".to_string()],
        comments: vec!["//".to_string()],
    };

    m.insert(Lang::Noir, rust_node_names.clone());
    // `Lang::Rust`, not `Lang::RustWasm`: LRS-5's second deletion round
    // deleted the wasm variant, and `get_current_language` answers
    // `Lang::Rust` for a `.rs` whichever way the recording was made.  Without
    // this key a wasm Rust recording would have found NO node names at all.
    m.insert(Lang::Rust, rust_node_names);

    m.insert(
        Lang::PythonDb,
        NodeNames {
            if_conditions: vec!["if_statement".to_string(), "match_statement".to_string()],
            else_conditions: vec!["else_clause".to_string()], // TODO: "case_clause".to_string(),?
            loops: vec!["for_statement".to_string(), "while_statement".to_string()],
            branches_body: vec!["block".to_string()],
            branches: vec!["block".to_string()],
            functions: vec!["function_definition".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Nim language support
    m.insert(
        Lang::Nim,
        NodeNames {
            if_conditions: vec!["if_stmt".to_string(), "when_stmt".to_string(), "case_stmt".to_string()],
            else_conditions: vec!["else_branch".to_string()],
            loops: vec!["for_stmt".to_string(), "while_stmt".to_string()],
            branches_body: vec![
                "inline_stmt_list".to_string(),
                "simple_stmt_line".to_string(),
                "compound_stmt".to_string(),
                "section_stmt".to_string(),
            ],
            // Multi-line Nim `if`/`else` bodies are flattened child lists of
            // `simple_stmt_line` / `compound_stmt` / `section_stmt`; leaving
            // `branches` empty lets `extract_branches` accumulate all body lines
            // into a single Branch before flushing on `else_branch` or loop end.
            branches: vec![],
            functions: vec!["routine_definition".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Go language support
    // tree-sitter-go node types reference:
    // https://github.com/tree-sitter/tree-sitter-go/blob/master/src/node-types.json
    m.insert(
        Lang::Go,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec!["else_clause".to_string()],
            loops: vec!["for_statement".to_string()],
            branches_body: vec!["block".to_string()],
            branches: vec!["block".to_string()],
            functions: vec!["function_declaration".to_string(), "method_declaration".to_string()],
            // Variable detection is handled by is_variable_node() with custom logic;
            // this value is not used for Lang::Go but included for completeness.
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // JavaScript language support
    // tree-sitter-javascript node types reference:
    // https://github.com/tree-sitter/tree-sitter-javascript/blob/master/src/node-types.json
    m.insert(
        Lang::Javascript,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec!["else_clause".to_string()],
            loops: vec![
                "for_statement".to_string(),
                "for_in_statement".to_string(),
                "while_statement".to_string(),
                "do_statement".to_string(),
            ],
            branches_body: vec!["statement_block".to_string()],
            branches: vec!["statement_block".to_string()],
            functions: vec!["function_declaration".to_string(), "method_definition".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Bash language support
    // tree-sitter-bash node types reference:
    // https://github.com/tree-sitter/tree-sitter-bash/blob/master/src/node-types.json
    m.insert(
        Lang::Bash,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec!["elif_clause".to_string(), "else_clause".to_string()],
            loops: vec![
                "for_statement".to_string(),
                "while_statement".to_string(),
                "c_style_for_statement".to_string(),
            ],
            branches_body: vec!["compound_statement".to_string()],
            branches: vec!["compound_statement".to_string()],
            functions: vec!["function_definition".to_string()],
            values: vec!["variable_name".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Zsh language support — reuses tree-sitter-bash grammar and node types
    // since Zsh syntax is very similar to Bash.
    m.insert(
        Lang::Zsh,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec!["elif_clause".to_string(), "else_clause".to_string()],
            loops: vec![
                "for_statement".to_string(),
                "while_statement".to_string(),
                "c_style_for_statement".to_string(),
            ],
            branches_body: vec!["compound_statement".to_string()],
            branches: vec!["compound_statement".to_string()],
            functions: vec!["function_definition".to_string()],
            values: vec!["variable_name".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // PHP language support
    // tree-sitter-php node types reference:
    // https://github.com/tree-sitter/tree-sitter-php/blob/master/php/src/node-types.json
    m.insert(
        Lang::Php,
        NodeNames {
            // `else_if_clause` appears in both `if_conditions` and `else_conditions`:
            // `else_conditions` prevents `process_file` from visiting it as a
            // standalone top-level `if`, while `if_conditions` tells `extract_branches`
            // to keep scanning sibling `else_if_clause` / `else_clause` arms of the
            // same `if_statement`.
            if_conditions: vec!["if_statement".to_string(), "else_if_clause".to_string()],
            else_conditions: vec!["else_if_clause".to_string(), "else_clause".to_string()],
            loops: vec![
                "for_statement".to_string(),
                "foreach_statement".to_string(),
                "while_statement".to_string(),
                "do_statement".to_string(),
            ],
            branches_body: vec!["compound_statement".to_string()],
            branches: vec!["compound_statement".to_string()],
            functions: vec!["function_definition".to_string(), "method_declaration".to_string()],
            values: vec!["name".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Solidity language support
    // tree-sitter-solidity node types reference:
    // https://github.com/JoranHonig/tree-sitter-solidity/blob/master/src/node-types.json
    //
    // Key node types used for flow/omniscience analysis:
    // - `function_definition`: top-level and contract functions (both free functions and methods)
    // - `constructor_definition`: contract constructors (treated as functions for tracing)
    // - `if_statement` / `for_statement` / `while_statement` / `do_while_statement`: control flow
    // - `block_statement`: the `{ ... }` body of functions and control-flow constructs
    // - `identifier`: simple variable and function name references
    // - `variable_declaration_statement`: `uint x = ...;` local variable declarations
    //
    // Note: Solidity's grammar does NOT have a named `else_clause` node.
    // The else branch is an inline `seq('else', $.statement)` inside `if_statement`
    // (see grammar.js:585-597). There is no separately typed else node to match on,
    // so `else_conditions` is empty.
    m.insert(
        Lang::Solidity,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec![],
            loops: vec![
                "for_statement".to_string(),
                "while_statement".to_string(),
                "do_while_statement".to_string(),
            ],
            branches_body: vec!["block_statement".to_string()],
            branches: vec!["block_statement".to_string()],
            functions: vec!["function_definition".to_string(), "constructor_definition".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // D language support (tree-sitter-d by gdamore)
    // tree-sitter-d uses a single `identifier` node type for all identifiers
    // (no separate `type_identifier` or `field_identifier` like in C/C++).
    // Built-in types (int, float, etc.) are keyword nodes, not identifiers.
    m.insert(
        Lang::D,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec!["else".to_string()],
            loops: vec![
                "for_statement".to_string(),
                "while_statement".to_string(),
                "do_statement".to_string(),
                "foreach_statement".to_string(),
            ],
            branches_body: vec!["block_statement".to_string()],
            branches: vec!["block_statement".to_string()],
            functions: vec!["function_declaration".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Cairo language support (Cairo 1/2 uses Rust-family syntax; tree-sitter-rust
    // parses loop_expression, while_expression, for_expression, if_expression, and function_item cleanly)
    m.insert(
        Lang::Cairo,
        NodeNames {
            if_conditions: vec!["if_expression".to_string()],
            else_conditions: vec!["else_clause".to_string()],
            loops: vec![
                "for_expression".to_string(),
                "loop_expression".to_string(),
                "while_expression".to_string(),
            ],
            branches_body: vec!["block".to_string()],
            branches: vec!["block".to_string()],
            functions: vec!["function_item".to_string(), "function_definition".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["//".to_string(), "comment".to_string()],
        },
    );

    // Circom language support
    // tree-sitter-circom: if_statement, for_statement, while_statement, block_statement
    m.insert(
        Lang::Circom,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec![],
            loops: vec!["for_statement".to_string(), "while_statement".to_string()],
            branches_body: vec!["block_statement".to_string()],
            branches: vec!["block_statement".to_string()],
            functions: vec!["function_definition".to_string(), "template_definition".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Leo language support
    // tree-sitter-leo: conditional_statement, loop_statement, block, function_declaration
    m.insert(
        Lang::Leo,
        NodeNames {
            if_conditions: vec!["conditional_statement".to_string()],
            else_conditions: vec!["branch".to_string()],
            loops: vec!["loop_statement".to_string()],
            branches_body: vec!["block".to_string()],
            branches: vec!["block".to_string()],
            functions: vec!["function_declaration".to_string(), "transition_declaration".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Tolk language support (TON blockchain)
    // tree-sitter-tolk: if_statement, while_statement, do_while_statement, repeat_statement
    m.insert(
        Lang::Tolk,
        NodeNames {
            if_conditions: vec!["if_statement".to_string()],
            else_conditions: vec![],
            loops: vec![
                "while_statement".to_string(),
                "do_while_statement".to_string(),
                "repeat_statement".to_string(),
            ],
            branches_body: vec!["block_statement".to_string()],
            branches: vec!["block_statement".to_string()],
            functions: vec![
                "function_declaration".to_string(),
                "method_declaration".to_string(),
                "get_method_declaration".to_string(),
            ],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Aiken language support (Cardano)
    // tree-sitter-aiken: if, function — functional language with no loops
    m.insert(
        Lang::Aiken,
        NodeNames {
            if_conditions: vec!["if".to_string(), "when".to_string()],
            else_conditions: vec![],
            loops: vec![],
            branches_body: vec!["expression".to_string()],
            branches: vec!["expression".to_string()],
            functions: vec!["function".to_string(), "test".to_string(), "validator".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec![
                "comment".to_string(),
                "module_comment".to_string(),
                "definition_comment".to_string(),
            ],
        },
    );

    // Move language support (Aptos/Sui)
    // tree-sitter-move-on-aptos: if_expression, for/while/loop_expression, block
    m.insert(
        Lang::Move,
        NodeNames {
            if_conditions: vec!["if_expression".to_string()],
            else_conditions: vec![],
            loops: vec![
                "for_expression".to_string(),
                "while_expression".to_string(),
                "loop_expression".to_string(),
            ],
            branches_body: vec!["block".to_string()],
            branches: vec!["block".to_string()],
            functions: vec!["function_declaration".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["line_comment".to_string(), "block_comment".to_string()],
        },
    );

    // Sway language support (Fuel blockchain, Rust-like)
    // tree-sitter-sway: if_expression, else_clause, for/while_expression, block
    let sway_node_names = NodeNames {
        if_conditions: vec!["if_expression".to_string()],
        else_conditions: vec!["else_clause".to_string()],
        loops: vec!["for_expression".to_string(), "while_expression".to_string()],
        branches_body: vec!["block".to_string()],
        branches: vec!["block".to_string()],
        functions: vec!["function_item".to_string()],
        values: vec!["identifier".to_string()],
        comments: vec!["line_comment".to_string(), "block_comment".to_string()],
    };
    m.insert(Lang::Sway, sway_node_names);

    // Miden Assembly (MASM) language support
    // tree-sitter-masm: procedure_definition, if_block, while_block, repeat_block
    m.insert(
        Lang::Masm,
        NodeNames {
            if_conditions: vec!["if_block".to_string()],
            else_conditions: vec![],
            loops: vec!["while_block".to_string(), "repeat_block".to_string()],
            branches_body: vec!["body".to_string()],
            branches: vec!["body".to_string()],
            functions: vec!["procedure_definition".to_string(), "export_definition".to_string()],
            values: vec!["identifier".to_string()],
            comments: vec!["comment".to_string()],
        },
    );

    // Cadence language support (Flow blockchain)
    // tree-sitter-cadence: if_statement, while_statement, for_statement, block
    m.insert(
        Lang::Cadence,
        NodeNames {
            if_conditions: vec!["if_statement".to_string(), "switch_statement".to_string()],
            else_conditions: vec![],
            loops: vec!["while_statement".to_string(), "for_statement".to_string()],
            branches_body: vec!["block".to_string(), "declaration_block".to_string()],
            branches: vec!["block".to_string(), "declaration_block".to_string()],
            functions: vec![
                "function_declaration".to_string(),
                "view_function_declaration".to_string(),
                "init_declaration".to_string(),
            ],
            values: vec!["identifier".to_string()],
            comments: vec![
                "line_comment".to_string(),
                "block_comment".to_string(),
                "doc_comment".to_string(),
            ],
        },
    );

    // Solana and PolkaVM recordings are of Rust source files, and since
    // LRS-5's second deletion round they have no `Lang` variant of their own:
    // a `.rs` in either is `Lang::Rust` and takes the Rust row above.  The two
    // blocks that used to key `Lang::Solana` / `Lang::PolkaVM` here with
    // hand-copied Rust node names are gone with the variants, and nothing is
    // lost -- each was the Rust table re-typed.

    m
});

#[derive(Debug, Clone)]
pub struct FileInfo {
    loop_shapes: Vec<LoopShape>,
    position_loops: HashMap<Position, LoopShapeId>,
    /// The line each loop's `body` node starts on, keyed like
    /// `position_loops`, for the loops whose header spans several lines.
    loop_body_first: HashMap<Position, Position>,
    variables: HashMap<Position, Vec<String>>,
    functions: HashMap<Position, Vec<(String, Position, Position)>>,
    source_code: String,
    file_lines: Vec<String>,
    branch: Vec<Branch>,
    position_branches: HashMap<Position, Branch>,
    // active_loops: Vec<Position>,
    comment_lines: Vec<Position>,
    /// Names the file declares as something other than a variable, which an
    /// identifier use cannot be told apart from syntactically: C/C++ macros
    /// and enum constants, Pascal routines (lowercased; Pascal identifiers
    /// are case-insensitive).
    non_variable_names: std::collections::HashSet<String>,
}

impl FileInfo {
    pub fn new(source_code: &str) -> Self {
        FileInfo {
            loop_shapes: vec![LoopShape::default()],
            position_loops: HashMap::new(),
            loop_body_first: HashMap::new(),
            variables: HashMap::new(),
            functions: HashMap::new(),
            file_lines: vec!["".to_string()],
            source_code: source_code.to_string(),
            branch: vec![],
            position_branches: HashMap::default(),
            // active_loops: vec![],
            comment_lines: vec![],
            non_variable_names: std::collections::HashSet::new(),
        }
    }
}

/// The names a file declares as something other than a variable, for
/// [`FileInfo::non_variable_names`].
#[cfg(feature = "syntax-highlight")]
fn collect_non_variable_names(lang: Lang, tree: &Tree, source: &[u8]) -> std::collections::HashSet<String> {
    let mut names = std::collections::HashSet::new();
    let declaring_kinds: &[&str] = match lang {
        // `#define MAX_SIZE 10`, `#define ADD(a, b) ...`, `enum { RED }`
        Lang::C | Lang::Cpp => &["preproc_def", "preproc_function_def", "enumerator"],
        // `function calculate_sum(...)`, `procedure p;`
        Lang::Pascal => &["declProc"],
        // Contract state (`uint256 storedResult;`, `uint256 constant MAX = 1;`)
        // and every declared name that is not a value of the frame: events,
        // errors, structs, enums, user-defined value types, contracts,
        // interfaces, libraries, functions and modifiers.
        Lang::Solidity => &[
            "state_variable_declaration",
            "constant_variable_declaration",
            "event_definition",
            "error_declaration",
            "struct_declaration",
            "enum_declaration",
            "user_defined_type_definition",
            "contract_declaration",
            "interface_declaration",
            "library_declaration",
            "function_definition",
            "modifier_definition",
        ],
        _ => return names,
    };
    // A local or parameter may share its name with contract state (it then
    // shadows it); such a name stays a variable.
    let local_declaring_kinds: &[&str] = match lang {
        Lang::Solidity => &["variable_declaration", "parameter"],
        _ => &[],
    };
    let mut local_names = std::collections::HashSet::new();
    for node in traverse_tree(tree, Order::Pre) {
        let is_local = local_declaring_kinds.contains(&node.kind());
        if !is_local && !declaring_kinds.contains(&node.kind()) {
            continue;
        }
        if let Some(name) = node.child_by_field_name("name")
            && let Ok(text) = name.utf8_text(source)
        {
            let text = if lang == Lang::Pascal {
                text.to_lowercase()
            } else {
                text.to_string()
            };
            if is_local {
                local_names.insert(text);
            } else {
                names.insert(text);
            }
        }
    }
    names.retain(|name| !local_names.contains(name));
    names
}

#[cfg(feature = "syntax-highlight")]
fn field_name_in_parent(node: &Node) -> Option<String> {
    let parent = node.parent()?;
    let mut cursor = parent.walk();
    if !cursor.goto_first_child() {
        return None;
    }

    loop {
        if cursor.node() == *node {
            return cursor.field_name().map(|name| name.to_string());
        }
        if !cursor.goto_next_sibling() {
            break;
        }
    }
    None
}

/// The lines `branch` occupies, or `None` if the grammar never located them.
///
/// The single statement of what makes an arm's span usable, shared by the
/// per-file `branch_extents` and the per-step `branch_extent_at_header` so a
/// span one of them reports and the other rejects is not constructible.
///
/// A branch whose body node was never identified is SKIPPED rather than
/// reported with a sentinel. `Branch::new` leaves both positions at
/// `NO_POSITION` and `extract_branches` only overwrites them when it finds a
/// `branches_body` node for the language, so a language whose node names are
/// not configured yields no extents at all — and "no extent" propagates as "no
/// claim", which is the correct rendering of "nothing is known about this
/// line". Emitting `-1..-1` would instead be a claim, and an empty one that
/// ranges over nothing only by accident.
fn locatable_extent(branch: &Branch) -> Option<BranchExtent> {
    if branch.is_none
        || branch.header_line.0 == NO_POSITION
        || branch.code_first_line.0 == NO_POSITION
        || branch.code_last_line.0 == NO_POSITION
    {
        return None;
    }
    // An arm whose body ends before it begins is not a span. This is reachable
    // for a one-line arm written `if c { f(); }`, where `code_first_line` is
    // the header line + 1 and `code_last_line` is the header line itself — a
    // range no reader must take for "everything from here down".
    if branch.code_last_line.0 < branch.code_first_line.0 {
        return None;
    }
    Some(BranchExtent {
        first_line: branch.code_first_line.0 as usize,
        last_line: branch.code_last_line.0 as usize,
    })
}

/// Whether ANY sibling arm in `branch`'s `if`/`else if`/`else` chain was
/// observed `Taken` in `check_list`.
///
/// Walks the full `opposite` connected component (guarded by `visited`) so
/// multi-arm `if / else if / else` chains work identically to two-arm
/// `if / else` pairs.
fn sibling_observed_taken(branches: &[Branch], branch: &Branch, check_list: &HashMap<usize, BranchState>) -> bool {
    let start_idx = branch.branch_id.0;
    if start_idx < 0 || (start_idx as usize) >= branches.len() {
        return false;
    }
    let start_idx = start_idx as usize;
    let mut visited = vec![false; branches.len()];
    visited[start_idx] = true;
    let mut stack: Vec<usize> = branch
        .opposite
        .iter()
        .filter_map(|id| usize::try_from(id.0).ok().filter(|&i| i < branches.len()))
        .collect();
    while let Some(idx) = stack.pop() {
        if visited[idx] {
            continue;
        }
        visited[idx] = true;
        let sib = &branches[idx];
        let sib_header = sib.header_line.0 as usize;
        if check_list.get(&sib_header) == Some(&BranchState::Taken) {
            return true;
        }
        for op in &sib.opposite {
            if let Ok(next) = usize::try_from(op.0)
                && next < branches.len()
                && !visited[next]
            {
                stack.push(next);
            }
        }
    }
    false
}

thread_local! {
    /// How many source files [`ExprLoader::parse_file`] has parsed on this
    /// thread. See [`tree_sitter_parses_on_this_thread`].
    static TREE_SITTER_PARSES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

/// The number of tree-sitter parses [`ExprLoader::parse_file`] has run on the
/// calling thread since it started.
///
/// This is the observable for the parse budget of a flow walk. Parsing is a
/// whole-file cost, so it has to be paid once per file a request touches, not
/// once per step it visits: a flow walk that parsed its file on every step
/// made `ct/load-flow` over a loop-heavy function take about thirty seconds
/// (codetracer-pm `issues/2026-10-06-a-stop-inside-a-loop-heavy-python-function-takes-thirty-seconds.md`).
/// A caller reads it before and after a request and compares the difference
/// with the number of files involved.
///
/// It is per thread so that tests running in parallel in one binary do not
/// see each other's parses; a request handled in-process runs on the caller's
/// thread.
pub fn tree_sitter_parses_on_this_thread() -> u64 {
    TREE_SITTER_PARSES.with(|count| count.get())
}

#[derive(Debug, Clone)]
pub struct ExprLoader {
    // parser: Parser,
    processed_files: HashMap<PathBuf, FileInfo>,
    loop_index: i64,
    pub trace: CoreTrace,
    /// Where source text may be read from: the session's rule, shared with
    /// every other loader of the session (see [`crate::source_access`]).
    /// A loader made with [`Self::new`] has its own, which reads the host
    /// as this loader always did.
    source_access: SourceAccessHandle,
    /// Paths [`Self::load_file`] could not read, with the error it got, the
    /// [`crate::vfs::vfs_generation`] it got it at, and the source-reading
    /// rule it was read under.
    ///
    /// `load_location` loads the step's source on EVERY step. In a browser no
    /// path is ever readable from the filesystem, so before this every step
    /// re-ran the whole failing lookup (the filesystem probe, two VFS reads, an
    /// error value) and logged it: a 673,363-step EVM launch logged it about
    /// 245,800 times, each line a worker message. A failure now costs one
    /// lookup per path per loader and is logged once.
    ///
    /// Forgotten when the VFS is written to (the host may push the recording's
    /// sources after the first failure) and when the source-reading rule
    /// changes — whether this loader is handed a new rule
    /// ([`Self::set_source_access`]) or the SHARED rule it holds gains a root.
    /// The second is the common case: the handler's loader fails every
    /// stepped path at construction (`StepLinesLoader::new`), before the trace
    /// folder's `files/` and the extracted bundle are recorded on the handle
    /// (`SourceAccessHandle::set_files_root` / `set_bundled_root`), so a memo
    /// keyed on the VFS alone would hide those copies for the whole session.
    /// A file that APPEARS on disk later is not re-read by this
    /// loader — the same contract as a successful load, which `processed_files`
    /// keeps for the loader's lifetime and never re-reads either. Loaders that
    /// must see a fresh disk are made fresh (each flow walk makes its own).
    failed_loads: HashMap<PathBuf, (u64, crate::source_access::SourceAccess, String)>,
    /// FALSIFIER ARM ONLY — see the arm's note in `get_source_line_v2`. Keyed
    /// by path STRING, which is the whole point: it is design §7.2's named
    /// implementation error made real so the reverse-navigation gate can be
    /// shown to catch it. Absent from every build that does not ask for it.
    #[cfg(feature = "gdh7-falsify-string-keyed-cache")]
    gdh7_string_keyed_cache: HashMap<PathBuf, String>,
}

// TODO: separate into
//  ExprLoader and FileExprLoader
//  ExprLoader should have new/and current pub methods
//  but process_file should initialize
//  unique FileExprLoader and do the processing there
//
//  FileExprLoader will have a `file_info` field
//    and we will cleanup all the processed_files mut usage
//    to just `file_info.field` changes

// ExprLoader process_file would be something like
// let file_expr_loader = FileExprLoader::new(..);
// let file_info = file_expr_loader.process_file(.., ..)?;

/// The source text a host pushed into the in-memory VFS for `path`.
///
/// ## Why this exists, and why it is the ONLY place it is needed
///
/// On `wasm32-unknown-unknown` there is no filesystem. `fs::read_to_string`
/// returns `Unsupported` and `Path::exists()` is unconditionally `false`, so
/// every recorded source path in a browser session is the "missing path"
/// case — not because the source is absent, but because there is nowhere for
/// it to be. A Noir trace produced in the tab *carries* its own source text
/// (`MemoryTrace::source_views[].content`), and the host writes it into the
/// VFS at the recorded path alongside `trace.ct`.
///
/// Everything the engine does with source text funnels through
/// [`ExprLoader::file_source_code`] into `processed_files`:
///
/// * `load_location` reads `file_lines` for the enclosing-function range,
///   which is what puts a name on a stack frame;
/// * `get_source_line_v2` reads the same cache and is the sole source-line
///   acquisition point for the §6.1 origin-chain classifier — the
///   `origin-classifier` crate parses exactly this string;
/// * `Location::missing_path` is computed a few lines below from the same
///   path.
///
/// So one lookup here reaches all of them, and there is no second, separate
/// "source classification" route that would need its own. This is the
/// distinction the VFS work was commissioned to settle: getting the source
/// into the container is *not* sufficient on its own — nothing read the VFS
/// for source before this — and once it is read, position resolution and
/// origin classification are served by the same read.
pub(crate) fn vfs_source_text(path: &Path) -> Option<String> {
    crate::vfs::vfs_read(path.to_string_lossy().as_ref()).and_then(|bytes| String::from_utf8(bytes).ok())
}

/// Whether `path` names something the engine can actually read.
///
/// `Path::exists()` alone is wrong for a browser session for the reason given
/// on [`vfs_source_text`]: it answers `false` for every path on wasm32,
/// including the ones whose text the engine is holding in memory. A
/// `missing_path` computed from it alone reports a source-less session over a
/// trace that shipped its own source.
///
/// Public because `missing_path` was not the only probe built on bare
/// `exists()`. The origin chain in `db.rs` spells the same question four times
/// (`crate::db::source_probe_path`), choosing between `workdir.join(recorded)`
/// and the bare recorded path; on wasm32 that ternary could only ever take the
/// else. Both probes must ask the same question or the two spellings of a path
/// disagree about whether the engine can read it.
pub fn source_is_reachable(path: &Path) -> bool {
    if path.exists() {
        return true;
    }
    vfs_source_text(path).is_some()
}

/// Read a source file from the filesystem, falling back to the VFS.
///
/// Filesystem first, so a native session reads the working tree exactly as it
/// did before; in a browser `fs::read_to_string` is `Unsupported` for every
/// path and the VFS is the only branch that can succeed. Same ordering as
/// [`ExprLoader::file_source_code`] — this is the standalone form, for probes
/// that are not going through the `processed_files` cache.
pub fn source_text(path: &Path) -> Option<String> {
    match fs::read_to_string(path) {
        Ok(text) => Some(text),
        Err(_) => vfs_source_text(path),
    }
}

/// Log that `path` could not be read, the first time any loader in this
/// process fails on it.
///
/// Per process, not per loader: every flow walk makes its own loader, and a
/// browser session walks a flow per step, so a per-loader log would still be
/// a worker message per step. The set holds one entry per distinct unreadable
/// path, which a session bounds by its recording's path table.
fn warn_load_failure_once(path: &Path, message: &str) {
    static WARNED: std::sync::OnceLock<std::sync::Mutex<std::collections::HashSet<PathBuf>>> =
        std::sync::OnceLock::new();
    let first = WARNED
        .get_or_init(Default::default)
        .lock()
        .map(|mut warned| warned.insert(path.to_path_buf()))
        // A poisoned set only loses the dedupe; logging again is harmless.
        .unwrap_or(true);
    if first {
        warn!(
            "expr loader: cannot read {}: {message} — using the trace's own function boundaries \
             (reported once per path)",
            path.display()
        );
    }
}

/// Preprocess Noir `f"..."` format strings for `tree-sitter-rust` while
/// preserving exact byte length, line numbers, and byte column offsets of every
/// interpolated expression.
///
/// Noir uses `f"...{expr1}...{expr2}..."` which `tree-sitter-rust` cannot parse
/// as a single string literal (causing ERROR recovery that turns literal words
/// into identifiers and drops subsequent `let` bindings).
///
/// Rewrites:
/// - `f"text {a} more {b}"` -> `(      a      , b )` (valid Rust tuple/expr at
///   identical byte offsets, keeping every `\n`/`\r` intact)
/// - `f"plain text"` (no interpolations) -> ` "plain text"` (valid Rust string)
#[cfg(feature = "syntax-highlight")]
pub(crate) fn preprocess_noir_fmt_strings(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = bytes.to_vec();
    let len = bytes.len();
    let mut i = 0;

    while i < len {
        // Line comment: skip to newline
        if bytes[i] == b'/' && i + 1 < len && bytes[i + 1] == b'/' {
            i += 2;
            while i < len && bytes[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        // Block comment: skip to matching */
        if bytes[i] == b'/' && i + 1 < len && bytes[i + 1] == b'*' {
            i += 2;
            while i + 1 < len && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(len);
            continue;
        }
        // Noir format string: `f"..."` where `f` is not preceded by an ident char
        if bytes[i] == b'f'
            && i + 1 < len
            && bytes[i + 1] == b'"'
            && (i == 0 || !(bytes[i - 1].is_ascii_alphanumeric() || bytes[i - 1] == b'_'))
        {
            let start = i;
            let mut j = i + 2;
            while j < len {
                if bytes[j] == b'\\' {
                    j = (j + 2).min(len);
                    continue;
                }
                if bytes[j] == b'"' {
                    break;
                }
                j += 1;
            }
            if j >= len {
                // Unterminated string: stop scanning
                break;
            }
            let close_quote = j;

            // Locate `{...}` interpolations (skipping `{{` and `}}`)
            let mut spans: Vec<(usize, usize)> = Vec::new();
            let mut k = start + 2;
            while k < close_quote {
                if bytes[k] == b'\\' {
                    k = (k + 2).min(close_quote);
                    continue;
                }
                if bytes[k] == b'{' {
                    if k + 1 < close_quote && bytes[k + 1] == b'{' {
                        k += 2;
                        continue;
                    }
                    let expr_start = k + 1;
                    let mut depth = 1usize;
                    k += 1;
                    while k < close_quote && depth > 0 {
                        if bytes[k] == b'{' {
                            depth += 1;
                        } else if bytes[k] == b'}' {
                            depth -= 1;
                            if depth == 0 {
                                break;
                            }
                        }
                        k += 1;
                    }
                    if depth == 0 {
                        let expr_end = k;
                        let inner = &bytes[expr_start..expr_end];
                        if inner.iter().any(|b| !b.is_ascii_whitespace()) {
                            spans.push((expr_start, expr_end));
                        }
                        k += 1;
                    }
                } else if bytes[k] == b'}' && k + 1 < close_quote && bytes[k + 1] == b'}' {
                    k += 2;
                } else {
                    k += 1;
                }
            }

            if spans.is_empty() {
                // No interpolations: turn `f"..."` into ` "..."`
                out[start] = b' ';
            } else {
                // Replace entire `f"..."` with `( ...expr1..., ...expr2... )`
                for b in &mut out[start..=close_quote] {
                    if *b != b'\n' && *b != b'\r' {
                        *b = b' ';
                    }
                }
                out[start] = b'(';
                out[close_quote] = b')';
                for (span_idx, &(es, ee)) in spans.iter().enumerate() {
                    out[es..ee].copy_from_slice(&bytes[es..ee]);
                    if span_idx + 1 < spans.len() {
                        // Place comma at the closing `}` byte right after `ee`
                        if ee < close_quote && out[ee] != b'\n' && out[ee] != b'\r' {
                            out[ee] = b',';
                        }
                    }
                }
            }
            i = close_quote + 1;
            continue;
        }
        // Regular string literal: skip contents so `f"` inside `"..."` is ignored
        if bytes[i] == b'"' {
            i += 1;
            while i < len {
                if bytes[i] == b'\\' {
                    i = (i + 2).min(len);
                    continue;
                }
                if bytes[i] == b'"' {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        i += 1;
    }

    debug_assert_eq!(out.len(), bytes.len());
    String::from_utf8(out).unwrap_or_else(|_| raw.to_string())
}

#[allow(clippy::unwrap_used)]
impl ExprLoader {
    pub fn new(trace: CoreTrace) -> Self {
        Self::with_source_access(trace, SourceAccessHandle::default())
    }

    /// A loader that may read recorded paths on this host (see
    /// [`crate::source_access::SourceAccess::reading_host`]). [`Self::new`]
    /// reads only the recording's own copies.
    pub fn reading_host(trace: CoreTrace) -> Self {
        let access = SourceAccessHandle::new(crate::source_access::SourceAccess::reading_host());
        Self::with_source_access(trace, access)
    }

    /// A loader that reads source text under a session's rule.
    pub fn with_source_access(trace: CoreTrace, source_access: SourceAccessHandle) -> Self {
        ExprLoader {
            processed_files: HashMap::new(),
            failed_loads: HashMap::new(),
            loop_index: 1,
            trace,
            source_access,
            #[cfg(feature = "gdh7-falsify-string-keyed-cache")]
            gdh7_string_keyed_cache: HashMap::new(),
        }
    }

    /// The rule this loader reads source text under.
    pub fn source_access(&self) -> &SourceAccessHandle {
        &self.source_access
    }

    /// Puts this loader under a session's rule. Every file read so far is
    /// dropped, so nothing read under the previous rule is served under
    /// the new one.
    pub fn set_source_access(&mut self, source_access: SourceAccessHandle) {
        self.source_access = source_access;
        self.processed_files.clear();
        self.failed_loads.clear();
    }

    /// The spelling of a recorded path the origin code probes: under the
    /// recorded working directory when that file is reachable, else the
    /// recorded path as given ([`crate::db::source_probe_path`]). With host
    /// reads off nothing on this host is consulted to choose: only the
    /// in-memory VFS, which holds the recording's own bytes (a browser host
    /// fills it from the recording), decides between the two spellings, and
    /// otherwise the working-directory spelling is used (the recording's
    /// copies are found from it by suffix). A recorded path is never stat'ed
    /// on this host.
    pub fn source_probe_path(&self, workdir: &Path, path_str: &str) -> PathBuf {
        if self.source_access.get().host_reads_allowed() {
            return crate::db::source_probe_path(workdir, path_str);
        }
        let joined = workdir.join(path_str);
        if vfs_source_text(&joined).is_none() && vfs_source_text(Path::new(path_str)).is_some() {
            PathBuf::from(path_str)
        } else {
            joined
        }
    }

    /// The current bytes of `path` for checking a continuation token's
    /// `filesystem` digest (spec §5.3.1 step 3). The token is client data, so
    /// `path` is whatever the client wrote: with host reads allowed it is
    /// read on this host, as the digest was issued from it; with host reads
    /// off only the recording's own copy is consulted (the one
    /// [`Self::source_digest_bytes`] hashed at issue), and `None` means
    /// there is nothing to compare, never a host read.
    pub fn token_digest_bytes(&self, path: &Path) -> Option<Vec<u8>> {
        let access = self.source_access.get();
        if access.host_reads_allowed() {
            return fs::read(path).ok();
        }
        if let Some(info) = self.processed_files.get(path) {
            return Some(info.source_code.clone().into_bytes());
        }
        access.read_recording_copy(path).map(String::into_bytes)
    }

    /// The bytes a continuation token's source digest covers for a line read
    /// from `probe_path` with `origin` (spec §5.3.1): the bundled copy for
    /// [`SourceOrigin::BundledMetaData`]; for [`SourceOrigin::Filesystem`]
    /// the file on this host when host reads are allowed, and otherwise the
    /// recording's copy this loader actually served. With host reads off the
    /// host file is never read, not even to hash it.
    pub fn source_digest_bytes(
        &self,
        probe_path: &Path,
        origin: SourceOrigin,
        meta_dat_sources_root: Option<&Path>,
    ) -> Option<Vec<u8>> {
        let host_reads = self.source_access.get().host_reads_allowed();
        match origin {
            SourceOrigin::BundledMetaData => match meta_dat_sources_root {
                Some(root) => {
                    let candidate = root.join(probe_path.strip_prefix("/").unwrap_or(probe_path));
                    crate::source_access::read_contained(root, &candidate).map(String::into_bytes)
                }
                None if host_reads => fs::read(probe_path).ok(),
                None => None,
            },
            SourceOrigin::Filesystem if host_reads => fs::read(probe_path).ok(),
            SourceOrigin::Filesystem => self
                .processed_files
                .get(probe_path)
                .map(|info| info.source_code.clone().into_bytes()),
            SourceOrigin::Unavailable if host_reads => fs::read(probe_path).ok(),
            SourceOrigin::Unavailable => None,
        }
    }

    pub fn get_current_language(&self, path: &Path) -> Lang {
        if let Some(extension) = path.extension() {
            if extension == "nr" {
                Lang::Noir
            } else if extension == "rb" {
                // `RubyDb` is THE Ruby member since LRS-4 deleted the retired
                // rr backend `Ruby`, which this used to answer.
                Lang::RubyDb
            } else if extension == "c" {
                Lang::C
            } else if extension == "cpp" || extension == "cc" {
                Lang::Cpp
            } else if extension == "pas" {
                Lang::Pascal
            } else if extension == "rs" {
                // `.rs` is Rust.  This said `Lang::RustWasm // TODO RustWasm?`
                // until LRS-5's second deletion round deleted the variant --
                // the TODO was right, and the answer is the language.
                Lang::Rust
            } else if extension == "py" {
                Lang::PythonDb
            } else if extension == "nim" || extension == "nims" || extension == "nimble" {
                Lang::Nim
            } else if extension == "go" {
                Lang::Go
            } else if extension == "js"
                || extension == "mjs"
                || extension == "cjs"
                || extension == "ts"
                || extension == "tsx"
            {
                Lang::Javascript
            } else if extension == "sh" || extension == "bash" {
                Lang::Bash
            } else if extension == "zsh" {
                Lang::Zsh
            } else if extension == "d" || extension == "di" {
                Lang::D
            } else if extension == "sol" {
                Lang::Solidity
            } else if extension == "ex" || extension == "exs" {
                Lang::Elixir
            } else if extension == "erl" || extension == "hrl" {
                Lang::Erlang
            } else if extension == "php" {
                Lang::Php
            } else if extension == "gd" {
                Lang::GDScript
            } else if extension == "cairo" {
                Lang::Cairo
            } else if extension == "circom" {
                Lang::Circom
            } else if extension == "leo" {
                Lang::Leo
            } else if extension == "sw" {
                Lang::Sway
            } else if extension == "move" {
                Lang::Move
            } else if extension == "cdc" {
                Lang::Cadence
            } else if extension == "ak" {
                Lang::Aiken
            } else if extension == "tolk" {
                Lang::Tolk
            } else if extension == "masm" {
                Lang::Masm
            } else {
                Lang::Unknown
            }
        } else {
            Lang::Unknown
        }
    }

    #[cfg(feature = "syntax-highlight")]
    pub fn parse_file(&self, path: &PathBuf) -> Result<Tree, Box<dyn Error>> {
        TREE_SITTER_PARSES.with(|count| count.set(count.get() + 1));
        let raw = &self.processed_files[path].source_code;
        let lang = self.get_current_language(path);
        info!(
            "parse_file: path={} lang={:?} bytes={}",
            path.display(),
            lang,
            raw.len()
        );

        let mut parser = Parser::new();
        if lang == Lang::Noir || lang == Lang::Rust || lang == Lang::Cairo {
            parser.set_language(&tree_sitter_rust::LANGUAGE.into())?;
        } else if lang == Lang::C {
            parser.set_language(&tree_sitter_c::LANGUAGE.into())?;
        } else if lang == Lang::Cpp {
            parser.set_language(&tree_sitter_cpp::LANGUAGE.into())?;
        } else if lang == Lang::Pascal {
            parser.set_language(&tree_sitter_pascal::LANGUAGE.into())?;
        } else if lang == Lang::RubyDb {
            parser.set_language(&tree_sitter_ruby::LANGUAGE.into())?;
        } else if lang == Lang::PythonDb {
            parser.set_language(&tree_sitter_python::LANGUAGE.into())?;
        } else if lang == Lang::Nim {
            parser.set_language(&tree_sitter_nim::LANGUAGE.into())?;
        } else if lang == Lang::Go {
            parser.set_language(&tree_sitter_go::LANGUAGE.into())?;
        } else if lang == Lang::Javascript {
            parser.set_language(&tree_sitter_javascript::LANGUAGE.into())?;
        } else if lang == Lang::Bash || lang == Lang::Zsh {
            parser.set_language(&tree_sitter_bash::LANGUAGE.into())?;
        } else if lang == Lang::Php {
            parser.set_language(&tree_sitter_php::LANGUAGE_PHP.into())?;
        } else if lang == Lang::D {
            parser.set_language(&tree_sitter_d::LANGUAGE.into())?;
        } else if lang == Lang::Solidity {
            parser.set_language(&tree_sitter_solidity::LANGUAGE.into())?;
        } else if lang == Lang::Circom {
            parser.set_language(&tree_sitter_circom::LANGUAGE.into())?;
        } else if lang == Lang::Leo {
            parser.set_language(&tree_sitter_leo::LANGUAGE.into())?;
        } else if lang == Lang::Tolk {
            parser.set_language(&tree_sitter_tolk::LANGUAGE.into())?;
        } else if lang == Lang::Aiken {
            parser.set_language(&tree_sitter_aiken::LANGUAGE.into())?;
        } else if lang == Lang::Move {
            parser.set_language(&tree_sitter_move_on_aptos::LANGUAGE.into())?;
        } else if lang == Lang::Sway {
            parser.set_language(&tree_sitter_sway::LANGUAGE.into())?;
        } else if lang == Lang::Masm {
            parser.set_language(&tree_sitter_masm::LANGUAGE.into())?;
        } else if lang == Lang::Cadence {
            parser.set_language(&tree_sitter_cadence::LANGUAGE.into())?;
        } else {
            // Fallback: try Rust grammar for unknown languages
            parser.set_language(&tree_sitter_rust::LANGUAGE.into())?;
        }

        let noir_preprocessed;
        let parse_src: &str = if lang == Lang::Noir {
            noir_preprocessed = preprocess_noir_fmt_strings(raw);
            &noir_preprocessed
        } else {
            raw
        };

        parser
            .parse(parse_src, None)
            .ok_or(format!("problem with parsing {:?}", path).into())
    }

    /// Line `row` (from 1) of a file that is loaded and has it.
    pub fn loaded_source_line(&self, path: &Path, row: usize) -> Option<&str> {
        self.processed_files.get(path)?.file_lines.get(row).map(String::as_str)
    }

    pub fn get_source_line(&self, path: &PathBuf, row: usize) -> String {
        if row < self.processed_files[path].file_lines.len() {
            self.processed_files[path].file_lines[row].clone()
        } else {
            warn!(
                "problem with source file {}; row: {}; lines count: {}; info: {:?}",
                path.display(),
                row,
                self.processed_files[path].file_lines.len(),
                self.processed_files[path]
            );
            "".to_string()
        }
    }

    /// Spec §6.1 "Source-file resolution" — return `(line_text, origin)`
    /// so the M2 origin-chain helpers can attribute the line to either
    /// the trace's bundled `meta_dat/sources/` copy or a filesystem
    /// read. When the loader has already cached the file (via
    /// [`Self::load_file`]) the cached lines are reused.
    ///
    /// The bundled-copy probe falls back when the candidate path does
    /// not exist; failing both yields `SourceOrigin::Unavailable`.
    /// Existing callers continue to use [`Self::get_source_line`] which
    /// preserves the original behaviour.
    /// `generation` is design §7.0's `Location::source_generation` for the
    /// step whose line is being rendered — the version ordinal of that step's
    /// OWN path id, never the newest sharing its string. Callers with no
    /// version information pass `0`, which resolves to the historical
    /// destination and is correct for every single-version trace.
    pub fn get_source_line_v2(
        &mut self,
        path: &PathBuf,
        row: usize,
        meta_dat_sources_root: Option<&Path>,
        generation: i64,
    ) -> (String, SourceOrigin) {
        // Bundled copy first per spec §6.1: when the trace ships its own
        // sources under `meta_dat/sources/`, that is the authoritative
        // line text used for the classifier.
        if let Some(root) = meta_dat_sources_root {
            // `contained_bundled_source_path`, never the raw
            // `bundled_source_path`: `path` is RECORDED data, `read_to_string`
            // resolves `..` through the OS, and this branch attributes whatever
            // it reads to `SourceOrigin::BundledMetaData` — the origin the §6.1
            // classifier treats as immune to disk edits. An unguarded join here
            // is the same over-certification `resolve_bundled_source` refuses,
            // one classifier away.
            //
            // The contained mapping takes the same `generation` the raw one
            // does, so the containment guard and the version key are one
            // lookup: the guard applies to the versioned destination that will
            // actually be read, not to a generation-0 stand-in for it.
            let candidate = contained_bundled_source_path(root, path, generation);

            // FALSIFIER ARM (gdh7_reverse_across_the_boundary_shows_v1, arm 1)
            // — design §7.2's named implementation error, in the shipped code
            // path.
            //
            // "The pane's cache key must be the PATH ID, not the path string.
            // A pane keyed by string will show stale text on exactly one
            // transition in each direction, which is the kind of defect that
            // looks like a rendering glitch and is actually a correctness
            // failure."
            //
            // The arm caches the bundled text under the path STRING, so the
            // first version read for a file wins for the whole session: step
            // forward past the reload and v2's line numbers render against
            // v1's text; step BACK and — if v2 was read first — v1's line
            // numbers render against v2's. The gate must go red either way,
            // which is why it asserts the BYTES on both sides of the boundary
            // and not only the backward one.
            #[cfg(feature = "gdh7-falsify-string-keyed-cache")]
            {
                if let Some(cached) = self.gdh7_string_keyed_cache.get(path) {
                    let line = nth_line(cached, row.saturating_sub(1));
                    return (line, SourceOrigin::BundledMetaData);
                }
                if let Some(candidate) = candidate.as_deref()
                    && let Some(text) = source_text(candidate)
                {
                    self.gdh7_string_keyed_cache.insert(path.clone(), text.clone());
                    let line = nth_line(&text, row.saturating_sub(1));
                    return (line, SourceOrigin::BundledMetaData);
                }
            }

            // `candidate.exists() && fs::read_to_string(..)` — the shape this
            // used to have — is two filesystem calls, and on
            // `wasm32-unknown-unknown` the first is hardwired `false` and the
            // second is `Unsupported`. That made the bundled-source branch
            // unreachable in a browser for any container, which is the read
            // half of why `srcviews.dat` never surfaced there. `source_text`
            // keeps the filesystem first and adds the VFS behind it, so the
            // native answer is unchanged.
            // Opened beneath the root without following a symlink below it
            // (`source_access::read_contained`): the branch labels what it
            // reads as the recording's own copy, so it must not be led out
            // of the bundle by a link planted inside it.
            if let Some(candidate) = candidate
                && let Some(text) = crate::source_access::read_contained(root, &candidate)
            {
                // Match `get_source_line`'s 1-indexed convention: the
                // bundled-source branch is invoked with the same `row`
                // value the cached-file branch consumes (where
                // `file_lines[0]` is a dummy empty entry). Subtract 1
                // for the 0-indexed `nth_line` call.
                let line = nth_line(&text, row.saturating_sub(1));
                return (line, SourceOrigin::BundledMetaData);
            }
        }
        // Fall back to the cached file lines (already populated by
        // load_file) — this is the original [`Self::get_source_line`]
        // path. If the file is not yet cached, attempt a lazy load.
        if !self.processed_files.contains_key(path) && self.load_file(path).is_err() {
            return (String::new(), SourceOrigin::Unavailable);
        }
        if let Some(info) = self.processed_files.get(path)
            && row < info.file_lines.len()
        {
            return (info.file_lines[row].clone(), SourceOrigin::Filesystem);
        }
        (String::new(), SourceOrigin::Unavailable)
    }

    #[cfg(feature = "syntax-highlight")]
    fn extract_expr(&mut self, node: &Node, path: &PathBuf, row: usize) -> String {
        let source_line = self.get_source_line(path, row);
        let start_col = node.start_position().column;
        let end_col = node.end_position().column;
        source_line[start_col..end_col].to_string()
    }

    #[cfg(feature = "syntax-highlight")]
    fn get_method_name(&self, node: &Node, path: &PathBuf) -> Option<String> {
        let lang = self.get_current_language(path);
        if lang == Lang::Php {
            if let Some(name_node) = node.child_by_field_name("name") {
                let name_row = name_node.start_position().row + 1;
                let line = self.get_source_line(path, name_row);
                let start = name_node.start_position().column;
                let end = name_node.end_position().column;
                if end <= line.len() {
                    return Some(line[start..end].to_string());
                }
            }
            return None;
        }

        // Helper function to recursively search for the identifier
        fn find_identifier<'tree>(node: &Node<'tree>, values: &[String], depth: usize) -> Option<Node<'tree>> {
            // Limit recursion depth
            if depth > 5 {
                return None;
            }

            for child in node.children(&mut node.walk()) {
                if values.contains(&child.kind().to_string()) {
                    return Some(child);
                }
                // For Nim, the identifier is inside exported_symbol/symbol
                if (child.kind() == "exported_symbol" || child.kind() == "symbol")
                    && let Some(identifier) = find_identifier(&child, values, depth + 1)
                {
                    return Some(identifier);
                }
            }
            None
        }

        // The name may stand on a later line than the function begins on: a
        // Move `#[test]` above `fun` belongs to the function.
        let name = find_identifier(node, &NODE_NAMES[&lang].values, 0)?;
        self.get_source_line(path, name.start_position().row + 1)
            .get(name.start_position().column..name.end_position().column)
            .map(str::to_string)
    }

    /// The line of the first statement in a body node (comments skipped),
    /// if it has one.
    #[cfg(feature = "syntax-highlight")]
    fn first_statement_line(body: &Node) -> Option<Position> {
        let mut cursor = body.walk();
        body.named_children(&mut cursor)
            .find(|child| child.kind() != "comment")
            .map(|child| Position((child.start_position().row + 1) as i64))
    }

    #[cfg(feature = "syntax-highlight")]
    fn get_first_line(&self, node: &Node) -> Position {
        Position((node.start_position().row + 1) as i64)
    }

    #[cfg(feature = "syntax-highlight")]
    fn get_last_line(&self, node: &Node) -> Position {
        Position((node.end_position().row + 1) as i64)
    }

    #[cfg(feature = "syntax-highlight")]
    fn extract_branches(&mut self, node: &Node, start: &Position, path: &PathBuf, opposite: &BranchId) {
        let lang = self.get_current_language(path);
        let mut branch = Branch::new();
        branch.header_line = *start;
        branch.code_first_line = self.get_first_line(node).inc();
        let mut pushed_branch = false;

        for (i, n) in node.children(&mut node.walk()).enumerate() {
            if NODE_NAMES[&lang].branches_body.contains(&n.kind().to_string()) {
                branch.code_last_line = self.get_last_line(&n);
                branch.is_none = false;
                if NODE_NAMES[&lang].branches.contains(&n.kind().to_string()) {
                    branch.branch_id = BranchId(self.processed_files[path].branch.len() as i64);
                    if opposite != &NO_BRANCH_ID {
                        branch.opposite.push(opposite.clone());
                        self.processed_files.get_mut(path).unwrap().branch[opposite.0 as usize]
                            .opposite
                            .push(branch.branch_id.clone());
                    }
                    self.processed_files.get_mut(path).unwrap().branch.push(branch.clone());
                    pushed_branch = true;
                }
            } else if (NODE_NAMES[&lang].if_conditions.contains(&n.kind().to_string())
                || NODE_NAMES[&lang].else_conditions.contains(&n.kind().to_string()))
                && i > 0
            {
                branch.is_none = false;
                branch.branch_id = BranchId(self.processed_files[path].branch.len() as i64);
                if opposite != &NO_BRANCH_ID {
                    branch.opposite.push(opposite.clone());
                    self.processed_files.get_mut(path).unwrap().branch[opposite.0 as usize]
                        .opposite
                        .push(branch.branch_id.clone());
                }
                self.processed_files.get_mut(path).unwrap().branch.push(branch.clone());
                pushed_branch = true;
                self.extract_branches(&n, &self.get_first_line(&n), path, &branch.branch_id.clone());
                if !NODE_NAMES[&lang].if_conditions.contains(&n.kind().to_string()) {
                    break;
                }
            }
        }
        if !pushed_branch && !branch.is_none {
            branch.branch_id = BranchId(self.processed_files[path].branch.len() as i64);
            if opposite != &NO_BRANCH_ID {
                branch.opposite.push(opposite.clone());
                self.processed_files.get_mut(path).unwrap().branch[opposite.0 as usize]
                    .opposite
                    .push(branch.branch_id.clone());
            }
            self.processed_files.get_mut(path).unwrap().branch.push(branch);
        }
    }

    fn count_leading_spaces(&mut self, line: &str) -> usize {
        line.chars().take_while(|c| c.is_whitespace()).count()
    }

    #[cfg(feature = "syntax-highlight")]
    fn is_child_by_field_name(parent: &Node, node: &Node, field: &str) -> bool {
        parent.child_by_field_name(field) == Some(*node)
    }

    #[cfg(feature = "syntax-highlight")]
    fn is_variable_node(&self, lang: Lang, node: &Node) -> bool {
        match lang {
            Lang::Rust | Lang::Noir => {
                // NOTE: this is by no mean complete
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                match parent_kind {
                    "macro_definition"
                    | "macro_invocation"
                    | "mod_item"
                    | "enum_variant"
                    | "extern_crate_declaration"
                    | "static_item"
                    | "function_item"
                    | "function_signature_item"
                    | "generic_function" => return false,
                    _ => {}
                }

                let Some(node_name_in_parent) = field_name_in_parent(node) else {
                    return true;
                };

                if parent_kind == "call_expression" && node_name_in_parent == "function" {
                    return false;
                }

                if parent_kind == "scoped_identifier" && node_name_in_parent == "path" {
                    return false;
                }

                if parent_kind == "scoped_identifier"
                    && let Some(grandparent) = parent.parent()
                    && grandparent.kind() == "call_expression"
                {
                    return false;
                }

                true
            }
            Lang::Nim => {
                // Filter out non-variable identifiers in Nim
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out routine definitions (proc, func, method, iterator, etc.)
                // The identifier is the "name" field of routine_definition
                if parent_kind == "routine_definition"
                    && let Some(name_field) = field_name_in_parent(node)
                    && name_field == "name"
                {
                    return false;
                }

                // Filter out exported_symbol (used in routine names, type names, etc.)
                if parent_kind == "exported_symbol"
                    && let Some(grandparent) = parent.parent()
                {
                    let grandparent_kind = grandparent.kind();
                    // Routine definitions, type definitions, enum fields
                    if matches!(grandparent_kind, "routine_definition" | "type_def" | "enum_field_def") {
                        return false;
                    }
                }

                // The DECLARED NAME of a routine, reached through however many
                // wrapper nodes the grammar puts in the way.
                //
                // Neither of the two tests above sees it.  For
                // `proc calculateSum(a: int, b: int): int =` tree-sitter-nim
                // produces
                //
                //     routine_definition
                //       name: exported_symbol
                //         symbol
                //           identifier  "calculateSum"   <- this node
                //
                // so the identifier's parent is `symbol`: not
                // `routine_definition` (first test) and not `exported_symbol`
                // (second test, which only looks one level up from the
                // identifier and therefore only matches an
                // `exported_symbol -> identifier` shape the grammar does not
                // emit here).  The result was that the proc's own name was
                // reported as a variable of the definition line, which is what
                // `nim_mcr_streaming_flow_test`'s `excluded_identifiers` entry
                // for `calculateSum` catches.
                //
                // Climb the wrapper chain instead of enumerating shapes: skip
                // `symbol` / `exported_symbol` / `qualified_identifier` — the
                // nodes tree-sitter-nim interposes between a declaration and
                // its identifier — and ask whether what we surfaced into is the
                // `name` of a declaration.  A `let`/`var` binding surfaces into
                // `decl_def`, which is NOT in the set, so ordinary locals keep
                // being extracted.
                {
                    let mut wrapper = parent;
                    while matches!(wrapper.kind(), "symbol" | "exported_symbol" | "qualified_identifier") {
                        match wrapper.parent() {
                            Some(next) => wrapper = next,
                            None => break,
                        }
                    }
                    if matches!(wrapper.kind(), "routine_definition" | "type_def" | "enum_field_def") {
                        return false;
                    }
                }

                // Filter out function calls - identifier followed by call_suffix
                if (parent_kind == "postfix_expr" || parent_kind == "command_expr")
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "function"
                {
                    return false;
                }

                // Filter out function calls
                // For function calls like run(), the AST structure is:
                //   postfix_expr
                //     postfixable_primary
                //       qualified_identifier
                //         symbol
                //           identifier "run"
                //     call_suffix
                //       (
                //       )
                // So the identifier has ancestors: symbol -> qualified_identifier -> postfixable_primary -> postfix_expr
                // We need to traverse up and check if any ancestor is postfix_expr with a call_suffix child

                // Handle the case where parent is "symbol" (common in Nim)
                let mut current = parent;
                let mut check_parent = parent_kind.to_string();

                // Navigate up through symbol and qualified_identifier to reach postfixable_primary/postfix_expr
                while check_parent == "symbol" || check_parent == "qualified_identifier" {
                    if let Some(next) = current.parent() {
                        current = next;
                        check_parent = current.kind().to_string();
                    } else {
                        break;
                    }
                }

                // Now current should be postfixable_primary
                if check_parent == "postfixable_primary"
                    && let Some(postfix_parent) = current.parent()
                {
                    if postfix_parent.kind() == "postfix_expr" {
                        // Check if there's a call_suffix sibling
                        let mut cursor = postfix_parent.walk();
                        if cursor.goto_first_child() {
                            loop {
                                if cursor.node().kind() == "call_suffix" {
                                    return false; // This is a function call
                                }
                                if !cursor.goto_next_sibling() {
                                    break;
                                }
                            }
                        }
                        // Also check if postfix_expr is inside command_expr (e.g., echo x)
                        if let Some(grandparent) = postfix_parent.parent()
                            && grandparent.kind() == "command_expr"
                        {
                            return false;
                        }
                    }
                    // Direct command_expr as parent of postfixable_primary
                    if postfix_parent.kind() == "command_expr" {
                        return false;
                    }
                }

                // Direct check for postfix_expr or command_expr in the ancestor chain
                if parent_kind == "postfix_expr" || parent_kind == "command_expr" {
                    return false;
                }

                // Filter out type names in type expressions
                // With the symbol node, we need to check: identifier -> symbol -> qualified_identifier -> type_expr
                if parent_kind == "symbol" || parent_kind == "qualified_identifier" {
                    let mut ancestor = parent.parent();
                    // Navigate up past symbol and qualified_identifier
                    while let Some(anc) = ancestor {
                        let anc_kind = anc.kind();
                        if anc_kind == "symbol" || anc_kind == "qualified_identifier" {
                            ancestor = anc.parent();
                        } else if matches!(
                            anc_kind,
                            "type_expr"
                                | "ref_type"
                                | "ptr_type"
                                | "var_type"
                                | "generic_type"
                                | "param_decl"
                                | "object_field"
                        ) {
                            return false;
                        } else {
                            break;
                        }
                    }
                }

                // Filter out import/export identifiers
                if matches!(
                    parent_kind,
                    "import_stmt"
                        | "export_stmt"
                        | "import_expr"
                        | "import_path"
                        | "import_symbol"
                        | "from_import_stmt"
                        | "include_stmt"
                ) {
                    return false;
                }

                true
            }
            Lang::Go => {
                // Go variable detection using tree-sitter-go AST.
                //
                // In Go's tree-sitter grammar, identifiers appear in many contexts.
                // We want to extract only variable references and filter out:
                //   - Function/method names in call expressions
                //   - Package names in selector expressions (e.g., `fmt` in `fmt.Println`)
                //   - Function declarations (the function name itself)
                //   - Import paths
                //   - Type names in type assertions, conversions, and declarations
                //
                // Relevant tree-sitter-go node types:
                //   - `identifier`: local variable/function name
                //   - `call_expression`: function call; `function` field is the callee
                //   - `selector_expression`: dot access; `operand` is the left side,
                //     `field` is the right side (e.g., `fmt.Println`)
                //   - `function_declaration`: `func foo()` — `name` field is the identifier
                //   - `method_declaration`: `func (r Recv) foo()` — `name` field
                //   - `short_var_declaration`: `:=` declarations (variables on the left)
                //   - `import_spec`: import paths (not variables)
                //
                // See: https://github.com/tree-sitter/tree-sitter-go/blob/master/src/node-types.json
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out function/method declaration names
                if (parent_kind == "function_declaration" || parent_kind == "method_declaration")
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out function names in call expressions.
                // In `foo()`, the AST is: call_expression { function: identifier "foo", ... }
                if parent_kind == "call_expression"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "function"
                {
                    return false;
                }

                // Filter out selector expressions used as function calls.
                // In `fmt.Println(...)`, the AST is:
                //   call_expression {
                //     function: selector_expression {
                //       operand: identifier "fmt"
                //       field: field_identifier "Println"
                //     }
                //   }
                // The `fmt` operand is an identifier, so we filter it out when it's
                // the operand of a selector_expression inside a call_expression.
                if parent_kind == "selector_expression"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "operand"
                {
                    // Check if the selector_expression is the callee of a call
                    if let Some(grandparent) = parent.parent()
                        && grandparent.kind() == "call_expression"
                    {
                        return false;
                    }
                }

                // Filter out import identifiers
                if parent_kind == "import_spec" || parent_kind == "import_declaration" {
                    return false;
                }

                // Filter out package clause identifiers
                if parent_kind == "package_clause" {
                    return false;
                }

                // Filter out type identifiers in type contexts
                if (parent_kind == "type_spec" || parent_kind == "type_declaration")
                    && let Some(field_name) = field_name_in_parent(node)
                    && (field_name == "name" || field_name == "type")
                {
                    return false;
                }

                // Filter out parameter names (function parameters are not local variables
                // in the same sense — they are already captured by the debugger separately)
                if parent_kind == "parameter_declaration"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "type"
                {
                    return false;
                }

                true
            }
            Lang::PythonDb => {
                // Filter out non-variable identifiers in Python code.
                //
                // In tree-sitter-python, we want only actual variable references.
                // We filter out:
                //   - Function definition names (`function_definition` → `name` field)
                //   - Class definition names (`class_definition` → `name` field)
                //   - Function names in call expressions (`call` → `function` field)
                //   - Attribute names in attribute access (`attribute` → `attribute` field)
                //   - Object names when used as receiver of a method call
                //   - Decorator identifiers (`decorator` parent)
                //   - Import identifiers (`import_statement`, `import_from_statement`, etc.)
                //   - Type annotation identifiers (`type` parent)
                //   - Parameter definition site identifiers (`parameters` parent)
                //
                // tree-sitter-python node types reference:
                //   https://github.com/tree-sitter/tree-sitter-python/blob/master/src/node-types.json
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out function definition names.
                // AST: function_definition { name: identifier "foo", parameters: ..., body: ... }
                if parent_kind == "function_definition"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out class definition names.
                // AST: class_definition { name: identifier "MyClass", body: ... }
                if parent_kind == "class_definition"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out function names in call expressions.
                // AST: call { function: identifier "print", arguments: argument_list { ... } }
                if parent_kind == "call"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "function"
                {
                    return false;
                }

                // Filter out attribute names in attribute access.
                // AST: attribute { object: identifier, attribute: identifier }
                // The `attribute` field (right side of the dot) is not a variable reference.
                if parent_kind == "attribute"
                    && let Some(field_name) = field_name_in_parent(node)
                {
                    if field_name == "attribute" {
                        return false;
                    }
                    // Filter out the object when the attribute is used as a call function.
                    // E.g., `math.sqrt(x)` — `math` is not a local variable reference.
                    if field_name == "object"
                        && let Some(grandparent) = parent.parent()
                        && grandparent.kind() == "call"
                    {
                        return false;
                    }
                }

                // Filter out decorator identifiers.
                // AST: decorator { @ identifier }
                if parent_kind == "decorator" {
                    return false;
                }

                // Filter out import identifiers.
                // `import os` → import_statement > dotted_name > identifier
                // `from os import path` → import_from_statement > dotted_name/identifier
                // `import os as operating_system` → aliased_import > identifier
                if matches!(
                    parent_kind,
                    "import_statement" | "import_from_statement" | "dotted_name" | "aliased_import"
                ) {
                    return false;
                }

                // Filter out type annotation identifiers.
                // `x: int = 5` → the `int` identifier has parent with field "type"
                if parent_kind == "type" {
                    return false;
                }

                // Filter out parameter definition identifiers.
                // `def foo(a, b):` → parameters > identifier
                if parent_kind == "parameters"
                    || parent_kind == "typed_parameter"
                    || parent_kind == "default_parameter"
                    || parent_kind == "typed_default_parameter"
                    || parent_kind == "list_splat_pattern"
                    || parent_kind == "dictionary_splat_pattern"
                {
                    return false;
                }

                true
            }
            Lang::RubyDb => {
                // Filter out non-variable identifiers in Ruby code.
                //
                // In tree-sitter-ruby, we want only actual variable references.
                // We filter out:
                //   - Method definition names (`method` → `name` field)
                //   - Method names in call expressions (`call` → `method` field)
                //   - Class definition names (`class` → `name` field)
                //   - Module definition names (`module` → `name` field)
                //
                // tree-sitter-ruby node types reference:
                //   https://github.com/tree-sitter/tree-sitter-ruby/blob/master/src/node-types.json
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out method definition names.
                // AST: method { name: identifier "foo", parameters: ..., body: ... }
                if parent_kind == "method"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out method names in call expressions.
                // AST: call { method: identifier "puts", arguments: argument_list { ... } }
                // Bare calls like `puts x` have method field but no receiver.
                if parent_kind == "call"
                    && let Some(field_name) = field_name_in_parent(node)
                {
                    if field_name == "method" {
                        return false;
                    }
                    // Filter out the receiver when it's part of a method call.
                    // E.g., `obj.method(x)` — `obj` is the receiver, not a
                    // standalone variable reference in this call context.
                    if field_name == "receiver" {
                        return false;
                    }
                }

                // Filter out class definition names.
                // AST: class { name: constant "MyClass" }
                // (Class names are typically `constant` nodes, not `identifier`,
                // but handle it defensively.)
                if (parent_kind == "class" || parent_kind == "module")
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out method parameter identifiers.
                // `def foo(a, b)` → method_parameters > identifier
                if parent_kind == "method_parameters"
                    || parent_kind == "block_parameters"
                    || parent_kind == "lambda_parameters"
                {
                    return false;
                }

                true
            }
            Lang::Javascript => {
                // Filter out non-variable identifiers in JavaScript code.
                //
                // In tree-sitter-javascript, we want only actual variable references.
                // We filter out:
                //   - Function declaration names (`function_declaration` → `name` field)
                //   - Function names in call expressions (`call_expression` → `function` field)
                //   - Property names in member expressions (`member_expression` → `property` field)
                //   - Object names when used as receiver of a method call
                //   - Class definition names (`class_declaration` → `name` field)
                //   - Import/export identifiers
                //   - Parameter names in formal_parameters
                //   - Method definition names
                //
                // tree-sitter-javascript node types reference:
                //   https://github.com/tree-sitter/tree-sitter-javascript/blob/master/src/node-types.json
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out function declaration names.
                // AST: function_declaration { name: identifier "foo", parameters: ..., body: ... }
                if (parent_kind == "function_declaration" || parent_kind == "function")
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out method definition names.
                // AST: method_definition { name: property_identifier ... }
                // (method names are usually property_identifier, not identifier,
                // but handle defensively)
                if parent_kind == "method_definition"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out class declaration names.
                // AST: class_declaration { name: identifier "MyClass", body: ... }
                if (parent_kind == "class_declaration" || parent_kind == "class")
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out function names in call expressions.
                // AST: call_expression { function: identifier "foo", arguments: ... }
                if parent_kind == "call_expression"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "function"
                {
                    return false;
                }

                // Filter out property names in member expressions.
                // AST: member_expression { object: identifier, property: property_identifier }
                // The `property` field is usually property_identifier but handle identifier too.
                if parent_kind == "member_expression"
                    && let Some(field_name) = field_name_in_parent(node)
                {
                    if field_name == "property" {
                        return false;
                    }
                    // Filter out the object when the member_expression is a callee.
                    // E.g., `console.log(x)` — `console` is not a local variable reference.
                    if field_name == "object"
                        && let Some(grandparent) = parent.parent()
                        && grandparent.kind() == "call_expression"
                    {
                        return false;
                    }
                }

                // Filter out import/export identifiers.
                if matches!(
                    parent_kind,
                    "import_statement"
                        | "import_specifier"
                        | "import_clause"
                        | "export_statement"
                        | "export_specifier"
                        | "namespace_import"
                        | "named_imports"
                ) {
                    return false;
                }

                // Filter out formal parameter identifiers.
                // `function foo(a, b)` → formal_parameters > identifier
                if parent_kind == "formal_parameters" {
                    return false;
                }

                // Filter out label identifiers.
                if parent_kind == "labeled_statement"
                    || parent_kind == "break_statement"
                    || parent_kind == "continue_statement"
                {
                    return false;
                }

                true
            }
            Lang::Bash | Lang::Zsh => {
                // Filter out non-variable identifiers in Bash/Zsh code.
                //
                // In tree-sitter-bash, variable references use the `variable_name` node type.
                // These appear in:
                //   - Assignments: `x=10` → variable_assignment { variable_name "x", ... }
                //   - Expansions: `$x` → simple_expansion { variable_name "x" }
                //   - For loops: `for x in ...` → for_statement { variable: variable_name "x" }
                //
                // We want to capture actual variable names, filtering out:
                //   - Function names in function definitions
                //   - Command names (the first word of a command)
                //   - Special variables (like $? $# $@ etc.) — these are `special_variable_name`
                //
                // tree-sitter-bash node types reference:
                //   https://github.com/tree-sitter/tree-sitter-bash/blob/master/src/node-types.json

                if node.kind() != "variable_name" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out function definition names.
                // AST: function_definition { name: word "my_func", body: ... }
                // The function name is a `word` node, not `variable_name`, so this
                // should not match — but handle defensively.
                if parent_kind == "function_definition" {
                    return false;
                }

                // Variable assignments and expansions — these ARE variables, keep them
                // variable_assignment: variable_name = value
                // simple_expansion: $ variable_name

                true
            }
            Lang::Php => {
                // In tree-sitter-php, a PHP variable `$foo` is parsed as
                // `(variable_name "$" (name "foo"))`. Matching the inner `name`
                // node extracts `"foo"` without the leading `$`, matching how
                // `codetracer-php-recorder` registers compiled variables
                // (`ZSTR_VAL(op_array->vars[i])`).
                //
                // Function names, method names, class names, types, constants,
                // and `$obj->prop` property names are NOT children of
                // `variable_name`, so they are excluded automatically.
                //
                // Exclude non-local `variable_name` positions:
                //   - `property_element`: class property declarations (`private int $x;`)
                //   - `scoped_property_access_expression` (field `name`): static
                //     property access (`Foo::$bar`, `self::$count`) — whereas a
                //     dynamic class variable `$cls::$bar` is field `scope` and
                //     remains a local variable.
                if node.kind() != "name" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return false;
                };
                if parent.kind() != "variable_name" {
                    return false;
                }
                if let Some(grandparent) = parent.parent() {
                    match grandparent.kind() {
                        "property_element" => return false,
                        "scoped_property_access_expression"
                            if field_name_in_parent(&parent).as_deref() == Some("name") =>
                        {
                            return false;
                        }
                        _ => {}
                    }
                }
                true
            }
            Lang::C | Lang::Cpp => {
                // Filter out non-variable identifiers in C/C++ code.
                //
                // In tree-sitter-c/cpp, variable references use the `identifier` node type,
                // while type names use `type_identifier`, struct fields use `field_identifier`,
                // and labels use `statement_identifier`. These are distinct node types, so we
                // only need to filter `identifier` nodes that appear in non-variable contexts
                // such as function names, macro names, and enum constant names.
                //
                // Without this filtering, the flow preloader would try to evaluate ALL
                // identifiers (including function names like `printf`, `malloc`, etc.) as
                // variables at every step, causing excessive GDB load_value() calls and
                // timeouts on programs with many function calls.
                //
                // References:
                //   - tree-sitter-c node types: https://github.com/tree-sitter/tree-sitter-c/blob/master/src/node-types.json
                //   - tree-sitter-cpp node types: https://github.com/tree-sitter/tree-sitter-cpp/blob/master/src/node-types.json
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out function names in function/method definitions.
                // AST: function_definition > function_declarator > identifier (declarator field)
                if parent_kind == "function_declarator"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "declarator"
                {
                    return false;
                }

                // Filter out function names in call expressions.
                // AST: call_expression > identifier (function field)
                // Example: `printf("hello")` — `printf` is the `function` field.
                if parent_kind == "call_expression"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "function"
                {
                    return false;
                }

                // Filter out macro names in preprocessor definitions.
                // AST: preproc_def > identifier (name field) — e.g. `#define MAX 100`
                //      preproc_function_def > identifier (name field) — e.g. `#define ADD(a,b) ...`
                if (parent_kind == "preproc_def" || parent_kind == "preproc_function_def")
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out macro parameter names in function-like macro definitions.
                // AST: preproc_function_def > preproc_params > identifier
                if parent_kind == "preproc_params" {
                    return false;
                }

                // Filter out identifiers in #include directives.
                if parent_kind == "preproc_include" {
                    return false;
                }

                // Filter out the name half of a namespace-qualified name.
                // AST: qualified_identifier { scope: namespace_identifier "std",
                //                             name: identifier "cout" }
                // A name reached through a namespace (`std::cout`, `ns::x`)
                // has static storage; it is never a local of the frame.
                if parent_kind == "qualified_identifier"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                // Filter out enumerator constant names in enum declarations.
                // AST: enumerator > identifier (name field) — e.g. `enum { RED, GREEN }`
                // Enum constants are compile-time values, not runtime variables.
                if parent_kind == "enumerator"
                    && let Some(field_name) = field_name_in_parent(node)
                    && field_name == "name"
                {
                    return false;
                }

                true
            }
            Lang::D => {
                // Filter out non-variable identifiers in D code.
                //
                // tree-sitter-d uses a single `identifier` node type for ALL identifiers
                // (unlike C/C++ which has separate type_identifier, field_identifier, etc.).
                // Built-in types (int, float, void, etc.) are keyword nodes, not identifiers.
                //
                // We filter out:
                //   - Function names in call expressions (first child of `call_expression`)
                //   - Function declaration names (identifier child of `function_declaration`)
                //   - Import/module identifiers
                //   - Type declaration names (struct, class, enum, interface, union)
                //   - Enum member names
                //   - Template instance names
                //   - Property expression field names (right side of `.`)
                //
                // Reference: https://github.com/gdamore/tree-sitter-d
                if node.kind() != "identifier" {
                    return false;
                }

                let Some(parent) = node.parent() else {
                    return true;
                };

                let parent_kind = parent.kind();

                // Filter out function names in call expressions.
                // AST: call_expression { identifier "writeln", named_arguments { ... } }
                // The function name is the first child (a direct identifier), while
                // arguments are wrapped inside named_arguments.
                if parent_kind == "call_expression" {
                    return false;
                }

                // Filter out function declaration names.
                // AST: function_declaration { type, identifier "foo", parameters, function_body }
                if parent_kind == "function_declaration" {
                    return false;
                }

                // Filter out import/module identifiers.
                // `import std.stdio;` → import_declaration > ... > identifier
                // `module foo.bar;` → module_declaration > ... > identifier
                if parent_kind == "import_declaration"
                    || parent_kind == "module_declaration"
                    || parent_kind == "module_fully_qualified_name"
                {
                    return false;
                }

                // Filter out type declaration names.
                if matches!(
                    parent_kind,
                    "struct_declaration"
                        | "class_declaration"
                        | "enum_declaration"
                        | "interface_declaration"
                        | "union_declaration"
                        | "template_declaration"
                ) {
                    return false;
                }

                // Filter out enum member names.
                // AST: enum_member { identifier "RED", ... }
                if parent_kind == "enum_member" {
                    return false;
                }

                // Filter out template instance names.
                // `foo!bar` → template_instance { identifier "foo", ... }
                if parent_kind == "template_instance" {
                    return false;
                }

                // Filter out field names in property expressions (right side of `.`).
                // AST: property_expression { expr, ".", identifier "field" }
                // The identifier directly under property_expression is the field name.
                if parent_kind == "property_expression" {
                    return false;
                }

                true
            }
            // Sway uses Rust-like syntax — reuse Rust variable detection.
            // `Solana` and `PolkaVM` used to share this arm; LRS-5's second
            // deletion round deleted both variants, and a `.rs` in either kind
            // of recording now reaches the `Lang::Rust` arm above, which is
            // the Rust detection this arm was a copy of.
            Lang::Sway => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    "function_item" | "function_signature_item" | "mod_item" => return false,
                    "use_declaration" | "use_wildcard" | "use_list" | "scoped_use_list" | "use_as_clause" => {
                        return false;
                    }
                    "type_identifier" | "scoped_type_identifier" => return false,
                    _ => {}
                }
                if (parent_kind == "call_expression" || parent_kind == "macro_invocation")
                    && let Some(field) = field_name_in_parent(node)
                    && field == "function"
                {
                    return false;
                }
                true
            }

            // Cairo uses Rust-like syntax (Cairo 1.0)
            Lang::Cairo => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                // Filter out function definitions, use/import, type names
                match parent_kind {
                    "function_definition" | "function_item" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "use_path"
                    | "use_clause"
                    | "mod_item"
                    | "trait_definition"
                    | "impl_item"
                    | "type_identifier"
                    | "scoped_type_identifier" => return false,
                    "call_expression" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "function"
                        {
                            return false;
                        }
                    }
                    _ => {}
                }
                true
            }

            // Circom — filter out template/function names and signal declarations
            Lang::Circom => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    "function_definition" | "template_definition" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "include_directive" => return false,
                    "call_expression" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "function"
                        {
                            return false;
                        }
                    }
                    _ => {}
                }
                true
            }

            // Leo — filter out function/transition names and import paths
            Lang::Leo => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    "function_declaration" | "transition_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "import_declaration" | "import_path" => return false,
                    "struct_declaration" | "record_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "function_call" | "call_expression" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "function"
                        {
                            return false;
                        }
                    }
                    _ => {}
                }
                true
            }

            // Tolk — filter out function/method names
            Lang::Tolk => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    "function_declaration" | "method_declaration" | "get_method_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "import_statement" | "import_path" => return false,
                    "call_expression" | "function_call" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "function"
                        {
                            return false;
                        }
                    }
                    _ => {}
                }
                true
            }

            // Aiken — functional language, filter out function names and module paths
            Lang::Aiken => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    "function" | "test" | "validator" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "import" | "module_path" | "use" => return false,
                    "type_definition" | "type_alias" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    _ => {}
                }
                true
            }

            // MASM — stack-based assembly, identifiers are mainly procedure names and constants
            Lang::Masm => {
                if node.kind() != "identifier" && node.kind() != "const_name" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    // Filter out procedure/export definition names
                    "procedure_definition" | "export_definition" => return false,
                    // Filter out use/import paths
                    "use_statement" | "module_path" => return false,
                    // Filter out instruction opcodes
                    "instruction" => return false,
                    _ => {}
                }
                true
            }

            // Cadence — Swift-like syntax for Flow blockchain
            Lang::Cadence => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    "function_declaration" | "view_function_declaration" | "init_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "contract_declaration"
                    | "struct_declaration"
                    | "resource_declaration"
                    | "enum_declaration"
                    | "event_declaration"
                    | "type_alias_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "import_declaration" => return false,
                    "invocation_expression" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "function"
                        {
                            return false;
                        }
                    }
                    "member_expression" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "member"
                        {
                            return false;
                        }
                    }
                    "parameter" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "label"
                        {
                            return false;
                        }
                    }
                    _ => {}
                }
                true
            }

            // Move — filter out function names, module names, use declarations
            Lang::Move => {
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                let parent_kind = parent.kind();
                match parent_kind {
                    "function_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "module_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "use_declaration" | "use_member" | "use_module" => return false,
                    "struct_declaration" | "enum_declaration" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "name"
                        {
                            return false;
                        }
                    }
                    "call_expression" => {
                        if let Some(field) = field_name_in_parent(node)
                            && field == "function"
                        {
                            return false;
                        }
                    }
                    _ => {}
                }
                true
            }

            Lang::Solidity => {
                // tree-sitter-solidity uses `identifier` for every name; the
                // positions that never hold a value of the frame are:
                //   - `member_expression { property: identifier }`: a member
                //     (`p.x`, `msg.sender`), reached through its object.
                //   - `user_defined_type > identifier`: a type (`Point memory p`).
                //   - the names of event and error parameters and struct members.
                //   - the callee of a call (`require(...)`, `Point(...)`),
                //     the event of an `emit` and the error of a `revert`,
                //     each wrapped in an `expression` node.
                // Declared names used as values (`storedResult = x`) are
                // filtered by name, through `non_variable_names`.
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                match parent.kind() {
                    "member_expression" => field_name_in_parent(node).as_deref() != Some("property"),
                    "user_defined_type" => false,
                    // The named parts of an event, error or struct
                    // (`event Computed(uint256 result)`, `struct P { uint256 x; }`)
                    // are not values of any frame.
                    "event_parameter" | "error_parameter" | "struct_member" => false,
                    "expression" => {
                        let callee_field = match parent.parent().map(|grandparent| grandparent.kind()) {
                            Some("call_expression") => "function",
                            Some("emit_statement") => "name",
                            Some("revert_statement") => "error",
                            _ => return true,
                        };
                        field_name_in_parent(&parent).as_deref() != Some(callee_field)
                    }
                    _ => true,
                }
            }

            Lang::Pascal => {
                // tree-sitter-pascal uses `identifier` for every name, so a
                // variable is told from the rest by where it stands:
                //   - `exprCall { entity: identifier "writeln", args }`: the
                //     routine being called.
                //   - `declProc { name: identifier }`: a routine's own name.
                //   - `typeref > identifier`: a type (`integer`).
                //   - `moduleName > identifier`: the program/unit name.
                // A routine's name also appears as a plain identifier where it
                // is assigned its result (`calculate_sum := r`) or called
                // without arguments; those are filtered by name, through the
                // routines the file declares (`non_variable_names`).
                if node.kind() != "identifier" {
                    return false;
                }
                let Some(parent) = node.parent() else {
                    return true;
                };
                match parent.kind() {
                    "exprCall" => field_name_in_parent(node).as_deref() != Some("entity"),
                    "declProc" => field_name_in_parent(node).as_deref() != Some("name"),
                    "typeref" | "moduleName" => false,
                    _ => true,
                }
            }

            _ => NODE_NAMES[&lang].values.contains(&node.kind().to_string()),
        }
    }

    #[cfg(feature = "syntax-highlight")]
    fn process_node(&mut self, node: &Node, path: &PathBuf) -> Result<(), Box<dyn Error>> {
        let row = node.start_position().row + 1;
        let start = self.get_first_line(node);
        let end = self.get_last_line(node);
        let lang = self.get_current_language(path);
        debug!(
            "process_node {:?} {:?} {:?} {:?} {:?}",
            lang,
            NODE_NAMES[&lang].loops,
            node.kind(),
            start,
            end,
        );
        // extract variable names
        if self.is_variable_node(lang, node) {
            let value = self.extract_expr(node, path, row);
            if lang == Lang::Noir
                && matches!(
                    value.as_str(),
                    "pub" | "unconstrained" | "comptime" | "global" | "Field"
                )
            {
                return Ok(());
            }
            let lookup = if lang == Lang::Pascal {
                value.to_lowercase()
            } else {
                value.clone()
            };
            let file = self.processed_files.get_mut(path).unwrap();
            if !file.non_variable_names.contains(&lookup) {
                let vars = file.variables.entry(start).or_default();
                if !matches!(lang, Lang::Cairo | Lang::Php) || !vars.contains(&value) {
                    vars.push(value);
                }
            }
        // extract function names and positions
        } else if NODE_NAMES[&lang].functions.contains(&node.kind().to_string()) {
            if let Some(name) = self.get_method_name(node, path) {
                info!("register functions from {} to {}", start.0, end.0);
                for i in start.0..end.0 + 1 {
                    self.processed_files
                        .get_mut(path)
                        .unwrap()
                        .functions
                        .entry(Position(i))
                        .or_default()
                        .push((name.to_string(), start, end));
                }
                self.loop_index = 1;
            }
        } else if NODE_NAMES[&lang].loops.contains(&node.kind().to_string()) && start != end {
            let body_first = if lang == Lang::RubyDb {
                // A Ruby loop is registered at its body's first statement.
                node.child_by_field_name("body")
                    .and_then(|body| Self::first_statement_line(&body))
            } else {
                // Where the body begins, when the header is written over
                // several lines; see `loop_body_first`.
                node.child_by_field_name("body")
                    .map(|body| self.get_first_line(&body))
                    .filter(|body_first| body_first.0 > start.0 + 1)
            };
            // A Ruby loop with no statement in its body has no line to mark
            // a pass by: it is not registered, rather than at a line that is
            // not its body's (its `end`, a comment).
            if lang != Lang::RubyDb || body_first.is_some() {
                self.register_loop(start, end, path, body_first)
            }
        } else if lang == Lang::RubyDb && node.kind() == "call" {
            // Any block may run several times (`times`, `loop`, `each`,
            // `map`, `upto`, a project's own iterators), and the parser
            // cannot know how often a method calls its block: each run of a
            // block is a pass. A block that runs once is a loop of one pass.
            // A block on one line has no line of its own to mark a pass by,
            // and is left as it is.
            if let Some(block_node) = node.child_by_field_name("block")
                && let Some(body_first) = block_node
                    .child_by_field_name("body")
                    .and_then(|body| Self::first_statement_line(&body))
                && body_first.0 > self.get_first_line(&block_node).0
            {
                let start = self.get_first_line(&block_node);
                let end = self.get_last_line(&block_node);
                self.register_loop(start, end, path, Some(body_first));
            }
        } else if NODE_NAMES[&lang].if_conditions.contains(&node.kind().to_string()) {
            self.extract_branches(node, &start, path, &NO_BRANCH_ID);
        } else if NODE_NAMES[&lang].comments.contains(&node.kind().to_string()) {
            let source_line = self.get_source_line(path, row);
            if self.count_leading_spaces(&source_line) == node.start_position().column {
                self.processed_files.get_mut(path).unwrap().comment_lines.push(start);
            }
        }
        Ok(())
    }
    fn find_real_path(&self, path: &Path) -> PathBuf {
        if self.trace.imported {
            let trace_files_folder = PathBuf::from(&self.trace.trace_output_folder).join("files");
            // Strip the path root so join works correctly.
            // On Unix: /path -> path
            // On Windows: D:\path -> path  or  D:/path -> path
            let path_str = path.display().to_string();
            let after_root_path = if cfg!(windows) {
                // Windows absolute paths: strip drive letter + colon + separator
                // e.g. "D:\foo" -> "foo", "D:/foo" -> "foo"
                if path_str.len() >= 3
                    && path_str.as_bytes()[1] == b':'
                    && (path_str.as_bytes()[2] == b'\\' || path_str.as_bytes()[2] == b'/')
                {
                    &path_str[3..]
                } else if path_str.starts_with('/') || path_str.starts_with('\\') {
                    &path_str[1..]
                } else {
                    &path_str[..]
                }
            } else {
                &path_str[1..]
            };
            info!("after root path {after_root_path:?}");
            trace_files_folder.join(PathBuf::from(after_root_path))
        } else {
            path.to_path_buf()
        }
    }

    pub fn file_source_code(&self, path: &PathBuf) -> Result<String, Box<dyn Error>> {
        if !self.processed_files.contains_key(path) {
            // With host reads off, only the recording's own copies are read
            // (see `crate::source_access`); `path` is recorded data and is
            // never opened where it points.
            let access = self.source_access.get();
            if !access.host_reads_allowed() {
                return match access.read_recording_copy(path) {
                    Some(text) => Ok(text),
                    None => Err(format!("{}: {}", path.display(), HOST_READS_REFUSED).into()),
                };
            }
            // An imported recording's own copy comes first, read as every
            // copy is (`SourceAccess::read_recording_copy`: inside its
            // folder, no link followed); then the recorded path on this host.
            if self.trace.imported
                && let Some(text) = access.read_recording_copy(path)
            {
                return Ok(text);
            }
            info!("try to read {path:?}");
            match fs::read_to_string(path) {
                Ok(source_code) => Ok(source_code),
                Err(e) => {
                    // The recording's own copy, if the host pushed one. Tried
                    // only AFTER the filesystem so that a native session keeps
                    // reading the working tree; in a browser the read above is
                    // `Unsupported` for every path, so this is the only branch
                    // that can ever succeed there.
                    if let Some(text) = vfs_source_text(&self.find_real_path(path)) {
                        return Ok(text);
                    }
                    if let Some(text) = vfs_source_text(path) {
                        return Ok(text);
                    }
                    Err(e.into())
                }
            }
        } else {
            Ok(self.processed_files[path].source_code.clone())
        }
    }

    /// Read and index `path`, once: a loaded file is kept for this loader's
    /// lifetime, and so is a failure, until the VFS is written to or the
    /// source-reading rule changes (see `failed_loads`). The first failure for
    /// a path is logged (once per process); a repeat returns the same error
    /// without reading anything or logging again.
    pub fn load_file(&mut self, path: &PathBuf) -> Result<(), Box<dyn Error>> {
        if !self.processed_files.contains_key(path) {
            let generation = crate::vfs::vfs_generation();
            let rule = self.source_access.get();
            if let Some((failed_at, failed_under, message)) = self.failed_loads.get(path)
                && *failed_at == generation
                && *failed_under == rule
            {
                return Err(message.clone().into());
            }
            let source_code = match self.file_source_code(path) {
                Ok(source_code) => {
                    self.failed_loads.remove(path);
                    source_code
                }
                Err(e) => {
                    let message = e.to_string();
                    warn_load_failure_once(path, &message);
                    self.failed_loads.insert(path.clone(), (generation, rule, message));
                    return Err(e);
                }
            };
            let mut file_info = FileInfo::new(&source_code);
            file_info
                .file_lines
                .extend(source_code.split('\n').map(|s| s.to_string()).collect::<Vec<_>>());
            file_info.source_code = source_code.clone();
            self.processed_files.insert(path.clone(), file_info);
            #[cfg(feature = "syntax-highlight")]
            match self.parse_file(path) {
                Ok(tree) => {
                    self.process_file(&tree, path)?;
                    info!("info for {:?} loaded", path);
                }
                Err(e) => {
                    self.processed_files.remove(path);
                    warn!("can't process file {:?}: error {}", path, e);
                }
            }
            #[cfg(not(feature = "syntax-highlight"))]
            info!("info for {:?} loaded (no syntax highlighting)", path);
        }
        Ok(())
    }

    pub fn load_branch_for_position(&self, position: Position, path: &PathBuf) -> HashMap<usize, BranchState> {
        let mut results: HashMap<usize, BranchState> = HashMap::default();
        if self.processed_files.contains_key(path)
            && self.processed_files[path].position_branches.contains_key(&position)
        {
            info!("branches {:?}", self.processed_files[path].position_branches);

            let mut branch = self.processed_files[path].position_branches[&position].clone();
            branch.status = BranchState::Taken;
            results.insert(branch.header_line.0 as usize, branch.status);
            for op in branch.opposite {
                results.insert(
                    self.processed_files[path].branch[op.0 as usize].header_line.0 as usize,
                    BranchState::NotTaken,
                );
            }
        }
        results
    }

    pub fn final_branch_load(
        &self,
        path: &PathBuf,
        check_list: &HashMap<usize, BranchState>,
    ) -> HashMap<usize, BranchState> {
        let mut results: HashMap<usize, BranchState> = HashMap::default();
        if let Some(file_info) = self.processed_files.get(path) {
            let branches = &file_info.branch;
            for branch in branches {
                let header = branch.header_line.0 as usize;
                if check_list.contains_key(&header) || branch.status != BranchState::Unknown {
                    continue;
                }
                // Never stamp `NotTaken` onto an `if`/`else` sibling group when
                // *neither* sibling arm was observed in the walk (e.g. a Noir
                // branchless tail `if cond { a } else { b }` emitting zero
                // source steps inside either arm): stamping both headers red
                // and dimming both bodies equally is false. Only stamp
                // `NotTaken` on an unobserved sibling arm when at least one
                // sibling arm WAS observed `Taken`. Lone `if` headers (empty
                // `opposite`) are decided by `resolve_pending_branches` or the
                // per-iteration loop skip pass rather than fabricated here.
                if !branch.opposite.is_empty() && sibling_observed_taken(branches, branch, check_list) {
                    results.insert(header, BranchState::NotTaken);
                }
            }
        }
        results
    }

    /// Every branch in `path` whose body extent was located by the grammar,
    /// as `(header_line, extent, is_lone_if)` where `is_lone_if` is true when
    /// the conditional has no sibling `else` / `else if` arm.
    pub fn locatable_branches(&self, path: &PathBuf) -> Vec<(usize, BranchExtent, bool)> {
        let Some(file_info) = self.processed_files.get(path) else {
            return Vec::new();
        };
        file_info
            .branch
            .iter()
            .filter_map(|branch| {
                let extent = locatable_extent(branch)?;
                Some((branch.header_line.0 as usize, extent, branch.opposite.is_empty()))
            })
            .collect()
    }

    /// Where every arm in `path` begins and ends, keyed by its header line.
    ///
    /// The same key `load_branch_for_position` and `final_branch_load` report
    /// state under, so the renderer joins the two without a third index.
    ///
    /// A branch whose body node was never identified is SKIPPED rather than
    /// reported with a sentinel. `Branch::new` leaves both positions at
    /// `NO_POSITION` and `extract_branches` only overwrites them when it finds
    /// a `branches_body` node for the language, so a language whose node names
    /// are not configured yields no extents at all — and the renderer's answer
    /// for a line with no extent is "not dimmed", which is the correct
    /// rendering of "nothing is claimed about this line". Emitting `-1..-1`
    /// would instead be a claim, and an empty one that ranges over nothing only
    /// by accident.
    pub fn branch_extents(&self, path: &PathBuf) -> HashMap<usize, BranchExtent> {
        let mut extents: HashMap<usize, BranchExtent> = HashMap::default();
        if !self.processed_files.contains_key(path) {
            return extents;
        }
        for branch in &self.processed_files[path].branch {
            if let Some(extent) = locatable_extent(branch) {
                extents.insert(branch.header_line.0 as usize, extent);
            }
        }
        extents
    }

    /// The arm introduced by the header on `position`, if the grammar located
    /// its body.
    ///
    /// The per-step counterpart of `branch_extents`, and it applies the SAME
    /// validity rules through the same helper so the two cannot disagree about
    /// which arms exist. `branch_extents` answers "where is every arm in this
    /// file" once per window; this answers "did the walk just evaluate a
    /// condition, and if so which lines is its arm" once per step.
    ///
    /// `None` is the honest answer for a language whose body nodes are not
    /// configured, and it propagates as "no claim": the walker records no
    /// pending decision, so nothing is ever reported about that conditional.
    pub fn branch_extent_at_header(&self, position: Position, path: &PathBuf) -> Option<BranchExtent> {
        self.processed_files
            .get(path)?
            .branch
            .iter()
            .filter(|branch| branch.header_line == position)
            .find_map(locatable_extent)
    }

    pub fn get_loop_shape(&self, line: Position, path: &PathBuf) -> Option<LoopShape> {
        trace!("path {}", path.display());
        trace!(
            "get_loop_shape {} {:?}",
            line.0,
            self.processed_files.get(path)?.position_loops
        );
        if let Some(loop_shape_id) = self.processed_files.get(path)?.position_loops.get(&line) {
            return Some(self.processed_files.get(path)?.loop_shapes[loop_shape_id.0 as usize].clone());
        }
        None
    }

    #[cfg(feature = "syntax-highlight")]
    fn process_file(&mut self, tree: &Tree, path: &PathBuf) -> Result<(), Box<dyn Error>> {
        let lang = self.get_current_language(path);
        let non_variable_names = {
            let source = self.processed_files[path].source_code.as_bytes();
            collect_non_variable_names(lang, tree, source)
        };
        self.processed_files.get_mut(path).unwrap().non_variable_names = non_variable_names;
        let postorder: Vec<Node<'_>> = traverse_tree(tree, Order::Post).collect::<Vec<_>>();
        for node in postorder {
            debug!("node {:?}", node.to_sexp());
            if NODE_NAMES.contains_key(&lang) && !NODE_NAMES[&lang].else_conditions.contains(&node.kind().to_string()) {
                self.process_node(&node, path)?;
            }
        }
        let mut position_branches: HashMap<Position, Branch> = HashMap::default();
        for branch in &self.processed_files[path].branch {
            position_branches.insert(branch.code_first_line, branch.clone());
        }
        self.processed_files.get_mut(path).unwrap().position_branches = position_branches;
        // TODO process loops, branches, exprs
        Ok(())
    }

    // #[allow(dead_code)]
    // fn is_new_loop(&self, start: &Position, file_info: &FileInfo) -> bool {
    //     file_info.position_loops.contains_key(start)
    //     // && !file_info.active_loops.contains(start)
    // }

    fn is_new_loop_shape(&self, start: &Position, file_info: &FileInfo) -> bool {
        !file_info.position_loops.contains_key(start)
        // && !file_info.active_loops.contains(start)
    }

    pub fn register_loop(&mut self, start: Position, end: Position, path: &PathBuf, body_first: Option<Position>) {
        let lang = self.get_current_language(path);
        // The Ruby recorder does not step on a loop's or block's header again
        // from its body, so a Ruby loop is registered at its body's first
        // statement (`body_first`), which runs at every pass, or at the line
        // after the header when that is not known. Rust's parsed start is
        // already the loop header: the first body statement may have no
        // executable stop, so shifting there can hide the loop entirely.
        let start_with_offset = if lang == Lang::RubyDb {
            body_first.unwrap_or(Position(start.0 + 1))
        } else {
            start
        };
        info!("current lang: {lang:?}");
        if self.is_new_loop_shape(&start_with_offset, &self.processed_files[path]) {
            info!("new loop shape: {start_with_offset:?}");
            let loop_shape = LoopShape::new(
                LoopShapeId(self.processed_files[path].loop_shapes.len() as i64),
                LoopShapeId(self.loop_index),
                start_with_offset,
                end,
            );
            self.loop_index += 1;
            info!("register loop {start_with_offset:?} {end:?}");
            self.processed_files
                .get_mut(path)
                .unwrap()
                .loop_shapes
                .push(loop_shape.clone());
            self.processed_files
                .get_mut(path)
                .unwrap()
                .position_loops
                .insert(start_with_offset, loop_shape.base);
            if let Some(body_first) = body_first.filter(|_| lang != Lang::RubyDb) {
                self.processed_files
                    .get_mut(path)
                    .unwrap()
                    .loop_body_first
                    .insert(start_with_offset, body_first);
            }
        }
    }

    /// The first line of the body of the loop whose header is `header`, when
    /// the header is written over several lines (`for i in range(` / `n):`).
    /// CPython reports such a header as `10, 11, 10` before the first pass:
    /// the lines from the header to the one before the body are all the
    /// header. It is the line the grammar's `body` node starts on: for a
    /// brace language that is the line of the opening `{`, which may still
    /// hold header text (`i++) {`). `None` when that is the header's own line
    /// or the next one, and for a loop the parser did not register.
    pub fn loop_body_first(&self, header: Position, path: &PathBuf) -> Option<Position> {
        self.processed_files
            .get(path)
            .and_then(|file| file.loop_body_first.get(&header))
            .copied()
    }

    /// The lines of the header of the loop registered at `first`, as
    /// `first .. body_first` (the body's first line, or the line after the
    /// header when it is written on one line). `None` for a loop without a
    /// header the recorder steps on: a Ruby loop or block, registered at its
    /// body's first statement.
    pub fn loop_header_lines(&self, first: Position, path: &PathBuf) -> Option<std::ops::Range<i64>> {
        if self.get_current_language(path) == Lang::RubyDb {
            return None;
        }
        let body_first = self.loop_body_first(first, path).map_or(first.0 + 1, |b| b.0);
        Some(first.0..body_first)
    }

    // line: &Line
    pub fn get_first_last_fn_lines(&self, location: &Location) -> (i64, i64) {
        info!("get_first_last_fn_lines {:?}:{}", location.path, location.line);
        let (_, mut start, mut end): (String, Position, Position) =
            (String::default(), Position(NO_POSITION), Position(NO_POSITION));
        let path_buf = &PathBuf::from(&location.path);
        if self.processed_files.contains_key(path_buf) {
            let file_info = &self.processed_files[path_buf];
            let position = &Position(location.line);
            // 1. Exact match: location.line is the function definition line.
            if file_info.functions.contains_key(position) {
                (_, start, end) = file_info.functions[position][0].clone();
            } else {
                // 2. Range search: find the function whose range [start, end]
                //    contains the given line. This handles the common case where
                //    the breakpoint is inside a function body, not on the "fn" line.
                for fn_list in file_info.functions.values() {
                    for (name, fn_start, fn_end) in fn_list {
                        if fn_start.0 <= location.line && location.line <= fn_end.0 {
                            // Prefer the narrowest enclosing function (e.g. nested
                            // closures). If we already found one, keep the smaller.
                            if start.0 == NO_POSITION || (fn_end.0 - fn_start.0) < (end.0 - start.0) {
                                start = *fn_start;
                                end = *fn_end;
                                let _ = name; // suppress unused warning
                            }
                        }
                    }
                }
            }
        }
        info!("  result {} {}", start.0, end.0);
        (start.0, end.0)
    }

    pub fn find_function_location(&self, location: &Location, line: &Line) -> Location {
        let mut updated_location = location.clone();
        let path_buf = &PathBuf::from(&location.path);
        if self.processed_files.contains_key(path_buf) {
            let file_info = &self.processed_files[path_buf];
            let position = &Position(line.0);
            // 1. Exact match: the line is the function definition line.
            if file_info.functions.contains_key(position) {
                let (name, start, end) = &file_info.functions[position][0];
                updated_location.function_name = name.to_string();
                updated_location.high_level_function_name = name.to_string();
                updated_location.function_first = start.0;
                updated_location.high_level_line = start.0;
                updated_location.function_last = end.0;
            } else {
                // 2. Range search: find the enclosing function for this line.
                let mut best: Option<(&str, Position, Position)> = None;
                for fn_list in file_info.functions.values() {
                    for (name, fn_start, fn_end) in fn_list {
                        if fn_start.0 <= line.0
                            && line.0 <= fn_end.0
                            && (best.is_none() || (fn_end.0 - fn_start.0) < (best.unwrap().2.0 - best.unwrap().1.0))
                        {
                            best = Some((name, *fn_start, *fn_end));
                        }
                    }
                }
                if let Some((name, start, end)) = best {
                    updated_location.function_name = name.to_string();
                    updated_location.high_level_function_name = name.to_string();
                    updated_location.function_first = start.0;
                    updated_location.high_level_line = start.0;
                    updated_location.function_last = end.0;
                }
            }
            if updated_location.function_name.is_empty() {
                let lang = self.get_current_language(path_buf);
                if lang == Lang::Javascript || lang == Lang::PythonDb || lang == Lang::RubyDb || lang == Lang::Php {
                    updated_location.function_name = "<module>".to_string();
                    updated_location.high_level_function_name = "<module>".to_string();
                    updated_location.function_first = 1;
                    updated_location.high_level_line = 1;
                    updated_location.function_last = if file_info.file_lines.len() > 1 {
                        (file_info.file_lines.len() - 1) as i64
                    } else {
                        1
                    };
                }
            }
        }
        let access = self.source_access.get();
        updated_location.missing_path = if access.host_reads_allowed() {
            // For an imported recording, whether it carries the copy (read as
            // every copy is); otherwise whether the recorded path is there.
            if self.trace.imported {
                !access.has_recording_copy(path_buf)
            } else {
                !source_is_reachable(path_buf)
            }
        } else {
            // Whether the RECORDING carries the file: the host is not asked,
            // so a location does not report whether a listed host file exists.
            !access.has_recording_copy(path_buf)
        };
        updated_location
    }

    /// The expressions a flow shows for `line`, or `None` when the flow
    /// should show the recorded frame's locals instead.
    ///
    /// `None` sends the flow walker to its fallback
    /// (`CallFlowPreloader::log_expressions`), which loads EVERY local of the
    /// frame with no depth limit. That fallback exists for grammars whose
    /// extractor yields no names. For a language in
    /// [`LINE_NAMES_ARE_AUTHORITATIVE`] an analysed file's list is
    /// authoritative even when it is empty — see that constant for why each
    /// language is there.
    pub fn get_expr_list(&self, line: Position, location: &Location) -> Option<Vec<String>> {
        let path = PathBuf::from(&location.path);
        let file = self.processed_files.get(&path)?;
        match file.variables.get(&line) {
            Some(names) => Some(names.clone()),
            None if LINE_NAMES_ARE_AUTHORITATIVE.contains(&self.get_current_language(&path)) => Some(vec![]),
            None => None,
        }
    }
    // pub fn load_loops(&mut self, )

    pub fn get_comment_positions(&self, path: &PathBuf) -> Vec<Position> {
        self.processed_files
            .get(path)
            .unwrap_or(&FileInfo::new(""))
            .comment_lines
            .clone()
    }
}

// ---------------------------------------------------------------------------
// `SourceOrigin` — spec §6.1 source-file provenance for the Value Origin
// Tracking algorithm. Threaded through every origin hop so the
// continuation-token integrity check (spec §5.3.1) can distinguish a
// bundled copy (immune to disk edits) from a filesystem copy (subject to
// the spec §5.3.1 digest verification on resume).
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceOrigin {
    /// The line came from the trace's `meta_dat/sources/<path>` bundle.
    BundledMetaData,
    /// The line came from the on-disk file at `path`.
    Filesystem,
    /// The line could not be resolved through either route.
    Unavailable,
}

/// Public so the browser acceptance test can assert the WRITE and the READ
/// land on the same key. The native extraction and the VFS extraction both
/// derive their destination from this function; a test that spelled the
/// destination itself would keep passing if the two sides drifted.
///
/// # This function DOES NOT enforce containment, and no caller may use it alone
///
/// It is the raw mapping and nothing more. `source_path` is RECORDED data — it
/// comes out of a trace container this process did not write — so it may carry
/// `..` components, and `root.join("../../etc/passwd")` is a path that both
/// `is_file()` and `read_to_string` happily resolve OUTSIDE `root`. Every
/// production caller therefore goes through
/// [`contained_bundled_source_path`], which applies exactly this mapping and
/// then refuses an answer that left the bundle. This function stays public and
/// unguarded only so a test can name the raw key; see
/// [`is_within_bundle_root`] for what "left the bundle" means.
pub fn bundled_source_path(root: &Path, source_path: &Path, generation: i64) -> PathBuf {
    // Godot records GDScript source under its virtual-filesystem scheme
    // (`res://script.gd`, `user://...`). That is neither a real
    // filesystem path nor portable (a `res:` path component is invalid
    // on Windows), so strip a leading `<scheme>://` before mapping the
    // path under the bundled-sources root. `res://gf_values.gd` then
    // resolves to `<root>/gf_values.gd`.
    let source_str = source_path.to_string_lossy();
    let source_path: &Path = if let Some(rel) = strip_godot_scheme(&source_str) {
        Path::new(rel)
    } else {
        source_path
    };
    // Strip the leading "/" so absolute paths can sit under root/.
    let rel = source_path.strip_prefix("/").unwrap_or(source_path);

    // GDH-M7 / design §7.1(3) — THE VERSION IS PART OF THE KEY.
    //
    // This function used to be `root.join(rel)` with no version term, and
    // `Handler::load_bundled_sources` writes EVERY raw source view through it.
    // A GDScript hot reload records two raw views for one `res://` string, so
    // the second `fs::write` landed on the first's destination and silently
    // replaced it: a container that carried both versions correctly still
    // rendered ONE of them for every step in the session.
    //
    // Generation 0 keeps the historical destination EXACTLY, byte for byte in
    // the path. That is deliberate and it is what makes this change invisible
    // to every trace that has one version per path — which is every trace this
    // repo has ever recorded outside this campaign. Only a second and later
    // version moves, and it moves into a sibling directory rather than gaining
    // a suffix, so the file keeps its extension and every extension-driven
    // consumer (syntax highlighting, the classifier's `classifier_lang_for_
    // path`) still sees `.gd`.
    if generation <= 0 {
        root.join(rel)
    } else {
        root.join(format!("__ctgen{generation}")).join(rel)
    }
}

/// Whether `candidate` — a path produced by mapping a RECORDED path under
/// `root` — is genuinely inside `root`.
///
/// # Why a recorded path needs this at all
///
/// A recorded path is untrusted input. It is whatever string the recorder
/// interned into a container this process did not write, and containers are
/// downloaded, copied and shared. `root.join(rel)` is a *textual* operation,
/// but every consumer of its result is not: `Path::is_file` stats the path and
/// `fs::read_to_string` opens it, and both resolve `..` through the OS. So
/// `<root>/../../secret.txt` is a path that looks rooted, stats as a real file,
/// and reads bytes the bundle never contained — which the DAP `source` arm then
/// certifies as `sourceOrigin: "payload"`, i.e. "this is the recording's own
/// copy". That is the exact over-certification CTUI-4's provenance contract
/// exists to make impossible, arrived at from the other direction.
///
/// # Two checks, because one is not enough
///
/// 1. **Lexical.** Everything below `root` must be an ordinary named
///    component: no `..`, no `.`, no root or drive prefix re-anchoring the
///    join. This is the check that must happen BEFORE anything stats the path,
///    because a stat is already a resolution.
/// 2. **Physical.** `..` is not the only way out of a directory — a symlink
///    inside the bundle pointing anywhere on the host is the same escape with a
///    different mechanism, and a bundle is unpacked from a container this
///    process did not write. **A symlink that leaves the bundle is therefore in
///    scope and is refused**: both sides are canonicalised (which resolves
///    symlinks) and the candidate must still be under the root. Both sides,
///    because a trace folder is very often reached THROUGH a symlink
///    (`/tmp` → `/private/tmp` on macOS), and canonicalising only the candidate
///    would refuse every legitimate answer there.
///
/// # When canonicalisation is impossible, and what the lexical check is worth
/// # on its own
///
/// Either `canonicalize` failing drops this to the lexical check alone. THREE
/// situations reach that fallback and they are not equally strong, so they are
/// named separately rather than waved at as one:
///
/// 1. **`wasm32-unknown-unknown`**, where the whole `fs` module is
///    `Unsupported` (measured: a `cdylib` for that target answers `0` to both
///    `is_file()` and `exists()`), and **a virtual VFS root** that is a key
///    prefix rather than a directory. Not a hole: there is no filesystem to
///    escape into and no symlink can exist.
/// 2. **A READ.** Every reader uses the result behind an `is_file()`, so the
///    candidate exists, so both canonicalisations succeed and the physical
///    check genuinely runs. This is the case the symlink stance above is about.
/// 3. **A WRITE**, where the destination does not exist *yet* — `create_dir_all`
///    is about to make it — so `canonicalize(candidate)` fails and only the
///    lexical check applies. That is sound against the threat this function
///    exists for, a hostile RECORDED PATH: the lexical check refuses every
///    `..`, and the extractors create directories and regular files but never
///    symlinks, so a container cannot arrange for one to be in the root's way.
///    It is NOT a defence against a *different* attacker who can plant a
///    symlink inside the extraction root — with one already there,
///    `contained_bundled_source_path` answers `Some` for a not-yet-existing
///    destination behind it. That is a property of where the root lives
///    (`$TMPDIR/codetracer-bundled-sources/<hash>`, a predictable path in a
///    shared directory) and predates this check; it is not something a
///    containment test on the recorded path can close.
pub fn is_within_bundle_root(root: &Path, candidate: &Path) -> bool {
    // `strip_prefix` rather than a `..`-scan over the whole candidate: `root`
    // ITSELF may legitimately contain `..` (a trace folder named on the command
    // line as `../traces/x`), and scanning the joined path would then refuse
    // every source in a perfectly ordinary session.
    let Ok(relative) = candidate.strip_prefix(root) else {
        return false;
    };
    if !relative.components().all(|c| matches!(c, Component::Normal(_))) {
        return false;
    }
    match (fs::canonicalize(root), fs::canonicalize(candidate)) {
        (Ok(real_root), Ok(real_candidate)) => real_candidate.starts_with(real_root),
        _ => true,
    }
}

/// [`bundled_source_path`]'s mapping, or `None` when applying it to this
/// recorded path would leave `root`.
///
/// The guarded form every production caller uses — reader and writer alike. A
/// writer that skipped the guard would place container-controlled bytes outside
/// the extraction root; a reader that skipped it would serve bytes from outside
/// the bundle under the bundle's provenance.
///
/// `generation` is passed straight through to [`bundled_source_path`], so the
/// guard is applied to the VERSIONED destination that will actually be written
/// or read — not to a generation-0 stand-in for it. Callers with no version
/// information pass `0`, which is the historical destination exactly.
pub fn contained_bundled_source_path(root: &Path, source_path: &Path, generation: i64) -> Option<PathBuf> {
    let candidate = bundled_source_path(root, source_path, generation);
    if is_within_bundle_root(root, &candidate) {
        Some(candidate)
    } else {
        None
    }
}

/// The components of a recorded path, as the suffix walk maps them under a
/// bundle root: split on BOTH separators, with empty and `.` components
/// dropped.
///
/// Both separators, because a recording made on Windows and replayed on Linux
/// still names its files with backslashes and `Path::components` would treat
/// the whole thing as one component there. `.` is dropped rather than pushed so
/// `a/./b` and `a/b` name the same bundle entry.
///
/// `..` is deliberately NOT dropped here. Dropping it would silently rewrite
/// `a/../b` into `a/b`, which is a different file; the callers fold each `..`
/// into the component before it first ([`resolve_dot_segments`]) and skip any
/// suffix that still contains one — a path climbing out of its root, refused
/// rather than reinterpreted.
pub(crate) fn bundle_path_components(recorded: &str) -> Vec<&str> {
    recorded
        .split(['/', '\\'])
        .filter(|component| !component.is_empty() && *component != ".")
        .collect()
}

/// `path` with its `.` components dropped and each `..` folded into the
/// component before it — the file the path NAMES, spelled the way a
/// recording's bundle spells it.
///
/// A recorder reports a location with the path the program used: a Python
/// program that put `app/../shared` on `sys.path` is reported at
/// `…/app/../shared/helpers.py`, while the recording bundles the file under
/// its normalised path `…/shared/helpers.py`. Matched as given, the stop's own
/// file was never found.
///
/// Lexical, not physical — nothing on this machine is consulted; the bundle is
/// the only filesystem the answer is looked up in. Kept as given: the root (a
/// leading separator, a `C:` drive with its separator, or a Godot `res://` /
/// `user://` scheme); a `..` with nothing before it to fold into (a path
/// climbing out of its root, which the lookup refuses); and, byte for byte, a
/// path with no `.` or `..` component.
///
/// `src/frontend/viewmodel/sdk/source_provider.nim`'s `resolveDotSegments` is
/// the same function: the two read sides must map one recorded path onto one
/// candidate list.
pub fn resolve_dot_segments(path: &str) -> String {
    let mut prefix = "";
    let mut rest = path;
    for scheme in ["res://", "user://"] {
        if let Some(stripped) = rest.strip_prefix(scheme) {
            prefix = scheme;
            rest = stripped;
            break;
        }
    }
    if prefix.is_empty() {
        let bytes = rest.as_bytes();
        if bytes.len() >= 3 && bytes[1] == b':' && (bytes[2] == b'/' || bytes[2] == b'\\') {
            prefix = &path[..3];
            rest = &rest[3..];
        } else if !bytes.is_empty() && (bytes[0] == b'/' || bytes[0] == b'\\') {
            prefix = &path[..1];
            rest = &rest[1..];
        }
    }
    let mut parts: Vec<&str> = Vec::new();
    let mut changed = false;
    for component in rest.split(['/', '\\']) {
        match component {
            "." => changed = true,
            ".." => {
                changed = true;
                if parts.last().is_some_and(|last| *last != "..") {
                    parts.pop();
                } else {
                    parts.push("..");
                }
            }
            "" => {}
            other => parts.push(other),
        }
    }
    if !changed {
        return path.to_string();
    }
    // Rejoined with the separator the path itself uses first, so a Windows
    // recording keeps its backslashes.
    let sep = rest.chars().find(|c| *c == '/' || *c == '\\').unwrap_or('/');
    let mut out = String::from(prefix);
    out.push_str(&parts.join(&sep.to_string()));
    out
}

/// The file under `root` that holds `source_path`'s bundled bytes, or `None`
/// when the bundle has none.
///
/// # Why this is a search and not one `join`
///
/// [`bundled_source_path`] is the WRITER's mapping and it is exact, but it is
/// only one of the two payload layouts this workspace actually produces —
/// measured on the two CTUI-4 fixtures, not assumed:
///
/// * a `ct`-imported CTFS container (the Python recorder's `calc` fixture)
///   writes `files/<absolute path with its root stripped>`, e.g.
///   `files/home/…/test-programs/calc/main.py`. That is exactly
///   [`bundled_source_path`]'s answer;
/// * the Noir recorder's container (`noir_space_ship`) writes PROJECT-RELATIVE
///   paths — `files/src/main.nr` — while the location the engine reports for
///   the same file is absolute (`/home/…/test-programs/noir_space_ship/src/main.nr`).
///
/// So the writer's mapping is tried first, exactly, and only a miss walks the
/// recorded path's suffixes from LONGEST to shortest. Longest first is what
/// makes the answer deterministic when a bundle holds two files with the same
/// basename at different depths: the deeper agreement wins, and a
/// one-component match is reached only when nothing longer exists.
///
/// # The bundle root is a containment boundary at EVERY step
///
/// Both steps go through [`is_within_bundle_root`], and the suffix walk
/// additionally skips any suffix that still contains `..`. Guarding only the
/// walk is what the first version of this function did, and it left the exact
/// step — the one that is tried FIRST — resolving `<root>/../../secret.txt`
/// through the OS and returning it, which `Handler::source` then served
/// labelled `sourceOrigin: "payload"` even to a client that had refused the
/// working tree. See [`is_within_bundle_root`] for why the check is two checks,
/// and for the symlink stance.
///
/// # How this relates to the Nim read side, precisely
///
/// `src/frontend/viewmodel/sdk/source_provider.nim`'s `resolvePayload` performs
/// the SAME suffix walk: same component split (both separators, `.` and empty
/// dropped), same longest-first order, same `..` skip, same Godot-scheme strip,
/// same containment check. That equality is load-bearing — a client that can
/// reach both a trace folder and the engine compares their answers.
///
/// The EXACT step is deliberately not identical, and cannot be: each side
/// applies its OWN writer's mapping, and the two writers differ.
///
/// * here it is [`bundled_source_path`] — strip a leading `/`, strip a Godot
///   `res://` / `user://` scheme;
/// * there it is `ctfs_sources.safePayloadPath` — strip a leading `/` or a
///   `C:\` drive prefix, and no scheme handling, because the `ct` importer that
///   writes `files/` does not strip one either.
///
/// Both exact steps are skipped outright for a recorded path carrying a `..`
/// component, so the two sides answer such a path identically: from the walk,
/// or not at all.
///
/// # `..` and `.` are resolved first, on both sides
///
/// Both steps work on [`resolve_dot_segments`]'s answer, so
/// `…/app/../shared/helpers.py` finds the bundle's `…/shared/helpers.py`. Only
/// a `..` left after that — one climbing out of the root — keeps the refusal.
pub fn resolve_bundled_source(root: &Path, source_path: &Path) -> Option<PathBuf> {
    let resolved = resolve_dot_segments(&source_path.to_string_lossy());
    let source_path = Path::new(&resolved);
    let source_str = source_path.to_string_lossy();
    // Strip the Godot scheme here too, so the walk sees the same components
    // `bundled_source_path` would have mapped.
    let relative: &str = strip_godot_scheme(&source_str).unwrap_or(&source_str);
    let components: Vec<&str> = bundle_path_components(relative);

    // Step 1 — the writer's exact mapping. `contained_bundled_source_path`
    // returns `None` for anything that would leave the root, so a `..` path
    // falls through to the walk below rather than being resolved by the OS.
    //
    // Generation 0: this resolver answers a DAP `source` request, which names a
    // file by path and carries no version ordinal, so there is no version to
    // key on. 0 is the historical destination byte for byte, so this is the
    // same answer this step has always given; a later version of a hot-reloaded
    // file is reached through the suffix walk below, not through this step.
    if let Some(exact) = contained_bundled_source_path(root, source_path, 0)
        && exact.is_file()
    {
        return Some(exact);
    }

    // Step 2 — the suffix walk, longest first.
    for start in 0..components.len() {
        let suffix = &components[start..];
        if suffix.contains(&"..") {
            continue;
        }
        let mut candidate = root.to_path_buf();
        for component in suffix {
            candidate.push(component);
        }
        if is_within_bundle_root(root, &candidate) && candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// Strip a leading Godot virtual-filesystem scheme (`res://`, `user://`)
/// from a source path, returning the project-relative remainder. Returns
/// `None` when the path carries no such scheme.
pub(crate) fn strip_godot_scheme(path: &str) -> Option<&str> {
    for scheme in ["res://", "user://"] {
        if let Some(rest) = path.strip_prefix(scheme) {
            return Some(rest);
        }
    }
    None
}

fn nth_line(text: &str, row: usize) -> String {
    text.split('\n').nth(row).unwrap_or("").to_string()
}

//     iteration: Iteration
// base_iteration: Iteration
// step_counts: List[StepCount]
// rr_ticks_for_iterations: List[RRTicks]

#[cfg(all(test, feature = "syntax-highlight"))]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod tests {
    use super::*;
    use std::fs;

    /// CTUI-4 — the bundle root is a containment boundary at EVERY step, and a
    /// recorded path cannot reach past it.
    ///
    /// # What this pins that the handler-level test cannot
    ///
    /// `dap_handler`'s `source_refuses_a_recorded_path_that_escapes_a_bundle_root`
    /// asserts the observable behaviour of the DAP arm. This asserts the
    /// resolver itself, which has THREE readers (`Handler::source`'s two bundle
    /// roots and `ExprLoader::get_source_line_v2`'s §6.1 bundled probe), and it
    /// covers the escape mechanisms individually so a future change that fixes
    /// one and not the others is caught here rather than in whichever arm
    /// happens to be tested.
    ///
    /// # The symlink arm, and why a symlink out of the bundle is in scope
    ///
    /// `..` is not the only way out of a directory. A payload is unpacked from
    /// a container this process did not write, so a symlink inside it pointing
    /// anywhere on the host is the same escape by another mechanism — and it
    /// costs nothing to close, because `is_within_bundle_root` already has to
    /// canonicalise. The decision is therefore: **a symlink that leaves the
    /// bundle is refused**, and this arm is what says so.
    #[test]
    fn resolve_bundled_source_refuses_paths_that_leave_the_root() -> Result<(), Box<dyn std::error::Error>> {
        let base = std::env::temp_dir().join(format!("ctui4-containment-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let root = base.join("bundle");
        fs::create_dir_all(root.join("src"))?;
        fs::write(base.join("secret.txt"), "OUTSIDE THE BUNDLE\n")?;
        fs::write(root.join("src").join("main.nr"), "PAYLOAD\n")?;

        // The control comes FIRST: an ordinary recorded path still resolves
        // through the project-relative suffix walk. Every refusal below is only
        // meaningful against a resolver that still resolves.
        assert_eq!(
            resolve_bundled_source(&root, Path::new("/home/x/proj/src/main.nr")),
            Some(root.join("src").join("main.nr"))
        );

        // 1. A leading `..` — the exact step, which is tried FIRST and which
        //    was the unguarded one. The assertion on `bundled_source_path` is
        //    the proof that the escape is genuinely reachable: without it a
        //    `None` below would be indistinguishable from "there was nothing
        //    there anyway".
        assert!(
            bundled_source_path(&root, Path::new("/../secret.txt"), 0).is_file(),
            "the escape must really reach the file, or the refusal proves nothing"
        );
        assert_eq!(resolve_bundled_source(&root, Path::new("/../secret.txt")), None);

        // 2. `..` reached through the Godot scheme, which is stripped before the
        //    mapping and could otherwise smuggle one past a check placed on the
        //    raw string.
        assert!(bundled_source_path(&root, Path::new("res://../secret.txt"), 0).is_file());
        assert_eq!(resolve_bundled_source(&root, Path::new("res://../secret.txt")), None);

        // 3. `..` in the middle rather than at the front, so the refusal is not
        //    a prefix test.
        assert!(bundled_source_path(&root, Path::new("/src/../../secret.txt"), 0).is_file());
        assert_eq!(resolve_bundled_source(&root, Path::new("/src/../../secret.txt")), None);

        // 4. A `.` component is filtered, not refused: `a/./b` and `a/b` name
        //    the same bundled entry, and the Nim reader's `pathComponents`
        //    drops it identically.
        assert_eq!(
            resolve_bundled_source(&root, Path::new("/home/x/proj/./src/main.nr")),
            Some(root.join("src").join("main.nr"))
        );

        // 5. A symlink out of the bundle. Refused — see this test's header.
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&base, root.join("escape"))?;
            assert!(
                root.join("escape").join("secret.txt").is_file(),
                "the symlink must really lead out of the bundle, or the refusal proves nothing"
            );
            assert_eq!(resolve_bundled_source(&root, Path::new("/escape/secret.txt")), None);
            // …and a symlink that stays INSIDE the bundle is still served: the
            // check is about where the target lands, not about symlinks.
            std::os::unix::fs::symlink(root.join("src"), root.join("inside"))?;
            assert_eq!(
                resolve_bundled_source(&root, Path::new("/inside/main.nr")),
                Some(root.join("inside").join("main.nr"))
            );
        }

        // The control again, after every refusal, so a containment check that
        // had simply started refusing everything cannot leave this test green.
        assert_eq!(
            resolve_bundled_source(&root, Path::new("/home/x/proj/src/main.nr")),
            Some(root.join("src").join("main.nr"))
        );

        let _ = fs::remove_dir_all(&base);
        Ok(())
    }

    /// A recorded path that names a bundled file through `..` reads THAT
    /// file — and never a different one.
    ///
    /// `multi_root`'s runner puts `app/../shared` on `sys.path`, so the Python
    /// recorder reports `…/multi_root/app/../shared/helpers.py` while the
    /// bundle holds `…/multi_root/shared/helpers.py` (and, beside it,
    /// `…/shared/pkg/extra.py`). Before the path was resolved, the exact step
    /// was skipped for any `..` path and the walk only reached `shared/…`
    /// suffixes, which a full-path bundle does not hold, so the stop's own file
    /// was never found.
    #[test]
    fn resolve_bundled_source_resolves_a_parent_component_to_the_same_file() -> Result<(), Box<dyn std::error::Error>> {
        let base = std::env::temp_dir().join(format!("dotdot-bundle-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        let root = base.join("files");
        let shared = root.join("home/x/multi_root/shared");
        fs::create_dir_all(shared.join("pkg"))?;
        fs::create_dir_all(root.join("home/x/multi_root/app"))?;
        fs::write(shared.join("helpers.py"), "def add(left, right):\n")?;
        fs::write(shared.join("pkg").join("extra.py"), "def scale(value, factor):\n")?;
        fs::write(root.join("home/x/multi_root/app/main.py"), "import helpers\n")?;

        assert_eq!(
            resolve_bundled_source(&root, Path::new("/home/x/multi_root/app/../shared/helpers.py")),
            Some(root.join("home/x/multi_root/shared/helpers.py"))
        );
        assert_eq!(
            resolve_bundled_source(&root, Path::new("/home/x/multi_root/app/../shared/pkg/extra.py")),
            Some(root.join("home/x/multi_root/shared/pkg/extra.py"))
        );
        // `.` and `..` together, and a `..` that folds two levels.
        assert_eq!(
            resolve_bundled_source(&root, Path::new("/home/x/multi_root/app/./x/../../shared/helpers.py")),
            Some(root.join("home/x/multi_root/shared/helpers.py"))
        );
        // A name the bundle does not hold is not found — not answered with a
        // sibling file.
        assert_eq!(
            resolve_bundled_source(&root, Path::new("/home/x/multi_root/app/../shared/missing.py")),
            None
        );

        // The function itself: the root and the separator are kept, a `..`
        // with nothing before it is kept, and a plain path is returned as is.
        assert_eq!(resolve_dot_segments("/a/b/../c/./d.py"), "/a/c/d.py");
        assert_eq!(resolve_dot_segments("C:\\a\\b\\..\\c.py"), "C:\\a\\c.py");
        assert_eq!(resolve_dot_segments("res://scenes/../main.gd"), "res://main.gd");
        assert_eq!(resolve_dot_segments("/../x.py"), "/../x.py");
        assert_eq!(resolve_dot_segments("/a/../../x.py"), "/../x.py");
        assert_eq!(resolve_dot_segments("/a//b.py"), "/a//b.py");

        // The table the Nim read side's test reads too
        // (`test_source_provider_revisions.nim`), so the two implementations
        // answer every vector identically.
        let vectors = include_str!("../tests/data/resolve_dot_segments_vectors.tsv");
        let mut checked = 0;
        for line in vectors.lines() {
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let (input, expected) = line.split_once('\t').ok_or("a vector without a tab")?;
            let unescape = |s: &str| if s == "<empty>" { String::new() } else { s.to_string() };
            assert_eq!(
                resolve_dot_segments(&unescape(input)),
                unescape(expected),
                "vector {input:?}"
            );
            checked += 1;
        }
        assert!(checked >= 25, "only {checked} vectors read");

        let _ = fs::remove_dir_all(&base);
        Ok(())
    }

    #[test]
    fn rust_loop_shapes_start_on_their_source_headers() -> Result<(), Box<dyn std::error::Error>> {
        let file = tempfile::Builder::new().suffix(".rs").tempfile()?;
        fs::write(
            file.path(),
            r#"fn main() {
    for k in 0..5 {
        let local = k;
        println!("{k}");
    }
    while false {
        break;
    }
    loop {
        break;
    }
}
"#,
        )?;
        let path = file.path().to_path_buf();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path)?;
        assert_eq!(loader.processed_files[&path].loop_shapes.len(), 4);
        for (first, last) in [(2, 5), (6, 8), (9, 11)] {
            let shape = loader
                .get_loop_shape(Position(first), &path)
                .unwrap_or_else(|| panic!("Rust loop at source header {first} was not registered"));
            assert_eq!(shape.first, Position(first));
            assert_eq!(shape.last, Position(last));
        }
        Ok(())
    }

    #[test]
    fn detects_ruby_each_loop() -> Result<(), Box<dyn std::error::Error>> {
        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("each_loop_test.rb");
        fs::write(&file_path, "arr = [1]\narr.each do |x|\n  puts x\nend\n")?;

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path)?;

        let info = &loader.processed_files[&file_path];
        assert_eq!(info.loop_shapes.len(), 2);
        let shape = &info.loop_shapes[1];
        assert_eq!(shape.first, Position(3));
        assert_eq!(shape.last, Position(4));

        fs::remove_file(&file_path)?;
        Ok(())
    }

    #[test]
    fn test_js_flow_main_function() -> Result<(), Box<dyn std::error::Error>> {
        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("main_func_test.js");
        fs::write(&file_path, "const x = 10;\nconsole.log(x);")?;

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path)?;

        let loc = Location {
            path: file_path.to_string_lossy().to_string(),
            line: 1,
            ..Location::default()
        };

        let resolved = loader.find_function_location(&loc, &Line(1));
        assert_eq!(resolved.function_name, "<module>");
        assert_eq!(resolved.function_first, 1);
        assert_eq!(resolved.function_last, 2);

        fs::remove_file(&file_path)?;
        Ok(())
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod nim_tests {
    use super::*;

    /// Test that Nim function calls are correctly filtered out of the variable list
    /// while actual variables are preserved.
    #[test]
    fn test_nim_excludes_function_calls_from_variables() {
        use std::fs;

        // Nim code with function calls that should NOT be extracted as variables
        let code = r#"
when isMainModule:
  run()
  let x = 10
  exampleFlow1()
  echo x
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("nim_func_test.nim");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];

        // Collect all extracted variables
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();

        // Function calls should NOT be in the variables list
        assert!(!all_vars.contains(&"run".to_string()), "run() should not be a variable");
        assert!(
            !all_vars.contains(&"exampleFlow1".to_string()),
            "exampleFlow1() should not be a variable"
        );
        assert!(!all_vars.contains(&"echo".to_string()), "echo should not be a variable");

        // But x should be in the variables list
        assert!(all_vars.contains(&"x".to_string()), "x should be a variable");

        fs::remove_file(&file_path).unwrap();
    }

    /// Test that variables inside Nim procs are correctly extracted
    #[test]
    fn test_nim_variables_inside_proc() {
        use std::fs;

        let code = r#"proc main() =
  let intValue = 42
  let stringValue = "hello"
  let doubled = intValue * 2
  echo intValue
  echo doubled

main()
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("nim_proc_vars.nim");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];

        // Print all extracted variables by line
        println!("Variables by line:");
        for (pos, vars) in &info.variables {
            println!("  Line {}: {:?}", pos.0, vars);
        }

        // Line 5 (echo intValue) should have intValue as a variable
        let line5_vars = info.variables.get(&Position(5));
        println!("Line 5 (echo intValue): {:?}", line5_vars);
        assert!(
            line5_vars.is_some() && line5_vars.unwrap().contains(&"intValue".to_string()),
            "intValue should be extracted from echo line"
        );

        // Line 2 (let intValue = 42) should have intValue
        let line2_vars = info.variables.get(&Position(2));
        println!("Line 2 (let intValue): {:?}", line2_vars);
        assert!(
            line2_vars.is_some() && line2_vars.unwrap().contains(&"intValue".to_string()),
            "intValue should be extracted from let line"
        );

        fs::remove_file(&file_path).unwrap();
    }

    /// Test that Nim proc definitions are correctly identified
    #[test]
    fn test_nim_proc_function_registration() {
        use std::fs;
        use tree_sitter::Parser;

        let code = r#"proc main() =
  let x = 42
  echo x

main()
"#;

        // First, let's see what tree-sitter-nim produces
        let mut parser = Parser::new();
        parser.set_language(&tree_sitter_nim::LANGUAGE.into()).unwrap();
        let tree = parser.parse(code, None).unwrap();

        fn print_tree(node: tree_sitter::Node, depth: usize) {
            let indent = "  ".repeat(depth);
            let start = node.start_position();
            let end = node.end_position();
            println!("{}{}: lines {}-{}", indent, node.kind(), start.row + 1, end.row + 1);

            let mut cursor = node.walk();
            if cursor.goto_first_child() {
                loop {
                    print_tree(cursor.node(), depth + 1);
                    if !cursor.goto_next_sibling() {
                        break;
                    }
                }
            }
        }

        println!("\n=== Nim AST ===");
        print_tree(tree.root_node(), 0);

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("nim_proc_test.nim");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];

        // Print debug info about functions
        println!("\nFunctions registered:");
        for (pos, funcs) in &info.functions {
            for (name, start, end) in funcs {
                println!("  Line {}: {} (lines {}-{})", pos.0, name, start.0, end.0);
            }
        }

        // Lines 1-4 should be registered as part of the main() function
        assert!(
            info.functions.contains_key(&Position(1)),
            "Line 1 (proc main) should be registered"
        );
        assert!(
            info.functions.contains_key(&Position(2)),
            "Line 2 (let x) should be registered as part of main"
        );
        assert!(
            info.functions.contains_key(&Position(3)),
            "Line 3 (echo x) should be registered as part of main"
        );

        fs::remove_file(&file_path).unwrap();
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod go_tests {
    use super::*;

    /// Test that Go variable extraction works correctly
    #[test]
    fn test_go_basic_variable_extraction() {
        use std::fs;

        // Simple Go code similar to the test program
        let code = r#"package main

import "fmt"

func calculateSum(a, b int) int {
	sum := a + b
	doubled := sum * 2
	fmt.Println("Sum:", sum)
	return doubled
}

func main() {
	x := 10
	y := 32
	result := calculateSum(x, y)
	fmt.Println("Result:", result)
}
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("go_var_test.go");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];

        // Print all extracted variables by line for debugging
        println!("\n=== Go Variables by line ===");
        for (pos, vars) in &info.variables {
            println!("  Line {}: {:?}", pos.0, vars);
        }

        // Collect all extracted variables
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();
        println!("\nAll variables: {:?}", all_vars);

        // Function calls should NOT be in the variables list
        assert!(
            !all_vars.contains(&"Println".to_string()),
            "Println should not be a variable"
        );
        assert!(
            !all_vars.contains(&"fmt".to_string()),
            "fmt should not be a variable (when used as call)"
        );
        assert!(
            !all_vars.contains(&"calculateSum".to_string()),
            "calculateSum should not be a variable"
        );

        // But actual variables SHOULD be in the list
        assert!(
            all_vars.contains(&"sum".to_string()),
            "sum should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"doubled".to_string()),
            "doubled should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"a".to_string()),
            "a should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"b".to_string()),
            "b should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"y".to_string()),
            "y should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"result".to_string()),
            "result should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod python_tests {
    use super::*;

    /// Test that Python function calls are correctly filtered out of the variable list
    /// while actual variables are preserved.
    #[test]
    fn test_python_excludes_function_calls_from_variables() {
        use std::fs;

        // Python code with function calls that should NOT be extracted as variables
        let code = r#"def calculate_sum(a, b):
    sum_val = a + b
    doubled = sum_val * 2
    final_result = doubled + 10
    print("Sum:", sum_val)
    return final_result

x = 10
y = 32
result = calculate_sum(x, y)
print("Result:", result)
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("python_func_test.py");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];

        // Print all extracted variables by line for debugging
        println!("\n=== Python Variables by line ===");
        for (pos, vars) in &info.variables {
            println!("  Line {}: {:?}", pos.0, vars);
        }

        // Collect all extracted variables
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();
        println!("\nAll variables: {:?}", all_vars);

        // Function calls should NOT be in the variables list
        assert!(
            !all_vars.contains(&"print".to_string()),
            "print() should not be a variable"
        );
        assert!(
            !all_vars.contains(&"calculate_sum".to_string()),
            "calculate_sum() should not be a variable"
        );

        // But actual variables SHOULD be in the list
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"sum_val".to_string()),
            "sum_val should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"doubled".to_string()),
            "doubled should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"result".to_string()),
            "result should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }

    /// Test that Python import identifiers are filtered out
    #[test]
    fn test_python_excludes_imports() {
        use std::fs;

        let code = r#"import os
from sys import argv
x = 10
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("python_import_test.py");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();

        assert!(
            !all_vars.contains(&"os".to_string()),
            "os should not be a variable (import)"
        );
        assert!(
            !all_vars.contains(&"sys".to_string()),
            "sys should not be a variable (import)"
        );
        assert!(
            !all_vars.contains(&"argv".to_string()),
            "argv should not be a variable (import)"
        );
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }

    /// Test that Python class definition names are filtered out
    #[test]
    fn test_python_excludes_class_names() {
        use std::fs;

        let code = r#"class MyClass:
    x = 10
y = 20
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("python_class_test.py");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();

        assert!(
            !all_vars.contains(&"MyClass".to_string()),
            "MyClass should not be a variable (class definition)"
        );
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"y".to_string()),
            "y should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod ruby_tests {
    use super::*;

    /// Test that Ruby method calls are correctly filtered out of the variable list
    /// while actual variables are preserved.
    #[test]
    fn test_ruby_excludes_method_calls_from_variables() {
        use std::fs;

        // Ruby code with method calls that should NOT be extracted as variables
        let code = r#"def calculate_sum(a, b)
  sum_val = a + b
  doubled = sum_val * 2
  final_result = doubled + 10
  puts "Sum: #{sum_val}"
  return final_result
end

x = 10
y = 32
result = calculate_sum(x, y)
puts "Result: #{result}"
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("ruby_func_test.rb");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];

        // Print all extracted variables by line for debugging
        println!("\n=== Ruby Variables by line ===");
        for (pos, vars) in &info.variables {
            println!("  Line {}: {:?}", pos.0, vars);
        }

        // Collect all extracted variables
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();
        println!("\nAll variables: {:?}", all_vars);

        // Method calls should NOT be in the variables list
        assert!(!all_vars.contains(&"puts".to_string()), "puts should not be a variable");
        assert!(
            !all_vars.contains(&"calculate_sum".to_string()),
            "calculate_sum() should not be a variable"
        );

        // But actual variables SHOULD be in the list
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"sum_val".to_string()),
            "sum_val should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"doubled".to_string()),
            "doubled should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"result".to_string()),
            "result should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }

    /// Test that Ruby method definition names are filtered out
    #[test]
    fn test_ruby_excludes_method_definition_names() {
        use std::fs;

        let code = r#"def my_method
  x = 42
end
y = 10
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("ruby_method_def_test.rb");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();

        assert!(
            !all_vars.contains(&"my_method".to_string()),
            "my_method should not be a variable (method definition)"
        );
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"y".to_string()),
            "y should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod javascript_tests {
    use super::*;

    /// Test that JavaScript function calls are correctly filtered out of the variable list
    /// while actual variables are preserved.
    #[test]
    fn test_javascript_excludes_function_calls_from_variables() {
        use std::fs;

        let code = r#"function calculate_sum(a, b) {
  var sum_val = a + b;
  var doubled = sum_val * 2;
  var final_result = doubled + 10;
  console.log("Sum:", sum_val);
  console.log("Doubled:", doubled);
  console.log("Final:", final_result);
  return final_result;
}

var x = 10;
var y = 32;
var result = calculate_sum(x, y);
console.log("Result:", result);
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("js_func_test.js");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];

        // Print all extracted variables by line for debugging
        println!("\n=== JavaScript Variables by line ===");
        for (pos, vars) in &info.variables {
            println!("  Line {}: {:?}", pos.0, vars);
        }

        // Collect all extracted variables
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();
        println!("\nAll variables: {:?}", all_vars);

        // Function calls should NOT be in the variables list
        assert!(
            !all_vars.contains(&"console".to_string()),
            "console should not be a variable (method call receiver)"
        );
        assert!(
            !all_vars.contains(&"calculate_sum".to_string()),
            "calculate_sum() should not be a variable"
        );

        // But actual variables SHOULD be in the list
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"sum_val".to_string()),
            "sum_val should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"doubled".to_string()),
            "doubled should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"result".to_string()),
            "result should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }

    /// Solidity: an emitted event, an event's parameter, a contract's name, a
    /// called function's name and contract state are not variables of a
    /// frame; a local, a parameter and a named return value are.
    #[test]
    fn a_solidity_event_contract_or_function_name_is_not_a_variable() {
        use std::fs;

        let code = r#"pragma solidity ^0.8.0;

contract FlowTest {
    uint256 public storedResult;
    event Computed(uint256 indexed result);

    function run(uint256 seed) public returns (uint256 out) {
        uint256 a = seed + 10;
        storedResult = a;
        emit Computed(a);
        return helper(a);
    }

    function helper(uint256 x) internal pure returns (uint256) {
        return x;
    }
}
"#;
        let file_path = std::env::temp_dir().join(format!("sol_vars_{}.sol", std::process::id()));
        fs::write(&file_path, code).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();
        let info = &loader.processed_files[&file_path];
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();
        fs::remove_file(&file_path).unwrap();

        for not_a_variable in ["FlowTest", "Computed", "result", "run", "helper", "storedResult"] {
            assert!(
                !all_vars.contains(&not_a_variable.to_string()),
                "{not_a_variable} is not a variable; got {all_vars:?}"
            );
        }
        for variable in ["a", "seed", "x", "out"] {
            assert!(
                all_vars.contains(&variable.to_string()),
                "{variable} is a variable; got {all_vars:?}"
            );
        }
    }

    /// Test that JavaScript function declaration names are filtered out
    #[test]
    fn test_javascript_excludes_function_declaration_names() {
        use std::fs;

        let code = r#"function myFunction() {
  var x = 42;
}
var y = 10;
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("js_func_decl_test.js");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();

        assert!(
            !all_vars.contains(&"myFunction".to_string()),
            "myFunction should not be a variable (function declaration)"
        );
        assert!(
            all_vars.contains(&"x".to_string()),
            "x should be extracted as a variable"
        );
        assert!(
            all_vars.contains(&"y".to_string()),
            "y should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }

    /// Test that JavaScript class names are filtered out
    #[test]
    fn test_javascript_excludes_class_names() {
        use std::fs;

        let code = r#"class MyClass {
  constructor() {
    this.x = 10;
  }
}
var y = 20;
"#;

        let tmp_dir = std::env::temp_dir();
        let file_path = tmp_dir.join("js_class_test.js");
        fs::write(&file_path, code).unwrap();

        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&file_path).unwrap();

        let info = &loader.processed_files[&file_path];
        let all_vars: Vec<String> = info.variables.values().flatten().cloned().collect();

        assert!(
            !all_vars.contains(&"MyClass".to_string()),
            "MyClass should not be a variable (class declaration)"
        );
        assert!(
            all_vars.contains(&"y".to_string()),
            "y should be extracted as a variable"
        );

        fs::remove_file(&file_path).unwrap();
    }
}

/// The flow test programs, read in place: the expressions a flow shows for a
/// whole function are exactly what these fixtures' flow tests check, so the
/// extraction is tested on the same sources.
#[cfg(all(test, feature = "syntax-highlight"))]
#[allow(clippy::unwrap_used)]
#[allow(clippy::panic)]
mod flow_fixture_extraction_tests {
    use super::*;

    fn variables_by_line(fixture: &str) -> HashMap<usize, Vec<String>> {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("test-programs")
            .join(fixture);
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).unwrap();
        loader.processed_files[&path]
            .variables
            .iter()
            .map(|(position, names)| (position.0 as usize, names.clone()))
            .collect()
    }

    fn all_names(by_line: &HashMap<usize, Vec<String>>) -> Vec<String> {
        by_line.values().flatten().cloned().collect()
    }

    #[test]
    fn a_c_macro_or_enum_constant_used_as_a_value_is_not_a_variable() {
        let by_line = variables_by_line("c/c_flow_test.c");
        let names = all_names(&by_line);
        for constant in ["MAX_SIZE", "GREEN", "RED", "BLUE"] {
            assert!(
                !names.contains(&constant.to_string()),
                "{constant} is a compile-time constant, not a variable; extracted: {by_line:?}"
            );
        }
        // `int final_result = doubled + MAX_SIZE;`
        let line = by_line.get(&27).cloned().unwrap_or_default();
        assert!(line.contains(&"final_result".to_string()), "line 27: {line:?}");
        assert!(line.contains(&"doubled".to_string()), "line 27: {line:?}");
    }

    #[test]
    fn a_cpp_namespace_qualified_name_is_not_a_local_variable() {
        let by_line = variables_by_line("cpp/cpp_flow_test.cpp");
        let names = all_names(&by_line);
        for qualified in ["std", "cout", "endl"] {
            assert!(
                !names.contains(&qualified.to_string()),
                "{qualified} is reached through a namespace, not a frame local; extracted: {by_line:?}"
            );
        }
        // `std::cout << "Sum: " << sum << std::endl;`
        assert_eq!(by_line.get(&16).cloned().unwrap_or_default(), vec!["sum".to_string()]);
    }

    #[test]
    fn a_solidity_state_variable_event_or_type_name_is_not_a_local_variable() {
        let by_line = variables_by_line("solidity/solidity_flow_test.sol");
        let names = all_names(&by_line);
        for non_local in ["storedA", "storedResult", "Computed", "FlowTest"] {
            assert!(
                !names.contains(&non_local.to_string()),
                "{non_local} is contract state or a declared name, not a local of the frame; extracted: {by_line:?}"
            );
        }
        // `event Computed(uint256 indexed result);`
        assert_eq!(by_line.get(&20).cloned().unwrap_or_default(), Vec::<String>::new());
        // `uint256 final_result = doubled + 10;`
        let line = by_line.get(&39).cloned().unwrap_or_default();
        assert!(line.contains(&"final_result".to_string()), "line 39: {line:?}");
        assert!(line.contains(&"doubled".to_string()), "line 39: {line:?}");
        // `storedResult = final_result;`
        assert_eq!(
            by_line.get(&41).cloned().unwrap_or_default(),
            vec!["final_result".to_string()]
        );
        // `emit Computed(final_result);`
        assert_eq!(
            by_line.get(&42).cloned().unwrap_or_default(),
            vec!["final_result".to_string()]
        );
    }

    #[test]
    fn a_solidity_line_without_locals_shows_none_rather_than_the_recorded_frame() {
        // An EVM recording's frame also holds the contract's storage
        // (`storedResult`); a line the analysis found no locals on must not
        // fall back to that frame.
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("test-programs")
            .join("solidity/solidity_flow_test.sol");
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).unwrap();
        let location = Location {
            path: path.to_string_lossy().to_string(),
            ..Location::default()
        };
        // `function run() public returns (uint256) {`
        assert_eq!(loader.get_expr_list(Position(34), &location), Some(vec![]));
        assert_eq!(
            loader.get_expr_list(Position(39), &location),
            Some(vec!["final_result".to_string(), "doubled".to_string()])
        );
    }

    #[test]
    fn a_python_line_without_names_shows_none_rather_than_the_recorded_frame() {
        // A module frame's locals are its globals, `__builtins__` included; a
        // line the analysis found no names on must not fall back to them.
        let path = std::env::temp_dir().join(format!("ct_py_nameless_{}.py", std::process::id()));
        fs::write(
            &path,
            "\"\"\"A module.\"\"\"\n\
             import os\n\
             total = 1\n\
             print(\"done\")\n",
        )
        .unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).unwrap();
        let location = Location {
            path: path.to_string_lossy().to_string(),
            ..Location::default()
        };
        let docstring = loader.get_expr_list(Position(1), &location);
        let assignment = loader.get_expr_list(Position(3), &location);
        let call = loader.get_expr_list(Position(4), &location);
        fs::remove_file(&path).unwrap();
        assert_eq!(docstring, Some(vec![]), "a docstring names no variable");
        assert_eq!(call, Some(vec![]), "`print(\"done\")` names no variable");
        assert_eq!(assignment, Some(vec!["total".to_string()]));
    }

    /// A Rust line that names no variable shows none, rather than the
    /// recorded frame's locals at full depth (codetracer-pm issue
    /// `2026-11-15-mcr-rust-sudoku-load-flow-takes-19-to-48-seconds`). The
    /// function is `print_board` from the Rust sudoku solver the VS Code
    /// extension's deep test records: its name-less lines are the ones the
    /// fallback filled with the whole `board`.
    #[test]
    fn a_rust_line_without_names_shows_none_rather_than_the_recorded_frame() {
        let path = std::env::temp_dir().join(format!("ct_rs_nameless_{}.rs", std::process::id()));
        fs::write(
            &path,
            "fn print_board(board: &[[u8; 9]; 9]) {\n\
             \x20   for row in 0..9 {\n\
             \x20       for col in 0..9 {\n\
             \x20           let val = board[row][col];\n\
             \x20           if val == 0 {\n\
             \x20               print!(\". \");\n\
             \x20           } else {\n\
             \x20               print!(\"{} \", val);\n\
             \x20           }\n\
             \x20       }\n\
             \x20       println!();\n\
             \x20   }\n\
             }\n",
        )
        .unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).unwrap();
        let location = Location {
            path: path.to_string_lossy().to_string(),
            ..Location::default()
        };
        let names = |line: i64| loader.get_expr_list(Position(line), &location);
        let (element, dot, formatted, newline, closing) = (names(4), names(6), names(8), names(11), names(13));
        fs::remove_file(&path).unwrap();
        // The control: the extractor does name what a line uses, macro
        // arguments included, so an empty list below is a finding, not a
        // grammar that yields nothing.
        let Some(element) = element else {
            panic!("an analysed Rust line has a name list");
        };
        for name in ["val", "board", "row", "col"] {
            assert!(element.contains(&name.to_string()), "line 4 names {name}: {element:?}");
        }
        assert_eq!(
            formatted,
            Some(vec!["val".to_string()]),
            "`print!(\"{{}} \", val)` names val"
        );
        assert_eq!(dot, Some(vec![]), "`print!(\". \")` names no variable");
        assert_eq!(newline, Some(vec![]), "`println!()` names no variable");
        assert_eq!(closing, Some(vec![]), "a closing brace names no variable");
    }

    #[test]
    fn a_solidity_local_named_like_a_state_variable_is_still_a_variable() {
        let path = std::env::temp_dir().join(format!("ct_sol_shadow_{}.sol", std::process::id()));
        fs::write(
            &path,
            "pragma solidity ^0.8.0;\n\
             contract C {\n\
             \x20   uint256 total;\n\
             \x20   error TooBig(uint256 limit);\n\
             \x20   struct Point { uint256 x; }\n\
             \x20   function f(uint256 total) public pure returns (uint256) {\n\
             \x20       Point memory p = Point(total);\n\
             \x20       if (p.x > 5) { revert TooBig(p.x); }\n\
             \x20       return total;\n\
             \x20   }\n\
             }\n",
        )
        .unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).unwrap();
        let by_line: HashMap<usize, Vec<String>> = loader.processed_files[&path]
            .variables
            .iter()
            .map(|(position, names)| (position.0 as usize, names.clone()))
            .collect();
        fs::remove_file(&path).unwrap();
        let names = all_names(&by_line);
        for non_local in ["TooBig", "Point"] {
            assert!(
                !names.contains(&non_local.to_string()),
                "{non_local} is a declared error/type name, not a variable; extracted: {by_line:?}"
            );
        }
        // `error TooBig(uint256 limit);`, `struct Point { uint256 x; }`
        assert_eq!(by_line.get(&4).cloned().unwrap_or_default(), Vec::<String>::new());
        assert_eq!(by_line.get(&5).cloned().unwrap_or_default(), Vec::<String>::new());
        // `if (p.x > 5) { revert TooBig(p.x); }`: `x` is reached through `p`.
        assert_eq!(
            by_line.get(&8).cloned().unwrap_or_default(),
            vec!["p".to_string(), "p".to_string()]
        );
        // `return total;`: the parameter shadows the state variable.
        assert_eq!(by_line.get(&9).cloned().unwrap_or_default(), vec!["total".to_string()]);
    }

    #[test]
    fn a_pascal_routine_call_or_result_assignment_is_not_a_variable() {
        let by_line = variables_by_line("pascal/pascal_flow_test.pas");
        let names = all_names(&by_line);
        for routine in ["writeln", "calculate_sum"] {
            assert!(
                !names.contains(&routine.to_string()),
                "{routine} names a routine, not a variable; extracted: {by_line:?}"
            );
        }
        // `writeln('Sum: ', sum_val);`
        assert_eq!(
            by_line.get(&21).cloned().unwrap_or_default(),
            vec!["sum_val".to_string()]
        );
        // `calculate_sum := final_result;`
        assert_eq!(
            by_line.get(&24).cloned().unwrap_or_default(),
            vec!["final_result".to_string()]
        );
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
#[allow(clippy::panic)]
mod load_failure_memo_tests {
    use super::*;

    /// A path `load_file` could not read fails again WITHOUT being read again,
    /// until the VFS is written to. Shown by making the file readable on disk
    /// after the first failure: a re-read would now succeed, the memo must not.
    ///
    /// The VFS is process-wide and other tests write to it, so an attempt
    /// during which its generation moved is inconclusive and is retried on a
    /// fresh path; the assertion is only ever made over a quiet window.
    #[test]
    fn a_failed_load_is_not_retried_until_the_vfs_changes() {
        let dir = tempfile::tempdir().unwrap();
        for attempt in 0..50 {
            let path = dir.path().join(format!("appears_later_{attempt}.py"));
            let mut loader = ExprLoader::reading_host(CoreTrace::default());
            let quiet_from = crate::vfs::vfs_generation();
            let first = loader.load_file(&path).expect_err("the file does not exist yet");
            std::fs::write(&path, "x = 1\n").unwrap();
            let second = loader.load_file(&path);
            if crate::vfs::vfs_generation() != quiet_from {
                continue;
            }
            let second = second.expect_err("a memoized failure must not re-read the file");
            assert_eq!(second.to_string(), first.to_string(), "the memo returns the same error");

            // Any VFS write invalidates the memo, so the file is read now.
            crate::vfs::vfs_write("load-failure-memo-test/unrelated", vec![]);
            loader
                .load_file(&path)
                .expect("after a VFS write the path is read again, and it exists now");
            return;
        }
        panic!("the VFS generation never stayed still for one attempt");
    }

    /// A root recorded on the SHARED rule after a failed load makes the path
    /// readable to every loader holding that rule, without any of them being
    /// handed a new rule. The handler's loader is the case: it fails every
    /// stepped path at construction (`StepLinesLoader::new`), before the trace
    /// folder's `files/` and the extracted bundle are recorded on the handle.
    #[test]
    fn a_root_recorded_on_the_shared_rule_after_a_failure_is_read() {
        use crate::source_access::{HostSourceReads, SourceAccess};
        let dir = tempfile::tempdir().unwrap();
        let recorded = PathBuf::from("/project/late_root.py");
        let files = dir.path().join("files");
        std::fs::create_dir_all(files.join("project")).unwrap();
        std::fs::write(files.join("project/late_root.py"), "z = 3\n").unwrap();
        let rule = SourceAccessHandle::new(SourceAccess {
            host_reads: HostSourceReads::Refused,
            files_root: None,
            bundled_root: None,
        });
        let mut loader = ExprLoader::with_source_access(CoreTrace::default(), rule.clone());
        assert!(loader.load_file(&recorded).is_err(), "no root carries a copy yet");
        rule.set_files_root(Some(files));
        loader
            .load_file(&recorded)
            .expect("the files root recorded on the shared rule now carries the copy");
    }

    /// With host reads allowed, an imported recording's copy is read as every
    /// copy is: a `files` that is a link holds no copy, so the source comes
    /// from its recorded path on this host, not from the link's target.
    #[cfg(unix)]
    #[test]
    fn with_host_reads_a_files_link_is_not_a_copy() {
        let dir = tempfile::tempdir().unwrap();
        let host = dir.path().join("host/app.py");
        std::fs::create_dir_all(host.parent().unwrap()).unwrap();
        std::fs::write(&host, "host = 1\n").unwrap();
        let relative = host.strip_prefix("/").unwrap();
        let recording = dir.path().join("recording");
        let files = recording.join("files");
        let elsewhere = dir.path().join("elsewhere");
        let planted = elsewhere.join(relative);
        std::fs::create_dir_all(planted.parent().unwrap()).unwrap();
        std::fs::write(&planted, "elsewhere = 1\n").unwrap();
        std::fs::create_dir_all(&recording).unwrap();
        std::os::unix::fs::symlink(&elsewhere, &files).unwrap();
        let trace = CoreTrace {
            imported: true,
            trace_output_folder: recording.display().to_string(),
            ..CoreTrace::default()
        };
        let loader = ExprLoader::reading_host(trace.clone());
        loader.source_access().set_files_root(Some(files.clone()));
        assert_eq!(loader.file_source_code(&host).unwrap(), "host = 1\n");

        // Control: the same copy in a folder of the recording's own is read.
        std::fs::remove_file(&files).unwrap();
        std::fs::rename(&elsewhere, &files).unwrap();
        let loader = ExprLoader::reading_host(trace);
        loader.source_access().set_files_root(Some(files.clone()));
        assert_eq!(loader.file_source_code(&host).unwrap(), "elsewhere = 1\n");
    }

    /// Changing the source-reading rule forgets the failures made under the
    /// old one, as it forgets the loads.
    #[test]
    fn a_new_source_access_rule_forgets_failures() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("appears_later.py");
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        assert!(loader.load_file(&path).is_err());
        std::fs::write(&path, "x = 1\n").unwrap();
        let rule = loader.source_access().clone();
        loader.set_source_access(rule);
        loader
            .load_file(&path)
            .expect("the failure was forgotten with the rule");
    }

    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn noir_fmt_strings_preserve_offsets_and_extract_only_real_variables() {
        let src = r#"fn status_report(iteration: u32, initial_shield: Field, remaining_shield: Field, damage: Field, regenerated_shield: Field) {
    println(f"----- iteration {iteration} -----");

    let damage_as_u32 = damage as u32;
    println(f"Damage: {damage_as_u32}");

    let regenerated_shield_as_u32 = regenerated_shield as u32;
    println(f"Regenerated {regenerated_shield_as_u32} energy");

    let remaining_shield_as_u32 = remaining_shield as u32;
    let remaining_shield_pct = calculate_remaining_shield_pct(initial_shield, remaining_shield);
    let remaining_shield_pct_as_u32 = remaining_shield_pct as u32;
    println(f"Shield status {remaining_shield_pct_as_u32}% {remaining_shield_as_u32}");
}

fn main(initial_shield: Field, asteroid_masses: pub [Field; 8]) -> pub bool {
    println("--------------------------------");
    println("Negative Test Case");
    true
}
"#;
        let pre = preprocess_noir_fmt_strings(src);
        assert_eq!(pre.len(), src.len(), "byte length must be preserved");
        assert_eq!(pre.lines().count(), src.lines().count(), "line count must be preserved");

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("shield.nr");
        std::fs::write(&path, src).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load shield.nr");
        let vars_at = |line: i64| -> Vec<String> {
            loader.processed_files[&path]
                .variables
                .get(&Position(line))
                .cloned()
                .unwrap_or_default()
        };

        // Line 2: println(f"----- iteration {iteration} -----");
        assert_eq!(vars_at(2), vec!["iteration"]);
        // Line 4: let damage_as_u32 = damage as u32; (must not be lost to ERROR recovery!)
        assert_eq!(vars_at(4), vec!["damage_as_u32", "damage"]);
        // Line 5: println(f"Damage: {damage_as_u32}"); (must NOT extract "Damage"!)
        assert_eq!(vars_at(5), vec!["damage_as_u32"]);
        // Line 8: println(f"Regenerated {regenerated_shield_as_u32} energy");
        assert_eq!(vars_at(8), vec!["regenerated_shield_as_u32"]);
        // Line 13: two interpolations in one f"..."
        assert_eq!(
            vars_at(13),
            vec!["remaining_shield_pct_as_u32", "remaining_shield_as_u32"]
        );
        // Line 16: Noir `pub` keyword must not be extracted as a variable
        let sig_vars = vars_at(16);
        assert!(!sig_vars.contains(&"pub".to_string()), "sig_vars={sig_vars:?}");
        assert!(!sig_vars.contains(&"main".to_string()), "sig_vars={sig_vars:?}");
        // Lines 17-18: plain println("...") must have zero bogus variable exprs
        assert!(vars_at(17).is_empty());
        assert!(vars_at(18).is_empty());
    }

    #[test]
    fn get_current_language_maps_cairo_circom_leo_and_sway_extensions() {
        let loader = ExprLoader::reading_host(CoreTrace::default());
        assert_eq!(loader.get_current_language(Path::new("src/vault.cairo")), Lang::Cairo);
        assert_eq!(
            loader.get_current_language(Path::new("circuits/mixer.circom")),
            Lang::Circom
        );
        assert_eq!(loader.get_current_language(Path::new("src/main.leo")), Lang::Leo);
        assert_eq!(loader.get_current_language(Path::new("src/main.sw")), Lang::Sway);
    }

    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn cairo_source_parses_functions_loops_and_deduplicates_line_vars() {
        let src = "\
fn compute_reward(stake: u128, rate: u128) -> u128 {
    let mut total = stake + stake;
    while total < rate {
        total = total + stake;
    }
    total
}
";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("vault.cairo");
        std::fs::write(&path, src).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load vault.cairo");
        let vars_at = |line: i64| -> Vec<String> {
            loader.processed_files[&path]
                .variables
                .get(&Position(line))
                .cloned()
                .unwrap_or_default()
        };
        assert_eq!(vars_at(2), vec!["total", "stake"]);
        assert_eq!(vars_at(4), vec!["total", "stake"]);
        let loc = Location {
            path: path.to_string_lossy().into_owned(),
            line: 2,
            ..Location::default()
        };
        assert_eq!(loader.get_first_last_fn_lines(&loc), (1, 7));
    }

    /// A language with node names but no extension is never chosen for a file:
    /// its files are read with the Rust grammar and lose their loops, names and
    /// function lines. That is how Move, Cadence, Aiken, Tolk and Masm were.
    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn every_language_with_node_names_has_an_extension() {
        let loader = ExprLoader::reading_host(CoreTrace::default());
        let extensions = [
            "nr", "rb", "c", "cpp", "cc", "pas", "rs", "py", "nim", "go", "js", "sh", "zsh", "d", "sol", "php",
            "cairo", "circom", "leo", "sw", "move", "cdc", "ak", "tolk", "masm",
        ];
        let reached: Vec<Lang> = extensions
            .iter()
            .map(|extension| loader.get_current_language(&PathBuf::from(format!("src/a.{extension}"))))
            .collect();
        let unreached: Vec<&Lang> = NODE_NAMES.keys().filter(|lang| !reached.contains(lang)).collect();
        assert!(unreached.is_empty(), "no file extension leads to {unreached:?}");
    }

    /// Move 2024 as Sui writes it (`let mut`, method calls), which the Move
    /// grammar reads with an error at each `mut`: the loop, the function's
    /// lines and the names must be found all the same.
    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn move_source_parses_functions_loops_and_line_vars() {
        let src = "\
module vault::vault {
  fun sum(stakes: &vector<u64>): u64 {
    let mut total: u64 = 0;
    let mut i: u64 = 0;
    let count = stakes.length();
    while (i < count) {
      total = total + stakes[i];
      i = i + 1;
    };
    total
  }

  #[test]
  fun a_test_with_a_name_longer_than_its_attribute() {
    assert!(sum(&vector[1, 2]) == 3, 0);
  }
}
";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("vault.move");
        std::fs::write(&path, src).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load vault.move");
        let vars_at = |line: i64| -> Vec<String> {
            loader.processed_files[&path]
                .variables
                .get(&Position(line))
                .cloned()
                .unwrap_or_default()
        };
        assert!(vars_at(3).contains(&"total".to_string()), "{:?}", vars_at(3));
        assert!(vars_at(8).contains(&"i".to_string()), "{:?}", vars_at(8));
        let shape = loader.get_loop_shape(Position(6), &path).expect("the while loop");
        assert_eq!((shape.first.0, shape.last.0), (6, 9));
        let loc = Location {
            path: path.to_string_lossy().into_owned(),
            line: 7,
            ..Location::default()
        };
        assert_eq!(loader.get_first_last_fn_lines(&loc), (2, 11));
        // The attribute belongs to the function, whose name is a line below.
        let (name, first, last) = loader.processed_files[&path].functions[&Position(15)][0].clone();
        assert_eq!(name, "a_test_with_a_name_longer_than_its_attribute");
        assert_eq!((first.0, last.0), (13, 16));
    }

    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn cadence_source_parses_functions_loops_and_line_vars() {
        let src = "\
access(all) contract Vault {
    access(all) fun sum(shares: [UInt64]): UInt64 {
        var total: UInt64 = 0
        var i = 0
        while i < shares.length {
            total = total + shares[i]
            i = i + 1
        }
        for share in shares {
            total = total + share
        }
        return total
    }
}
";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("Vault.cdc");
        std::fs::write(&path, src).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load Vault.cdc");
        let vars_at = |line: i64| -> Vec<String> {
            loader.processed_files[&path]
                .variables
                .get(&Position(line))
                .cloned()
                .unwrap_or_default()
        };
        assert!(vars_at(6).contains(&"total".to_string()), "{:?}", vars_at(6));
        for (header, last) in [(5, 8), (9, 11)] {
            let shape = loader.get_loop_shape(Position(header), &path).expect("a loop");
            assert_eq!((shape.first.0, shape.last.0), (header, last));
        }
        let loc = Location {
            path: path.to_string_lossy().into_owned(),
            line: 6,
            ..Location::default()
        };
        assert_eq!(loader.get_first_last_fn_lines(&loc), (2, 13));
    }

    #[test]
    fn get_current_language_maps_php_extension() {
        let loader = ExprLoader::reading_host(CoreTrace::default());
        assert_eq!(loader.get_current_language(Path::new("src/pricing.php")), Lang::Php);
    }

    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn a_loop_header_over_several_lines_knows_where_its_body_begins() {
        let py = "def f(n):\n    t = 0\n    for k in range(\n            n):\n        t += k\n    while (t > 0 and\n           n > 0):\n        t -= 1\n    for j in range(n):\n        t += j\n    return t\n";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("loops.py");
        std::fs::write(&path, py).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load loops.py");
        let body: Vec<Option<i64>> = [3, 6, 9]
            .iter()
            .map(|&h| {
                assert!(
                    loader.get_loop_shape(Position(h), &path).is_some(),
                    "no loop at line {h}"
                );
                loader.loop_body_first(Position(h), &path).map(|b| b.0)
            })
            .collect();
        // A header of one line has no span to record.
        assert_eq!(body, vec![Some(5), Some(8), None]);
    }

    /// Every Ruby block that spans lines is a loop, registered at its first
    /// statement (the line the recorder steps on at every run of the block),
    /// and so is a `for`; a block on one line is not.
    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn ruby_blocks_and_for_loops_are_registered_at_their_first_statement() {
        let rb = "\
def f(items)
  total = 0
  items.each do |v|
    # a comment
    total += v
  end
  items.map { |v| v * 2 }
  3.times do |i|
    total += i
  end
  for i in
      0..2
    total += i
  end
  loop do
    break
  end
  [1].each do |v| total += v end
  items.select {
    |v| v > 1
  }
  while total < 0
  end
  items.each do |v|
    # nothing
  end
  for v in items
    # nothing
  end
  total
end
";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("blocks.rb");
        std::fs::write(&path, rb).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load blocks.rb");
        // Loops with an empty body or only a comment are not loops.
        let registered: Vec<i64> = (1..=32)
            .filter(|&line| loader.get_loop_shape(Position(line), &path).is_some())
            .collect();
        assert_eq!(registered, vec![5, 9, 13, 16, 20]);
        let ends: Vec<i64> = registered
            .iter()
            .map(|&line| loader.get_loop_shape(Position(line), &path).unwrap().last.0)
            .collect();
        assert_eq!(ends, vec![6, 10, 14, 17, 21], "each loop ends at its block's end");
    }

    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn php_source_extracts_only_line_variables_functions_loops_and_branches() {
        let src = "\
<?php
function compute_order(array $items, int $discountPct): int {
    ct_annotate('http.route', '/api/checkout');
    $subtotal = 0;
    foreach ($items as &$item) {
        $subtotal += $item['unit_cents'] * $item['qty'];
    }
    unset($item);
    $discount = intdiv($subtotal * $discountPct, 100);
    $tax = intdiv(($subtotal - $discount) * 8, 100);
    $total = $subtotal - $discount + $tax;
    if ($total > 1000) {
        echo \"High total: $total\\n\";
    } elseif ($total === 0) {
        return 0;
    } else {
        echo \"Standard\\n\";
    }
    return $total;
}
";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("pricing.php");
        std::fs::write(&path, src).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load pricing.php");
        let loc = Location {
            path: path.to_string_lossy().into_owned(),
            line: 4,
            ..Location::default()
        };
        let exprs = |line: i64| loader.get_expr_list(Position(line), &loc);

        // Parameters on function header line
        assert_eq!(exprs(2), Some(vec!["items".to_string(), "discountPct".to_string()]));
        // Line without PHP variables returns Some([]) — never None (which would fall back to load_locals)
        assert_eq!(exprs(3), Some(vec![]));
        // Each assignment line mentions only its own variables, deduplicated in source order
        assert_eq!(exprs(4), Some(vec!["subtotal".to_string()]));
        assert_eq!(exprs(5), Some(vec!["items".to_string(), "item".to_string()]));
        assert_eq!(exprs(6), Some(vec!["subtotal".to_string(), "item".to_string()]));
        assert_eq!(exprs(8), Some(vec!["item".to_string()]));
        assert_eq!(
            exprs(9),
            Some(vec![
                "discount".to_string(),
                "subtotal".to_string(),
                "discountPct".to_string()
            ])
        );
        assert_eq!(
            exprs(10),
            Some(vec!["tax".to_string(), "subtotal".to_string(), "discount".to_string()])
        );
        assert_eq!(
            exprs(11),
            Some(vec![
                "total".to_string(),
                "subtotal".to_string(),
                "discount".to_string(),
                "tax".to_string()
            ])
        );
        assert_eq!(exprs(12), Some(vec!["total".to_string()]));
        // Interpolated string variable is extracted
        assert_eq!(exprs(13), Some(vec!["total".to_string()]));
        assert_eq!(exprs(14), Some(vec!["total".to_string()]));
        // Variable-free statements return Some([])
        assert_eq!(exprs(15), Some(vec![]));
        assert_eq!(exprs(17), Some(vec![]));
        assert_eq!(exprs(19), Some(vec!["total".to_string()]));

        // Function bounds, foreach loop, and if/elseif/else branches
        assert_eq!(loader.get_first_last_fn_lines(&loc), (2, 20));
        let loop_shape = loader.get_loop_shape(Position(5), &path).expect("foreach loop shape");
        assert_eq!(loop_shape.first, Position(5));
        assert_eq!(loop_shape.last, Position(7));
        let branches = loader.branch_extents(&path);
        assert!(branches.contains_key(&12), "if branch on line 12: {branches:?}");
        assert!(branches.contains_key(&14), "elseif branch on line 14: {branches:?}");
        assert!(branches.contains_key(&16), "else branch on line 16: {branches:?}");
    }

    #[cfg(feature = "syntax-highlight")]
    #[test]
    fn php_class_excludes_property_decls_and_static_property_names() {
        let src = "\
<?php
class Counter {
    private int $count = 0;
    public static int $total = 0;

    public function bump(int $delta): int {
        $next = $this->count + $delta + self::$total + Counter::$total;
        return $next;
    }
}
";
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("counter.php");
        std::fs::write(&path, src).unwrap();
        let mut loader = ExprLoader::reading_host(CoreTrace::default());
        loader.load_file(&path).expect("load counter.php");
        let loc = Location {
            path: path.to_string_lossy().into_owned(),
            line: 7,
            ..Location::default()
        };
        let exprs = |line: i64| loader.get_expr_list(Position(line), &loc);

        // Class property declarations are not frame locals
        assert_eq!(exprs(3), Some(vec![]));
        assert_eq!(exprs(4), Some(vec![]));
        // Method parameter extracted
        assert_eq!(exprs(6), Some(vec!["delta".to_string()]));
        // Member property `count` and static property `$total` are excluded; locals remain
        assert_eq!(
            exprs(7),
            Some(vec!["next".to_string(), "this".to_string(), "delta".to_string()])
        );
        assert_eq!(exprs(8), Some(vec!["next".to_string()]));
        // Method bounds resolved cleanly via `name` field
        assert_eq!(loader.get_first_last_fn_lines(&loc), (6, 9));
    }
}
