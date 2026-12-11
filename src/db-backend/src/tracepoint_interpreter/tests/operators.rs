//! The operators of the tracepoint language, per the "Comparison" and
//! "Arithmetic operations" sections of `docs/book/src/usage_guide/tracepoints.md`.
//!
//! Besides Int and Float, a recorder can hand the interpreter an integer too
//! wide for `i64` (a `BigInt` value, e.g. a `u128` local). It is shown as an
//! Int, so it behaves as one: it computes exactly with Ints and other BigInts,
//! mixes with Floats like an Int does, and compares by value with both. The
//! scripted session holds `big` = 10^20, `neg_big` = -10^20 and `big7` = 7 as
//! BigInts, next to the Ints `a` = 7, `b` = 3, `minus_two` = -2 and the Floats
//! `x` = 2.5, `half` = 0.5.

use super::scripted_session::check_table;

#[test]
fn arithmetic_matches_the_documented_table() {
    check_table(&[
        ("2 + 3", "Int(5)"),
        ("2 + 3.0", "Float(5)"),
        ("2.2 + 3.3", "Float(5.5)"),
        ("2 - 3", "Int(-1)"),
        ("2 - 3.0", "Float(-1)"),
        ("2.2 - 3.3", "Float(-1.0999999999999996)"),
        ("2 * 3", "Int(6)"),
        ("2 * 3.0", "Float(6)"),
        ("2.2 * 3.3", "Float(7.26)"),
        ("7 / 3", "Int(2)"),
        ("7 / 3.0", "Float(2.3333333333333335)"),
        ("7.7 / 3.3", "Float(2.3333333333333335)"),
        ("7 % 3", "Int(1)"),
        ("7 % 3.0", "Float(1)"),
        ("7.7 % 3.3", "Float(1.1000000000000005)"),
        // "for `/` the result is rounded toward 0"
        ("a / minus_two", "Int(-3)"),
        ("a % minus_two", "Int(1)"),
    ]);
}

#[test]
fn addition_and_multiplication_work_for_every_numeric_pair() {
    check_table(&[
        ("a + b", "Int(10)"),
        ("x + half", "Float(3)"),
        ("a + half", "Float(7.5)"),
        ("half + a", "Float(7.5)"),
        ("big + big", "Int(200000000000000000000)"),
        ("big + 7", "Int(100000000000000000007)"),
        ("7 + big", "Int(100000000000000000007)"),
        ("neg_big + big", "Int(0)"),
        ("big7 + half", "Float(7.5)"),
        ("half + big7", "Float(7.5)"),
        ("a * b", "Int(21)"),
        ("x * x", "Float(6.25)"),
        ("a * x", "Float(17.5)"),
        ("x * a", "Float(17.5)"),
        ("big * big7", "Int(700000000000000000000)"),
        ("big * 7", "Int(700000000000000000000)"),
        ("7 * big", "Int(700000000000000000000)"),
        ("neg_big * 2", "Int(-200000000000000000000)"),
        ("big7 * x", "Float(17.5)"),
        ("x * big7", "Float(17.5)"),
    ]);
}

#[test]
fn subtraction_division_and_remainder_keep_their_operand_order() {
    check_table(&[
        // Int, Int
        ("a - b", "Int(4)"),
        ("a / b", "Int(2)"),
        ("a % b", "Int(1)"),
        // Float, Float
        ("7.5 - x", "Float(5)"),
        ("7.5 / x", "Float(3)"),
        ("7.5 % x", "Float(0)"),
        // Int, Float
        ("a - half", "Float(6.5)"),
        ("a / half", "Float(14)"),
        ("a % x", "Float(2)"),
        // Float, Int
        ("x - a", "Float(-4.5)"),
        ("x / 2", "Float(1.25)"),
        ("x % 2", "Float(0.5)"),
        // BigInt, BigInt
        ("big - big7", "Int(99999999999999999993)"),
        ("big / big7", "Int(14285714285714285714)"),
        ("big % big7", "Int(2)"),
        // BigInt, Int
        ("big - 7", "Int(99999999999999999993)"),
        ("big / 7", "Int(14285714285714285714)"),
        ("big % 7", "Int(2)"),
        // Int, BigInt
        ("7 - big", "Int(-99999999999999999993)"),
        ("21 / big7", "Int(3)"),
        ("10 % big7", "Int(3)"),
        // BigInt, Float
        ("big7 - half", "Float(6.5)"),
        ("big7 / half", "Float(14)"),
        ("big7 % x", "Float(2)"),
        // Float, BigInt
        ("half - big7", "Float(-6.5)"),
        ("3.5 / big7", "Float(0.5)"),
        ("7.5 % big7", "Float(0.5)"),
    ]);
}

#[test]
fn unary_minus_negates_every_kind_of_number() {
    check_table(&[
        ("-a", "Int(-7)"),
        ("- 5", "Int(-5)"),
        ("-x", "Float(-2.5)"),
        ("-big", "Int(-100000000000000000000)"),
        ("-neg_big", "Int(100000000000000000000)"),
    ]);
}

#[test]
fn logic_operators_work_in_every_spelling() {
    check_table(&[
        ("!yes", "Bool(false)"),
        ("!no", "Bool(true)"),
        ("not yes", "Bool(false)"),
        ("не yes", "Bool(false)"),
        ("yes && yes", "Bool(true)"),
        ("yes && no", "Bool(false)"),
        ("yes and no", "Bool(false)"),
        ("yes и no", "Bool(false)"),
        ("no || no", "Bool(false)"),
        ("no || yes", "Bool(true)"),
        ("no or yes", "Bool(true)"),
        ("no или yes", "Bool(true)"),
    ]);
}

#[test]
fn comparisons_match_the_documented_table() {
    check_table(&[
        ("1 == 1", "Bool(true)"),
        ("1 != 1", "Bool(false)"),
        ("1 == 2", "Bool(false)"),
        ("1 != 2", "Bool(true)"),
        ("\"banana\" == \"banana\"", "Bool(true)"),
        ("\"banana\" != \"banana\"", "Bool(false)"),
        ("\"banana\" == \"apple\"", "Bool(false)"),
        ("\"banana\" != \"apple\"", "Bool(true)"),
        ("\"banana\" == 1", "Bool(false)"),
        ("\"banana\" != 1", "Bool(true)"),
        ("1.0 == 1", "Bool(true)"),
        ("1.0 != 1", "Bool(false)"),
        ("2.0 == 1", "Bool(false)"),
        ("2.0 != 1", "Bool(true)"),
        ("\"1\" == 1", "Bool(false)"),
        ("\"1\" != 1", "Bool(true)"),
        ("1 < 2", "Bool(true)"),
        ("1 <= 2", "Bool(true)"),
        ("1 > 2", "Bool(false)"),
        ("1 >= 2", "Bool(false)"),
        ("1 < 2.2", "Bool(true)"),
        ("1.1 <= 2", "Bool(true)"),
        ("1 > 2.2", "Bool(false)"),
        ("1.1 >= 2", "Bool(false)"),
        ("1 < \"2\"", "Error(< not defined for these values)"),
        ("\"0\" < 1", "Error(< not defined for these values)"),
        ("\"1\" >= \"2\"", "Error(>= not defined for these values)"),
    ]);
}

#[test]
fn equality_compares_values_across_numeric_types() {
    check_table(&[
        ("yes == yes", "Bool(true)"),
        ("yes == no", "Bool(false)"),
        ("a == 7", "Bool(true)"),
        ("s == \"hi\"", "Bool(true)"),
        ("x == 2.5", "Bool(true)"),
        ("7 == 7.0", "Bool(true)"),
        ("7.0 == 7", "Bool(true)"),
        ("big == big", "Bool(true)"),
        ("big == neg_big", "Bool(false)"),
        ("big7 == 7", "Bool(true)"),
        ("7 == big7", "Bool(true)"),
        ("big7 == 7.0", "Bool(true)"),
        ("7.0 == big7", "Bool(true)"),
        ("yes == 1", "Bool(false)"),
        ("a != 7", "Bool(false)"),
        ("big7 != 7", "Bool(false)"),
    ]);
}

/// Every ordering operator on two EQUAL operands, for every pair of numeric
/// types: `<` and `>` are false, `<=` and `>=` are true.
#[test]
fn ordering_of_equal_numbers_of_every_type_pair() {
    // a = 7 (Int), big7 = 7 (BigInt), 7.0 (Float)
    let pairs = [
        ("a", "a"),
        ("7.0", "7.0"),
        ("a", "7.0"),
        ("7.0", "a"),
        ("big7", "big7"),
        ("big7", "a"),
        ("a", "big7"),
        ("big7", "7.0"),
        ("7.0", "big7"),
    ];
    let mut rows = vec![];
    for (left, right) in pairs {
        for (op, holds) in [("<", false), ("<=", true), (">", false), (">=", true)] {
            rows.push((format!("{left} {op} {right}"), format!("Bool({holds})")));
        }
    }
    let rows: Vec<(&str, &str)> = rows.iter().map(|(e, v)| (e.as_str(), v.as_str())).collect();
    check_table(&rows);
}

#[test]
fn ordering_of_big_integers_follows_their_values() {
    check_table(&[
        ("neg_big < big", "Bool(true)"),
        ("big > a", "Bool(true)"),
        ("a < big", "Bool(true)"),
        ("neg_big <= a", "Bool(true)"),
        ("big >= 1.5", "Bool(true)"),
        ("neg_big > half", "Bool(false)"),
    ]);
}

#[test]
fn operators_refuse_operands_they_are_not_defined_for() {
    check_table(&[
        ("!1", "Error(Not received non-boolean value!)"),
        ("-s", "Error(Unary - not defined for this value!)"),
        ("1 && yes", "Error(Logic operator received non-boolean argument!)"),
        ("yes || 1", "Error(Logic operator received non-boolean argument!)"),
        ("s + 1", "Error(+ not defined for these values)"),
        ("s - 1", "Error(- not defined for these values)"),
        ("s * 2", "Error(* not defined for these values)"),
        ("s / 2", "Error(/ not defined for these values)"),
        ("s % 2", "Error(% not defined for these values)"),
        ("s < 1", "Error(< not defined for these values)"),
        ("s <= 1", "Error(<= not defined for these values)"),
        ("s > 1", "Error(> not defined for these values)"),
        ("s >= 1", "Error(>= not defined for these values)"),
        ("yes < no", "Error(< not defined for these values)"),
    ]);
}
