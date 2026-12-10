//! Single-line assignment parsing on top of tree-sitter.
//!
//! [`parse_assignment`] takes a single source line and a [`Lang`] and
//! returns an [`AssignmentAst`] describing the matched assignment if
//! one is found. The crate's higher-level [`crate::classify`] consumes
//! these for classification.
//!
//! "Single line" here is a pragmatic source-text level: callers from
//! the db-backend already extract the statement text for a particular
//! step ID; the classifier does not need to walk full files. The
//! parser still accepts multi-line text, but the AST search starts at
//! the first assignment node in document order.

use std::fmt;

use tree_sitter::{Node, Parser, Tree};

use crate::kinds::Lang;

/// Opaque locator into the parsed source identifying a sub-tree by
/// byte range. We use byte ranges (rather than tree-sitter cursor
/// state) so the [`AssignmentAst`] can outlive the parser borrow and
/// callers don't have to thread lifetimes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NodeLocator {
    /// Inclusive start byte in the original source.
    pub start_byte: usize,
    /// Exclusive end byte in the original source.
    pub end_byte: usize,
}

impl NodeLocator {
    /// Construct a locator from a tree-sitter node by recording its
    /// byte range. Visible to the classify module which constructs
    /// fresh locators when descending into sub-RHS expressions.
    pub fn from_node(node: Node<'_>) -> Self {
        Self {
            start_byte: node.start_byte(),
            end_byte: node.end_byte(),
        }
    }

    /// Resolve back to the original source slice.
    pub fn slice<'src>(&self, source: &'src str) -> &'src str {
        &source[self.start_byte..self.end_byte]
    }
}

/// The owning AST produced by [`parse_assignment`]. The full
/// tree-sitter [`Tree`] is retained so [`crate::classify`] can walk
/// the RHS with the same node hierarchy that produced the LHS/RHS
/// locators.
pub struct AssignmentAst {
    /// Original source text (owned so callers can drop their input).
    source: String,
    /// Underlying tree-sitter tree (kept alive for re-walking).
    tree: Tree,
    /// Locator of the whole assignment node (may be the
    /// `assignment` / `let_declaration` / `short_var_declaration`
    /// node, depending on grammar).
    pub assignment: NodeLocator,
    /// Locator of the LHS expression. For multi-target destructuring
    /// the locator points at the whole tuple/list/pattern; the
    /// classifier picks out the correct sub-target by name.
    pub lhs: NodeLocator,
    /// Locator of the RHS expression.
    pub rhs: NodeLocator,
    /// True when the LHS is a multi-target destructuring pattern
    /// (tuple, list, object pattern, etc.). The classifier needs
    /// this to decide whether to synthesise destructuring hops.
    pub lhs_is_destructuring: bool,
    /// True when this is an augmented assignment (`a += b`, `a -= b`,
    /// etc.). The classifier treats these as Computational regardless
    /// of the syntactic RHS shape (spec §7.2 Python row 3).
    pub is_augmented: bool,
    /// True when this is a loop header rather than an assignment: Python's
    /// `for <targets> in <iterable>:`, which [`parse_binding`] returns for a
    /// line that binds the variable that way. `lhs` is the loop target and
    /// `rhs` the iterable, and every iteration binds the target to an
    /// element of the iterable (to one part of an element, for a
    /// tuple-unpacked target), so the classifier treats the target as an
    /// index access of the iterated collection (spec §7.2, Python row
    /// `for x in xs:`) rather than as a copy of the iterable.
    pub is_loop_binding: bool,
    /// The classifier's language is carried so we can re-enter the
    /// tree-sitter walker without an extra argument.
    pub lang: Lang,
}

impl fmt::Debug for AssignmentAst {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // Tree-sitter's Tree intentionally doesn't implement Debug
        // beyond a pointer-style summary; redact it here so consumers
        // can still derive-print enclosing structs.
        f.debug_struct("AssignmentAst")
            .field("source_len", &self.source.len())
            .field("assignment", &self.assignment)
            .field("lhs", &self.lhs)
            .field("rhs", &self.rhs)
            .field("lhs_is_destructuring", &self.lhs_is_destructuring)
            .field("is_augmented", &self.is_augmented)
            .field("is_loop_binding", &self.is_loop_binding)
            .field("lang", &self.lang)
            .finish()
    }
}

impl AssignmentAst {
    /// Original source text. Useful for resolving [`NodeLocator`]s.
    pub fn source(&self) -> &str {
        &self.source
    }

    /// The underlying tree-sitter tree. Exposed for the classifier
    /// (and downstream tooling) that needs to walk arbitrary sub-trees.
    pub fn tree(&self) -> &Tree {
        &self.tree
    }

    /// Resolve a [`NodeLocator`] back to a [`Node`] inside this AST.
    /// Returns `None` if the byte range does not align to any node in
    /// the tree. The classifier uses this when carrying locators
    /// between functions.
    pub fn node_at(&self, locator: NodeLocator) -> Option<Node<'_>> {
        let mut cursor = self.tree.walk();
        let root = self.tree.root_node();
        find_node_by_range(root, &mut cursor, locator)
    }

    /// Resolve a locator to the source text it covers.
    pub fn text_at(&self, locator: NodeLocator) -> &str {
        locator.slice(&self.source)
    }

    /// Return `true` when the parsed assignment's LHS *names* the
    /// requested variable — either directly (single-target assignment
    /// `c = …`) or as one of the destructured leaves (`a, c = …`,
    /// `{c} = …`, `[c] = …`, etc.).
    ///
    /// Used by callers that need to verify a source line really is the
    /// assignment that produced the value they're tracking (e.g. the
    /// db-backend Value-Origin algorithm falls back to the previous
    /// step's source line for Python-style pre-execution snapshot
    /// recorders only if the previous line is provably an assignment
    /// to the variable being tracked).
    pub fn targets_variable(&self, name: &str) -> bool {
        if name.is_empty() {
            return false;
        }
        let Some(lhs) = self.node_at(self.lhs) else {
            return false;
        };
        let source = self.source.as_str();
        // For a non-destructuring LHS the whole LHS text must equal
        // `name`. For destructuring patterns we accept any leaf
        // identifier descendant whose text matches.
        let lhs_text = &source[lhs.byte_range()];
        if lhs_text == name {
            return true;
        }
        contains_identifier_named(lhs, name, source)
    }
}

fn contains_identifier_named(node: Node<'_>, name: &str, source: &str) -> bool {
    if &source[node.byte_range()] == name && node.named_child_count() == 0 {
        return true;
    }
    let mut cursor = node.walk();
    for child in node.named_children(&mut cursor) {
        if contains_identifier_named(child, name, source) {
            return true;
        }
    }
    false
}

fn find_node_by_range<'a>(
    node: Node<'a>,
    cursor: &mut tree_sitter::TreeCursor<'a>,
    locator: NodeLocator,
) -> Option<Node<'a>> {
    // Tree-sitter's descendant_for_byte_range returns the smallest
    // node whose range *contains* the byte range; we want exact
    // equality so destructuring locators round-trip cleanly.
    let candidate = node.descendant_for_byte_range(locator.start_byte, locator.end_byte)?;
    if candidate.start_byte() == locator.start_byte && candidate.end_byte() == locator.end_byte {
        return Some(candidate);
    }
    // Fall back to a manual walk if descendant_for_byte_range gave us
    // an enclosing parent instead of an exact match (rare; happens
    // when locator and node disagree on trailing whitespace handling).
    cursor.reset(node);
    walk_for_exact(cursor, locator)
}

fn walk_for_exact<'a>(
    cursor: &mut tree_sitter::TreeCursor<'a>,
    locator: NodeLocator,
) -> Option<Node<'a>> {
    let node = cursor.node();
    if node.start_byte() == locator.start_byte && node.end_byte() == locator.end_byte {
        return Some(node);
    }
    if cursor.goto_first_child() {
        loop {
            if let Some(hit) = walk_for_exact(cursor, locator) {
                return Some(hit);
            }
            if !cursor.goto_next_sibling() {
                break;
            }
        }
        cursor.goto_parent();
    }
    None
}

/// Parse `line` as `lang` and return the positional argument
/// expressions of the first call expression in document order.
///
/// Each entry is the source-text slice of one positional argument
/// (keyword-argument forms like `key=value` are skipped in the
/// returned list).
///
/// Used by the db-backend Value-Origin algorithm to translate a
/// callee's parameter name into the caller's argument *expression*
/// (e.g. `receive(value)` → `["value"]`). Returns `None` when no
/// call is found at all.
pub fn parse_call_arguments(line: &str, lang: Lang) -> Option<Vec<String>> {
    // GDScript parses under the Python grammar; normalise its
    // declaration keywords / `:=` first (byte-length-preserving, so the
    // returned argument slices still address the caller's bytes).
    let line_owned;
    let line: &str = if lang == Lang::GDScript {
        line_owned = normalize_gdscript_line(line);
        &line_owned
    } else {
        line
    };
    let mut parser = Parser::new();
    parser.set_language(&lang.tree_sitter_language()).ok()?;
    let tree = parser.parse(line, None)?;
    let root = tree.root_node();
    let call = locate_call(root)?;
    let args = call
        .child_by_field_name("arguments")
        .or_else(|| call.child_by_field_name("argument_list"))?;
    let mut out = Vec::new();
    let mut cursor = args.walk();
    for child in args.named_children(&mut cursor) {
        // Skip keyword/named arguments — those forms have the parameter
        // name baked in so the caller-side resolver doesn't need them.
        match child.kind() {
            "keyword_argument" | "named_argument" => continue,
            _ => {}
        }
        let slice = &line[child.byte_range()];
        if !slice.is_empty() {
            out.push(slice.to_string());
        }
    }
    Some(out)
}

/// One call expression of a source statement, as [`parse_call_sites`] reads
/// it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CallSite {
    /// The name the call is made through: `f` in `f(x)`, and `m` in
    /// `obj.m(x)`. `None` when the called expression is not a name
    /// (`handlers[kind](x)`, `make()(x)`).
    pub callee_name: Option<String>,
    /// The object a method-style call is made on: `obj` in `obj.m(x)`,
    /// `super()` in `super().m(x)`. `None` for a call through a plain name.
    pub receiver: Option<String>,
    /// The positional arguments' source text, in order. An unpacked
    /// argument keeps its star (`*rest`).
    pub positional: Vec<String>,
    /// The keyword arguments, as `(name, value text)`, in order.
    pub keywords: Vec<(String, String)>,
    /// Whether the call unpacks a mapping into keyword arguments (`**opts`),
    /// which can bind any parameter `keywords` does not name.
    pub unpacks_keywords: bool,
}

/// Parse `statement` and return every call expression in it, in the order
/// Python makes them: a call's arguments (and the object it is made on)
/// are evaluated before the call itself, left to right, so
/// `total(scale(xs, 2))` yields `scale(xs, 2)` then `total(…)`, and
/// `summarize(groups).items()` yields `summarize(groups)` then `….items()`.
///
/// `None` for a language other than Python, or when the statement does not
/// parse at all. The db-backend Value-Origin walk uses it to find, on the
/// line that made a call, the call that entered a given function and the
/// argument that call passed for one of its parameters; unlike
/// [`parse_call_arguments`], which reads only the first call of a line, it
/// sees every call, and keyword arguments too.
///
/// Calls that a branch skips (`a(x) if c else a(y)`) are listed all the
/// same: the source alone does not say which ones ran.
pub fn parse_call_sites(statement: &str, lang: Lang) -> Option<Vec<CallSite>> {
    if lang != Lang::Python {
        return None;
    }
    let mut parser = Parser::new();
    parser.set_language(&lang.tree_sitter_language()).ok()?;
    let tree = parser.parse(statement, None)?;
    let mut sites = Vec::new();
    collect_python_calls(tree.root_node(), statement, &mut sites);
    Some(sites)
}

/// Push the calls under `node` onto `out` in evaluation order (post-order:
/// a call's subexpressions first, then the call).
fn collect_python_calls(node: Node<'_>, source: &str, out: &mut Vec<CallSite>) {
    let mut cursor = node.walk();
    for child in node.named_children(&mut cursor) {
        collect_python_calls(child, source, out);
    }
    if node.kind() == "call" {
        out.push(python_call_site(node, source));
    }
}

/// Read one tree-sitter-python `call` node: its `function` field (a name, an
/// `attribute`, or anything else) and its `arguments` field (an
/// `argument_list`, or the bare `generator_expression` of `f(x for x in xs)`).
fn python_call_site(call: Node<'_>, source: &str) -> CallSite {
    let text = |node: Node<'_>| source[node.byte_range()].to_string();
    let mut site = CallSite::default();
    if let Some(function) = call.child_by_field_name("function") {
        match function.kind() {
            "identifier" => site.callee_name = Some(text(function)),
            "attribute" => {
                site.callee_name = function.child_by_field_name("attribute").map(text);
                site.receiver = function.child_by_field_name("object").map(text);
            }
            _ => {}
        }
    }
    match call.child_by_field_name("arguments") {
        Some(arguments) if arguments.kind() == "argument_list" => {
            let mut cursor = arguments.walk();
            for argument in arguments.named_children(&mut cursor) {
                match argument.kind() {
                    "keyword_argument" => {
                        if let (Some(name), Some(value)) = (
                            argument.child_by_field_name("name"),
                            argument.child_by_field_name("value"),
                        ) {
                            site.keywords.push((text(name), text(value)));
                        }
                    }
                    "dictionary_splat" => site.unpacks_keywords = true,
                    "comment" => {}
                    _ => site.positional.push(text(argument)),
                }
            }
        }
        Some(generator) => site.positional.push(text(generator)),
        None => {}
    }
    site
}

fn locate_call<'a>(root: Node<'a>) -> Option<Node<'a>> {
    let mut cursor = root.walk();
    walk_call(&mut cursor)
}

fn walk_call<'a>(cursor: &mut tree_sitter::TreeCursor<'a>) -> Option<Node<'a>> {
    let node = cursor.node();
    // Tree-sitter exposes call-expression nodes under multiple kind
    // names depending on grammar; cover the common shapes.
    match node.kind() {
        "call" | "call_expression" | "method_invocation" => return Some(node),
        _ => {}
    }
    if cursor.goto_first_child() {
        loop {
            if let Some(hit) = walk_call(cursor) {
                return Some(hit);
            }
            if !cursor.goto_next_sibling() {
                break;
            }
        }
        cursor.goto_parent();
    }
    None
}

/// Top-level entry point: parse `line` as `lang` and return the
/// first assignment we find, if any.
///
/// "Assignment" here is interpreted per-language. We accept both
/// statement-level forms (`x = y`, `let x = y;`, `x := y`, …) and
/// declaration forms that always bind one or more targets. We also
/// synthesise an [`AssignmentAst`] for stand-alone calls that look
/// like out-parameter forwarders (notably C `memcpy(dst, src, n);`,
/// spec §7.2 row) — the dst argument is the synthetic LHS and the
/// whole call expression is the RHS. The classifier then matches the
/// call against the forwarder catalogue.
///
/// Returns `None` for inputs that contain no recognised assignment
/// shape; callers are expected to fall back to `OriginKind::Unknown`
/// with confidence 0 (spec §7.1 last row).
///
/// **M23 — per-language preamble wrapping.** Several smart-contract
/// language grammars (Cairo, Aiken, Leo, Circom) refuse to parse a
/// bare `let x = y;` / `x <== y;` line at the top-level because their
/// statement rules are nested inside a function / template / program
/// production. The db-backend always calls this entry point with a
/// single source line lifted out of a step ID, so we transparently
/// retry with a per-language preamble that supplies the surrounding
/// context the grammar needs. The retry happens only when the bare
/// parse failed to find an assignment and only when the preamble adds
/// no per-line offset (the wrapper text wraps the line in a fresh
/// scope rather than prepending text on the same line) so the
/// produced [`NodeLocator`]s still address the original bytes.
pub fn parse_assignment(line: &str, lang: Lang) -> Option<AssignmentAst> {
    parse_assignment_inner(line, lang, false).or_else(|| {
        if lang_needs_preamble(lang) {
            parse_assignment_inner(line, lang, true)
        } else {
            None
        }
    })
}

fn parse_assignment_inner(line: &str, lang: Lang, with_preamble: bool) -> Option<AssignmentAst> {
    let mut parser = Parser::new();
    parser.set_language(&lang.tree_sitter_language()).ok()?;

    // Decide whether to wrap the line in a per-language scope so the
    // grammar's top-level rule reaches our assignment node. We keep
    // the original line untouched and stash the preamble prefix
    // length so `NodeLocator`s can be normalised back into the
    // original `line` byte ranges.
    // GDScript is parsed with the Python grammar; normalise the two
    // GDScript-only forms (`var`/`const` declaration keywords and the
    // `:=` inferred-type operator) into plain Python assignments first.
    // The normalisation is byte-length-preserving, so every
    // `NodeLocator` still addresses the exact same byte range in the
    // caller's original `line`.
    let line_owned;
    let line: &str = if lang == Lang::GDScript {
        line_owned = normalize_gdscript_line(line);
        &line_owned
    } else {
        line
    };

    let (parse_text, prefix_len, suffix_len) = if with_preamble {
        let (pre, suf) = preamble_for(lang)?;
        let combined = format!("{pre}{line}{suf}");
        (combined, pre.len(), suf.len())
    } else {
        (line.to_owned(), 0usize, 0usize)
    };
    let _ = suffix_len; // currently unused; reserved for future trimming

    let tree = parser.parse(&parse_text, None)?;

    // Compute locators inside a scoped borrow so `tree` can be moved
    // into the returned [`AssignmentAst`] without aliasing.
    let result = {
        let root = tree.root_node();
        if let Some(assignment_node) = locate_assignment(root, lang) {
            let is_augmented = matches!(
                assignment_node.kind(),
                "augmented_assignment"
                    | "augmented_assignment_expression"
                    | "operator_assignment"
                    | "compound_assignment_expr"
            );
            split_assignment(assignment_node, lang).map(|(lhs, rhs, lhs_is_destructuring)| {
                (
                    NodeLocator::from_node(assignment_node),
                    NodeLocator::from_node(lhs),
                    NodeLocator::from_node(rhs),
                    lhs_is_destructuring,
                    is_augmented,
                )
            })
        } else if let Some((target, call)) = locate_out_parameter_call(root, lang) {
            Some((
                NodeLocator::from_node(call),
                NodeLocator::from_node(target),
                NodeLocator::from_node(call),
                false,
                false,
            ))
        } else {
            None
        }
    };
    let (assignment_loc, lhs_loc, rhs_loc, destructuring, is_augmented) = result?;
    let _ = prefix_len; // unused — locators index into parse_text directly

    // When the parser was invoked with a wrapper preamble, the
    // returned locators index into `parse_text` (the wrapper-joined
    // buffer), so we store `parse_text` as `source` to keep the
    // round-trip clean.  Bare-parse cases reduce to `parse_text == line`.
    Some(AssignmentAst {
        source: parse_text,
        tree,
        assignment: assignment_loc,
        lhs: lhs_loc,
        rhs: rhs_loc,
        lhs_is_destructuring: destructuring,
        is_augmented,
        is_loop_binding: false,
        lang,
    })
}

/// Parse `line` as `lang` and return the statement on it that binds `name`:
/// an assignment, as [`parse_assignment`] finds them, or a loop header.
///
/// A loop header binds its targets without being an assignment. Python's
/// `for key, values in groups.items():` binds `key` and `values` to the
/// parts of an element of `groups.items()` on every iteration, and the spec
/// classifies such a target as an index access of the iterated collection
/// (Value-Origin-Tracking §4.2, §7.2 Python row `for x in xs:`). Without the
/// header, a chain that reached a loop variable found no statement that
/// wrote it and stopped there.
///
/// The header is returned only when it binds `name` and no assignment on
/// the line does. Everything [`parse_assignment`] says about `name` is
/// therefore unchanged: a line whose assignment binds `name` still yields
/// that assignment, a line whose assignment binds another variable still
/// yields it, and a loop header that binds other variables still reads as
/// no binding at all.
pub fn parse_binding(line: &str, lang: Lang, name: &str) -> Option<AssignmentAst> {
    let assignment = parse_assignment(line, lang);
    if assignment
        .as_ref()
        .is_some_and(|ast| ast.targets_variable(name))
    {
        return assignment;
    }
    parse_loop_header(line, lang)
        .filter(|header| header.targets_variable(name))
        .or(assignment)
}

/// Parse a Python `for` loop header (`for <target> in <iterable>:`, also
/// `async for`) into an [`AssignmentAst`] whose `lhs` is the loop target and
/// whose `rhs` is the iterable, flagged [`AssignmentAst::is_loop_binding`].
///
/// The db-backend hands over the header's own line, without the body.
/// tree-sitter-python still reads such a line as a `for_statement` (with an
/// empty `block`), so the line is parsed as it is and every
/// [`NodeLocator`] addresses the caller's bytes.
///
/// Only Python is recognised. GDScript shares the Python grammar here but
/// iterates an integer as a range (`for i in 3:`), which this reading of
/// the iterable as a collection would get wrong.
fn parse_loop_header(line: &str, lang: Lang) -> Option<AssignmentAst> {
    if lang != Lang::Python {
        return None;
    }
    let mut parser = Parser::new();
    parser.set_language(&lang.tree_sitter_language()).ok()?;
    let tree = parser.parse(line, None)?;
    let (header, lhs, rhs, lhs_is_destructuring) = {
        let header = first_node_of_kind(tree.root_node(), "for_statement")?;
        let lhs = header.child_by_field_name("left")?;
        let rhs = header.child_by_field_name("right")?;
        (
            NodeLocator::from_node(header),
            NodeLocator::from_node(lhs),
            NodeLocator::from_node(rhs),
            python_target_is_destructuring(lhs),
        )
    };
    Some(AssignmentAst {
        source: line.to_owned(),
        tree,
        assignment: header,
        lhs,
        rhs,
        lhs_is_destructuring,
        is_augmented: false,
        is_loop_binding: true,
        lang,
    })
}

/// The first node of `kind` under `root`, in document order.
fn first_node_of_kind<'a>(root: Node<'a>, kind: &str) -> Option<Node<'a>> {
    if root.kind() == kind {
        return Some(root);
    }
    let mut cursor = root.walk();
    let children: Vec<Node<'a>> = root.children(&mut cursor).collect();
    children
        .into_iter()
        .find_map(|child| first_node_of_kind(child, kind))
}

/// Languages that need a per-line wrapper to parse a bare assignment
/// at the top-level. The wrappers below add fresh scope without
/// altering the line text itself.
fn lang_needs_preamble(lang: Lang) -> bool {
    matches!(lang, Lang::Cairo | Lang::Aiken | Lang::Leo | Lang::Circom)
}

/// Normalise a single GDScript source line into a byte-length-preserving
/// Python-parseable form.
///
/// GDScript's surface syntax is Python-derived, so the tree-sitter
/// Python grammar parses most GDScript assignments directly. Two
/// GDScript-only forms are not valid Python and are rewritten here:
///
/// - Leading declaration keywords `var` / `const` (e.g. `var x = 1`,
///   `const K = 2`) are blanked to spaces so the remainder parses as a
///   plain Python assignment (`    x = 1`).
/// - The `:=` inferred-type assignment operator (e.g. `var i := 10`) is
///   rewritten to ` =` (colon → space) so the statement parses as a
///   normal assignment rather than a bare (parenthesis-less, hence
///   invalid at statement level) Python walrus expression.
///
/// Every replacement preserves byte length, so `NodeLocator` byte
/// ranges computed against the normalised text still address the same
/// bytes in the caller's original line. The db-backend renders each
/// hop's `source_text` from the original line while the classifier
/// slices the identically-indexed normalised `AssignmentAst::source`.
pub(crate) fn normalize_gdscript_line(line: &str) -> String {
    let mut bytes = line.as_bytes().to_vec();

    // 1. Blank a leading `var`/`const` declaration keyword. Leading
    //    whitespace (GDScript indents with tabs) is ASCII, so `indent`
    //    is a valid byte boundary.
    let indent = line.len() - line.trim_start().len();
    let rest = &line[indent..];
    for kw in ["var", "const"] {
        if rest.starts_with(kw) {
            // Only a real keyword when followed by whitespace, so we do
            // not clobber identifiers like `variable` / `constant`.
            let after = rest.as_bytes().get(kw.len()).copied();
            if matches!(after, Some(b' ') | Some(b'\t')) {
                for b in &mut bytes[indent..indent + kw.len()] {
                    *b = b' ';
                }
                break;
            }
        }
    }

    // 2. Rewrite the first `:=` (inferred-type assignment) to ` =`.
    if let Some(pos) = bytes.windows(2).position(|w| w == b":=") {
        bytes[pos] = b' ';
    }

    // 3. Map GDScript's lowercase `null`/`true`/`false` literals onto
    //    Python's `None`/`True`/`False` so the classifier terminates on
    //    a Literal instead of treating them as (dead-end) identifiers.
    //    Each pair is byte-length-identical, so locators are preserved.
    replace_word(&mut bytes, b"null", b"None");
    replace_word(&mut bytes, b"true", b"True");
    replace_word(&mut bytes, b"false", b"False");

    // Only ASCII bytes are replaced with ASCII, so the result stays
    // valid UTF-8; fall back to the original on the impossible error.
    String::from_utf8(bytes).unwrap_or_else(|_| line.to_string())
}

/// Replace every whole-word occurrence of `needle` with the equal-length
/// `replacement` in `bytes`. A match is a "whole word" only when the
/// bytes on either side are not identifier characters, so `nullable`
/// and `is_true` are left untouched. `needle` and `replacement` must be
/// the same length (asserted) so byte offsets are preserved.
fn replace_word(bytes: &mut [u8], needle: &[u8], replacement: &[u8]) {
    debug_assert_eq!(needle.len(), replacement.len());
    let n = needle.len();
    if n == 0 || bytes.len() < n {
        return;
    }
    let is_ident = |b: u8| b == b'_' || b.is_ascii_alphanumeric();
    let mut i = 0usize;
    while i + n <= bytes.len() {
        if &bytes[i..i + n] == needle {
            let left_ok = i == 0 || !is_ident(bytes[i - 1]);
            let right_ok = i + n == bytes.len() || !is_ident(bytes[i + n]);
            if left_ok && right_ok {
                bytes[i..i + n].copy_from_slice(replacement);
                i += n;
                continue;
            }
        }
        i += 1;
    }
}

/// Return the `(prefix, suffix)` strings to splice around a bare
/// assignment line so the grammar accepts it as a nested statement.
/// `None` for languages whose top-level rule already accepts a bare
/// assignment.
fn preamble_for(lang: Lang) -> Option<(&'static str, &'static str)> {
    match lang {
        Lang::Cairo => Some(("fn __probe() { ", " }")),
        // Aiken: function-body context with no return.
        Lang::Aiken => Some(("fn __probe() { ", " }")),
        // Leo: full program + transition scaffold.  Leo's grammar is
        // strict about the surrounding `program <name>.aleo { … }`
        // block, and program names must begin with a letter (no
        // leading underscore).
        Lang::Leo => Some(("program probefn.aleo { transition probefn() { ", " } }")),
        // Circom: pragma + template context so signal declarations
        // and `<==` constraints land inside `template_body`.
        Lang::Circom => Some((
            "pragma circom 2.0.0; template __probe() { signal a; signal b; signal c; signal sum; ",
            " }",
        )),
        _ => None,
    }
}

/// Locate a stand-alone out-parameter forwarder call (e.g.
/// `memcpy(dst, src, n);`). Returns the node we should treat as the
/// LHS target and the call expression.
fn locate_out_parameter_call<'a>(root: Node<'a>, lang: Lang) -> Option<(Node<'a>, Node<'a>)> {
    if !matches!(lang, Lang::C | Lang::Cpp) {
        return None;
    }
    let mut cursor = root.walk();
    walk_out_parameter_call(&mut cursor)
}

fn walk_out_parameter_call<'a>(
    cursor: &mut tree_sitter::TreeCursor<'a>,
) -> Option<(Node<'a>, Node<'a>)> {
    let node = cursor.node();
    if node.kind() == "call_expression" {
        // First argument becomes the synthetic target.
        if let Some(args) = node
            .child_by_field_name("arguments")
            .or_else(|| node.child_by_field_name("argument_list"))
        {
            let first = args.named_child(0);
            if let Some(first) = first {
                return Some((first, node));
            }
        }
    }
    if cursor.goto_first_child() {
        loop {
            if let Some(hit) = walk_out_parameter_call(cursor) {
                return Some(hit);
            }
            if !cursor.goto_next_sibling() {
                break;
            }
        }
        cursor.goto_parent();
    }
    None
}

/// Walk the tree-sitter parse tree in document order looking for the
/// first node whose `kind()` matches one of the language's assignment
/// shapes. Returns `None` when no assignment is found.
fn locate_assignment<'a>(root: Node<'a>, lang: Lang) -> Option<Node<'a>> {
    let mut cursor = root.walk();
    walk_assignment(&mut cursor, lang)
}

fn walk_assignment<'a>(cursor: &mut tree_sitter::TreeCursor<'a>, lang: Lang) -> Option<Node<'a>> {
    let node = cursor.node();
    // A node is only treated as an assignment if it both matches an
    // assignment kind for the language AND can be split into
    // `(lhs, rhs)`.  Some grammars (Circom's
    // `signal_declaration_statement`) reuse the same kind name for
    // forms with and without a value (`signal x;` vs
    // `signal x <== expr;`) — the split-validity check filters out
    // the no-value form so the locator search keeps walking.
    if is_assignment_kind(node.kind(), lang) && split_assignment(node, lang).is_some() {
        return Some(node);
    }
    if cursor.goto_first_child() {
        loop {
            if let Some(hit) = walk_assignment(cursor, lang) {
                return Some(hit);
            }
            if !cursor.goto_next_sibling() {
                break;
            }
        }
        cursor.goto_parent();
    }
    None
}

/// Per-language list of tree-sitter node kinds that represent an
/// assignment. These names come from the published grammars; they are
/// subject to grammar version churn (warning in M1 spec). When a
/// grammar bumps a name, add the new alias here rather than relying
/// on byte-level pattern matching.
fn is_assignment_kind(kind: &str, lang: Lang) -> bool {
    match lang {
        // GDScript reuses the Python grammar (after
        // `normalize_gdscript_line`), so its assignment node kinds are
        // exactly Python's.
        Lang::Python | Lang::GDScript => matches!(
            kind,
            "assignment" | "augmented_assignment" | "named_expression"
        ),
        Lang::Ruby => matches!(
            kind,
            "assignment" | "operator_assignment" | "left_assignment_list"
        ),
        Lang::JavaScript => matches!(
            kind,
            "variable_declarator" | "assignment_expression" | "augmented_assignment_expression"
        ),
        Lang::C | Lang::Cpp => matches!(kind, "init_declarator" | "assignment_expression"),
        Lang::Rust => matches!(
            kind,
            "let_declaration" | "assignment_expression" | "compound_assignment_expr"
        ),
        Lang::Nim => matches!(
            kind,
            // tree-sitter-nim emits `assignment_stmt` for `x = y`;
            // declarations land inside `let_section`/`var_section`/
            // `const_section` wrappers around `decl_def`.
            "assignment_stmt" | "decl_def"
        ),
        Lang::Go => matches!(
            kind,
            "short_var_declaration" | "assignment_statement" | "var_spec" | "const_spec"
        ),
        // Cairo / Sway: Rust-derived grammars; both expose
        // `let_declaration` with `pattern` + `value` fields per
        // spec §7.2 (M23 Cairo / Sway rows).
        Lang::Cairo | Lang::Sway => matches!(
            kind,
            "let_declaration" | "assignment_expression" | "compound_assignment_expr"
        ),
        // Aiken: `let_assignment` ships positional children (no
        // `pattern`/`value` fields).  See spec §7.2 (M23 Aiken row).
        Lang::Aiken => matches!(kind, "let_assignment"),
        // Leo: `variable_declaration` is the let-binding shape;
        // `assignment_statement` covers re-assignments.  See spec
        // §7.2 (M23 Leo row).
        Lang::Leo => matches!(kind, "variable_declaration" | "assignment_statement"),
        // Circom: the signal-assignment idiom (`a <== expr;`) is
        // syntactically an `assignment_expression` whose operator is
        // `<==` / `==>` / `<--` / `-->`.  Also recognise the inline
        // `signal_declaration_statement` form
        // (`signal x <== expr;`) per spec §7.2 (M23 Circom row).
        Lang::Circom => matches!(
            kind,
            "assignment_expression" | "signal_declaration_statement"
        ),
    }
}

/// Extract `(lhs, rhs, lhs_is_destructuring)` from an assignment node.
///
/// Tree-sitter exposes named child accessors (`child_by_field_name`)
/// for most grammars; we prefer those over positional access because
/// the field names are stable across minor grammar versions even when
/// child ordering changes.
fn split_assignment(node: Node<'_>, lang: Lang) -> Option<(Node<'_>, Node<'_>, bool)> {
    match lang {
        // GDScript is normalised to Python-shaped assignments, so the
        // Python splitter applies unchanged.
        Lang::Python | Lang::GDScript => split_python(node),
        Lang::Ruby => split_ruby(node),
        Lang::JavaScript => split_javascript(node),
        Lang::C | Lang::Cpp => split_c_like(node),
        // Cairo / Sway tree-sitter grammars expose the same
        // `pattern` + `value` field-name pair as Rust's
        // `let_declaration`, so reuse the Rust splitter unchanged
        // per spec §7.2 (M23 Cairo / Sway rows).
        Lang::Rust | Lang::Cairo | Lang::Sway => split_rust(node),
        Lang::Nim => split_nim(node),
        Lang::Go => split_go(node),
        Lang::Aiken => split_aiken(node),
        Lang::Leo => split_leo(node),
        Lang::Circom => split_circom(node),
    }
}

// --- Per-language splitters -------------------------------------------------

fn split_python(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "assignment" | "augmented_assignment" => {
            let lhs = node.child_by_field_name("left")?;
            let rhs = node.child_by_field_name("right")?;
            Some((lhs, rhs, python_target_is_destructuring(lhs)))
        }
        // Walrus operator `(x := expr)` (PEP 572). Treated as an
        // assignment expression by tree-sitter-python.
        "named_expression" => {
            let lhs = node.child_by_field_name("name")?;
            let rhs = node.child_by_field_name("value")?;
            Some((lhs, rhs, false))
        }
        _ => None,
    }
}

/// Whether a Python assignment or loop target unpacks into several names
/// (`a, b`, `(a, b)`, `[a, b]`) rather than binding one.
fn python_target_is_destructuring(target: Node<'_>) -> bool {
    matches!(
        target.kind(),
        "pattern_list" | "tuple_pattern" | "list_pattern"
    )
}

fn split_ruby(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "assignment" | "operator_assignment" => {
            let lhs = node.child_by_field_name("left")?;
            let rhs = node.child_by_field_name("right")?;
            let destructuring = matches!(lhs.kind(), "left_assignment_list");
            Some((lhs, rhs, destructuring))
        }
        _ => None,
    }
}

fn split_javascript(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "variable_declarator" => {
            let lhs = node.child_by_field_name("name")?;
            let rhs = node.child_by_field_name("value")?;
            let destructuring = matches!(lhs.kind(), "array_pattern" | "object_pattern");
            Some((lhs, rhs, destructuring))
        }
        "assignment_expression" | "augmented_assignment_expression" => {
            let lhs = node.child_by_field_name("left")?;
            let rhs = node.child_by_field_name("right")?;
            let destructuring = matches!(lhs.kind(), "array_pattern" | "object_pattern");
            Some((lhs, rhs, destructuring))
        }
        _ => None,
    }
}

fn split_c_like(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "init_declarator" => {
            let lhs = node.child_by_field_name("declarator")?;
            let rhs = node.child_by_field_name("value")?;
            Some((lhs, rhs, false))
        }
        "assignment_expression" => {
            let lhs = node.child_by_field_name("left")?;
            let rhs = node.child_by_field_name("right")?;
            Some((lhs, rhs, false))
        }
        "declaration" => {
            // C `declaration` wraps zero or more `init_declarator`
            // children; pick the first one that itself has a value.
            let mut cursor = node.walk();
            for child in node.children(&mut cursor) {
                if child.kind() == "init_declarator" {
                    return split_c_like(child);
                }
            }
            None
        }
        _ => None,
    }
}

fn split_rust(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "let_declaration" => {
            let lhs = node.child_by_field_name("pattern")?;
            let rhs = node.child_by_field_name("value")?;
            let destructuring = matches!(
                lhs.kind(),
                "tuple_pattern" | "tuple_struct_pattern" | "struct_pattern" | "slice_pattern"
            );
            Some((lhs, rhs, destructuring))
        }
        "assignment_expression" | "compound_assignment_expr" => {
            let lhs = node.child_by_field_name("left")?;
            let rhs = node.child_by_field_name("right")?;
            Some((lhs, rhs, false))
        }
        _ => None,
    }
}

fn split_nim(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "assignment_stmt" => {
            // tree-sitter-nim emits two `expression` children for
            // `lhs = rhs`. The actual identifier is buried under a
            // deep chain of precedence-encoding nodes, but that's
            // fine — the classifier uses the entire expression text
            // for identifier comparisons.
            let mut cursor = node.walk();
            let exprs: Vec<Node<'_>> = node
                .named_children(&mut cursor)
                .filter(|c| c.kind() == "expression")
                .collect();
            if exprs.len() < 2 {
                return None;
            }
            Some((exprs[0], exprs[1], false))
        }
        "decl_def" => {
            // `let b = a` produces a `decl_def` with an
            // `exported_symbol` (the bound name) followed by an
            // `expression` (the value). Type annotations and other
            // metadata may appear between them.
            let mut cursor = node.walk();
            let mut name: Option<Node<'_>> = None;
            let mut value: Option<Node<'_>> = None;
            for child in node.named_children(&mut cursor) {
                match child.kind() {
                    "exported_symbol" | "symbol" | "identifier" if name.is_none() => {
                        name = Some(child);
                    }
                    "expression" => value = Some(child),
                    _ => {}
                }
            }
            Some((name?, value?, false))
        }
        _ => None,
    }
}

fn split_go(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "short_var_declaration" => {
            let lhs = node.child_by_field_name("left")?;
            let rhs = node.child_by_field_name("right")?;
            // `a, err := foo()` is destructuring in Go terms.
            let destructuring = lhs.kind() == "expression_list" && lhs.named_child_count() > 1;
            Some((lhs, rhs, destructuring))
        }
        "assignment_statement" => {
            let lhs = node.child_by_field_name("left")?;
            let rhs = node.child_by_field_name("right")?;
            let destructuring = lhs.kind() == "expression_list" && lhs.named_child_count() > 1;
            Some((lhs, rhs, destructuring))
        }
        "var_spec" | "const_spec" => {
            let lhs = node.child_by_field_name("name")?;
            let rhs = node.child_by_field_name("value")?;
            Some((lhs, rhs, false))
        }
        "var_declaration" => {
            let mut cursor = node.walk();
            for child in node.children(&mut cursor) {
                if child.kind() == "var_spec" {
                    return split_go(child);
                }
            }
            None
        }
        _ => None,
    }
}

/// Aiken splitter.
///
/// tree-sitter-aiken renders `let x = expr` as a `let_assignment` node
/// whose named children are: the LHS pattern (`identifier` /
/// `discard` / `match_pattern` / collection-pattern) optionally
/// followed by a `type_definition`, then the RHS `expression`.  No
/// `left`/`right` field names are exposed, so we walk the named
/// children positionally and pick the first identifier-or-pattern as
/// the LHS and the first `expression` after it as the RHS.
///
/// Spec §7.2 M23 Aiken row: bare-name copies classify as
/// `TrivialCopy`; pipeline `|>` falls back to the universal table's
/// computational shape.
fn split_aiken(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    if node.kind() != "let_assignment" {
        return None;
    }
    let mut cursor = node.walk();
    let mut lhs: Option<Node<'_>> = None;
    let mut rhs: Option<Node<'_>> = None;
    let mut destructuring = false;
    for child in node.named_children(&mut cursor) {
        match child.kind() {
            // Type annotation, ignored for splitting purposes.
            "type_definition" => continue,
            // Pattern slots — the first one wins as the LHS target.
            "identifier" | "discard" if lhs.is_none() => {
                lhs = Some(child);
            }
            "match_pattern" | "list" | "tuple" | "pair" if lhs.is_none() => {
                lhs = Some(child);
                destructuring = true;
            }
            // Anything else after we already have an LHS is the RHS.
            "expression" if lhs.is_some() && rhs.is_none() => {
                rhs = Some(child);
            }
            // Conservative fallback: if no `expression` wrapper is
            // present (grammar churn safety), take the last named
            // child that isn't the LHS.
            _ if lhs.is_some() && rhs.is_none() => {
                rhs = Some(child);
            }
            _ => {}
        }
    }
    Some((lhs?, rhs?, destructuring))
}

/// Leo splitter.
///
/// tree-sitter-leo encodes `let x: T = expr;` as a
/// `variable_declaration` whose named children include the binding
/// identifier (`identifier` / `_identifier_or_identifiers`), the
/// `type` annotation, and an `expression` node for the RHS.
/// Reassignments come through as `assignment_statement` with
/// positional children (LHS expression, `=`, RHS expression).
///
/// Spec §7.2 M23 Leo row: bare-name copies classify as
/// `TrivialCopy`; record-/circuit-field writes fall under the
/// FieldAccess row of the universal table.
fn split_leo(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "variable_declaration" => {
            let mut cursor = node.walk();
            let mut lhs: Option<Node<'_>> = None;
            let mut rhs: Option<Node<'_>> = None;
            for child in node.named_children(&mut cursor) {
                match child.kind() {
                    "type" => continue,
                    "identifier" | "_identifier_or_identifiers" if lhs.is_none() => {
                        lhs = Some(child);
                    }
                    _ if lhs.is_some() && rhs.is_none() => {
                        rhs = Some(child);
                    }
                    _ => {}
                }
            }
            Some((lhs?, rhs?, false))
        }
        "assignment_statement" => {
            // Positional children: LHS expression, RHS expression.
            // `=` and `;` are unnamed tokens.
            let mut cursor = node.walk();
            let named: Vec<Node<'_>> = node.named_children(&mut cursor).collect();
            if named.len() < 2 {
                return None;
            }
            Some((named[0], named[named.len() - 1], false))
        }
        _ => None,
    }
}

/// Circom splitter.
///
/// tree-sitter-circom encodes constraint / signal assignments as
/// `assignment_expression` nodes whose `_expression`-typed children
/// flank one of the operators `<==`, `==>`, `<--`, `-->`, `=`, `+=`,
/// etc.  The fields are positional (no `left`/`right` field names),
/// so we walk the named children and take the first as the LHS and
/// the last as the RHS.
///
/// `signal_declaration_statement` is the inline form
/// (`signal x <== expr;`) — handled separately because the LHS lives
/// in the `name` field and the RHS in the `value` field.
///
/// Spec §7.2 M23 Circom row: `a <== expr;` classifies identically to
/// `a = expr;` in the universal table — bare-name copies become
/// `TrivialCopy`, integer literals become `Literal`, binary
/// expressions become `Computational`.  The `==>` and `<--` forms
/// follow the same shape with the LHS / RHS swapped where applicable.
fn split_circom(node: Node<'_>) -> Option<(Node<'_>, Node<'_>, bool)> {
    match node.kind() {
        "assignment_expression" => {
            let mut cursor = node.walk();
            let named: Vec<Node<'_>> = node.named_children(&mut cursor).collect();
            if named.len() < 2 {
                return None;
            }
            // Detect the direction of the signal-assignment.  `==>`
            // and `-->` flow rightward (LHS on the LEFT of the
            // operator is the source; the RHS is the target);
            // every other operator flows leftward.  We check the
            // operator token by walking the unnamed children.
            let direction = circom_arrow_direction(node);
            let (lhs_index, rhs_index) = match direction {
                CircomArrowDirection::Rightward => (named.len() - 1, 0),
                CircomArrowDirection::Leftward => (0, named.len() - 1),
            };
            Some((named[lhs_index], named[rhs_index], false))
        }
        "signal_declaration_statement" => {
            // Only treat the inline form `signal x <== expr;` as an
            // assignment; bare `signal x;` declarations have no value
            // and would otherwise hijack the locator search.  The
            // `value` field carries the RHS expression when present.
            let rhs = node.child_by_field_name("value")?;
            let lhs = node
                .child_by_field_name("name")
                .or_else(|| node.named_child(0))?;
            Some((lhs, rhs, false))
        }
        _ => None,
    }
}

/// Direction of a Circom assignment operator: leftward (`<==`, `<--`,
/// `=`, …) or rightward (`==>`, `-->`).  The classifier needs to
/// know which side of the operator carries the target identifier so
/// the `TrivialCopy` continuation points the right way.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CircomArrowDirection {
    Leftward,
    Rightward,
}

fn circom_arrow_direction(node: Node<'_>) -> CircomArrowDirection {
    let mut cursor = node.walk();
    for child in node.children(&mut cursor) {
        if child.is_named() {
            continue;
        }
        // The unnamed tokens are the operator characters.  We match
        // on the exact operator string here rather than the kind, so
        // tree-sitter-circom's anonymous-node naming convention
        // doesn't drift the matcher behind us.
        match child.kind() {
            "==>" | "-->" => return CircomArrowDirection::Rightward,
            _ => continue,
        }
    }
    CircomArrowDirection::Leftward
}
