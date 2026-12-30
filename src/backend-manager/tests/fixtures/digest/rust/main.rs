// Digest and Failure Path fixture: the report asks for key "d" where the
// data has "c", so mean gets an empty group and divides by zero.  The cause
// (the key list in main) is two calls away from the symptom (mean).
use std::collections::BTreeMap;
use std::time::{SystemTime, UNIX_EPOCH};

fn parse_row(line: &str) -> (String, i64) {
    let mut parts = line.split(',');
    let key = parts.next().unwrap().to_string();
    let value = parts.next().unwrap().parse().unwrap();
    (key, value)
}

fn split_by_key(rows: &[(String, i64)], keys: &[&str]) -> BTreeMap<String, Vec<i64>> {
    let mut groups: BTreeMap<String, Vec<i64>> = keys.iter().map(|k| (k.to_string(), Vec::new())).collect();
    for (k, v) in rows {
        if let Some(group) = groups.get_mut(k) {
            group.push(*v);
        }
    }
    groups
}

fn mean(values: &[i64]) -> i64 {
    let total: i64 = values.iter().sum();
    let n = values.len() as i64;
    total / n
}

fn main() {
    // The clock seam: a fixed time when DIGEST_FAKE_NOW is set.
    let now = std::env::var("DIGEST_FAKE_NOW")
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or_else(|| SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs());
    println!("report at {}", now / 60);
    let rows: Vec<(String, i64)> = "a,1\na,3\nb,4\nb,6\nc,7".lines().map(parse_row).collect();
    let keys = ["a", "b", "d"];
    let groups = split_by_key(&rows, &keys);
    for (k, values) in &groups {
        println!("{} {}", k, mean(values));
    }
}
