// The body of a CodeTracer MCP tool answer: the text after its first line,
// which is the server's reference for the call, `[codetracer call
// ct-<prefix>-<n>]` (CodeTracer-MCP-Server.md §5.6). Every test
// that reads an answer's text reads it through here, so each also checks that
// the answer carries its reference. Shared by `support/mcp_harness.rs`
// (through `include!`) and by test files that read answers directly.

/// `text` without its first line, panicking when that line is not a call
/// reference.
#[allow(dead_code)]
pub fn answer_body(text: &str) -> &str {
    let (first, rest) = text.split_once('\n').unwrap_or((text, ""));
    let reference = first
        .strip_prefix("[codetracer call ct-")
        .and_then(|r| r.strip_suffix(']'))
        .and_then(|r| r.split_once('-'));
    match reference {
        Some((prefix, number))
            if prefix.len() == 6
                && prefix
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(&b))
                && number.parse::<u64>().is_ok_and(|n| n > 0) =>
        {
            rest
        }
        _ => panic!("a tool answer's first line is not its call reference: {first:?}"),
    }
}
