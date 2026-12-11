//! The operators of the tracepoint language.
//!
//! Each operator returns either a value or an *evaluation error*: a
//! `TypeKind::Error` value whose `msg` says what went wrong, which the
//! executor logs in place of the expression's result. An operator never
//! panics on its operands: a tracepoint expression is typed by the user and
//! evaluated against whatever values the recording holds, so a zero divisor
//! or a result too large for the evaluator is an answer to report, not a
//! defect. See [`IntegerOperator`] for the integer semantics.

use std::fmt::Display;

use codetracer_trace_types::{TypeKind, TypeRecord, TypeSpecificInfo};
use num_bigint::{BigInt, Sign};
use num_traits::{ToPrimitive, Zero};

use crate::value::{Type, Value, ValueRecordWithType};

fn simple_type_record(kind: TypeKind, lang_type: &str) -> TypeRecord {
    TypeRecord {
        kind,
        lang_type: lang_type.to_string(),
        specific_info: TypeSpecificInfo::None,
    }
}

fn bool_type_record() -> TypeRecord {
    simple_type_record(TypeKind::Bool, "bool")
}

fn bigint_from_parts(bytes: &[u8], negative: bool) -> BigInt {
    let sign = if negative { Sign::Minus } else { Sign::Plus };
    BigInt::from_bytes_be(sign, bytes)
}

fn valuerecord_from_bigint(value: BigInt, typ: &TypeRecord) -> ValueRecordWithType {
    let (sign, bytes) = value.to_bytes_be();
    let negative = sign == Sign::Minus;
    ValueRecordWithType::BigInt {
        b: bytes,
        negative,
        typ: typ.clone(),
    }
}

/// An evaluation error whose message is `msg`.
fn evaluation_error(eval_error_type: &Type, msg: impl Into<String>) -> Value {
    let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
    err_value.msg = msg.into();
    err_value
}

/// A binary integer operator of the tracepoint language.
///
/// # Integer semantics
///
/// An `Int` operand is a signed 64-bit integer (`i64`), whatever integer type
/// the traced program declared it with. The evaluator does not model each
/// traced language's integer widths or what that language does when a result
/// does not fit (C leaves signed overflow undefined, Rust panics in a debug
/// build, Go and Java wrap, Python and Ruby widen), so it does not pick one of
/// those behaviours either. An operation gives the exact mathematical result,
/// or, when an `i64` cannot hold it, an evaluation error naming the operation:
/// never a wrapped number that would read as the value of the expression.
/// The checked `i64` methods are used, so this holds in every build profile,
/// whatever its `overflow-checks` setting.
///
/// * `+`, `-`, `*` (and unary `-`, in [`operator_negation`]): an error when
///   the result does not fit, as in `9223372036854775807 + 1`.
/// * `/` truncates toward zero and `%` takes the sign of the dividend, as
///   Rust's integer operators do. A zero divisor is an error, and so are
///   `i64::MIN / -1`, whose quotient does not fit, and `i64::MIN % -1`, which
///   Rust (like C) defines through that same quotient.
/// * `BigInt` operands (and an `Int` combined with one) are exact at any
///   size: only a zero divisor is an error.
/// * `Float` operands follow IEEE 754: a division by zero gives an infinity
///   or NaN, as it does in the traced program, and is not an error.
///
/// The tracepoint language has no shift or bitwise operators: its grammar
/// does not parse them, and the executor reports an operator that has no
/// function as unimplemented.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IntegerOperator {
    Add,
    Subtract,
    Multiply,
    Divide,
    Remainder,
}

impl IntegerOperator {
    /// How the operator is written in a tracepoint expression.
    fn symbol(self) -> &'static str {
        match self {
            IntegerOperator::Add => "+",
            IntegerOperator::Subtract => "-",
            IntegerOperator::Multiply => "*",
            IntegerOperator::Divide => "/",
            IntegerOperator::Remainder => "%",
        }
    }

    /// Whether the right operand is a divisor, which must not be zero.
    fn divides(self) -> bool {
        matches!(self, IntegerOperator::Divide | IntegerOperator::Remainder)
    }

    /// The message of the evaluation error for `lhs <op> 0`.
    fn division_by_zero(self, lhs: impl Display) -> String {
        format!("division by zero: {lhs} {} 0", self.symbol())
    }
}

/// `lhs <op> rhs` on two `i64` operands, or the message of the evaluation
/// error that replaces a result an `i64` cannot hold (see [`IntegerOperator`]).
fn checked_i64(lhs: i64, op: IntegerOperator, rhs: i64) -> Result<i64, String> {
    if op.divides() && rhs == 0 {
        return Err(op.division_by_zero(lhs));
    }
    let result = match op {
        IntegerOperator::Add => lhs.checked_add(rhs),
        IntegerOperator::Subtract => lhs.checked_sub(rhs),
        IntegerOperator::Multiply => lhs.checked_mul(rhs),
        IntegerOperator::Divide => lhs.checked_div(rhs),
        IntegerOperator::Remainder => lhs.checked_rem(rhs),
    };
    result.ok_or_else(|| {
        format!(
            "integer overflow: {lhs} {} {rhs} does not fit in a 64-bit signed integer",
            op.symbol()
        )
    })
}

/// `lhs <op> rhs` on two `BigInt` operands, which is exact, so only a zero
/// divisor fails (`num_bigint` panics on one).
fn checked_bigint(lhs: BigInt, op: IntegerOperator, rhs: BigInt) -> Result<BigInt, String> {
    if op.divides() && rhs.is_zero() {
        return Err(op.division_by_zero(lhs));
    }
    Ok(match op {
        IntegerOperator::Add => lhs + rhs,
        IntegerOperator::Subtract => lhs - rhs,
        IntegerOperator::Multiply => lhs * rhs,
        IntegerOperator::Divide => lhs / rhs,
        IntegerOperator::Remainder => lhs % rhs,
    })
}

/// The `Int` value of a checked `i64` operation, typed `typ`, or its
/// evaluation error.
#[allow(clippy::result_large_err)]
fn int_value(
    result: Result<i64, String>,
    typ: TypeRecord,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    result
        .map(|i| ValueRecordWithType::Int { i, typ })
        .map_err(|msg| evaluation_error(eval_error_type, msg))
}

/// The `BigInt` value of a checked `BigInt` operation, typed `typ`, or its
/// evaluation error.
#[allow(clippy::result_large_err)]
fn bigint_value(
    result: Result<BigInt, String>,
    typ: &TypeRecord,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    result
        .map(|b| valuerecord_from_bigint(b, typ))
        .map_err(|msg| evaluation_error(eval_error_type, msg))
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_not(v: ValueRecordWithType, eval_error_type: &Type) -> Result<ValueRecordWithType, Value> {
    match v {
        ValueRecordWithType::Bool { b, typ } => Ok(ValueRecordWithType::Bool { b: !b, typ }),

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "Not received non-boolean value!".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_negation(v: ValueRecordWithType, eval_error_type: &Type) -> Result<ValueRecordWithType, Value> {
    match v {
        // `-i64::MIN` does not fit in an `i64` (see `IntegerOperator`).
        ValueRecordWithType::Int { i, typ } => match i.checked_neg() {
            Some(negated) => Ok(ValueRecordWithType::Int { i: negated, typ }),
            None => Err(evaluation_error(
                eval_error_type,
                format!("integer overflow: -({i}) does not fit in a 64-bit signed integer"),
            )),
        },

        ValueRecordWithType::Float { f, typ } => Ok(ValueRecordWithType::Float { f: -f, typ }),

        ValueRecordWithType::BigInt { b, negative, typ } => {
            let res = -bigint_from_parts(&b, negative);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "Unary - not defined for this value!".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_and(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    match (v1, v2) {
        (ValueRecordWithType::Bool { b: b1, typ }, ValueRecordWithType::Bool { b: b2, .. }) => {
            Ok(ValueRecordWithType::Bool { b: b1 && b2, typ })
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "Logic operator received non-boolean argument!".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_or(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    match (v1, v2) {
        (ValueRecordWithType::Bool { b: b1, typ }, ValueRecordWithType::Bool { b: b2, .. }) => {
            Ok(ValueRecordWithType::Bool { b: b1 || b2, typ })
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "Logic operator received non-boolean argument!".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_plus(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, typ }, ValueRecordWithType::Int { i: i2, .. }) => {
            int_value(checked_i64(i1, IntegerOperator::Add, i2), typ, eval_error_type)
        }

        (ValueRecordWithType::Float { f: f1, typ }, ValueRecordWithType::Float { f: f2, .. }) => {
            Ok(ValueRecordWithType::Float { f: f1 + f2, typ })
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, typ })
        | (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::Int { i, .. }) => {
            Ok(ValueRecordWithType::Float { f: i as f64 + f, typ })
        }

        (
            ValueRecordWithType::BigInt {
                b: b1,
                negative: n1,
                typ,
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => {
            let res = bigint_from_parts(&b1, n1) + bigint_from_parts(&b2, n2);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::BigInt { b, negative, typ }, ValueRecordWithType::Int { i, .. }) => {
            let res = bigint_from_parts(&b, negative) + BigInt::from(i);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, typ }) => {
            let res = BigInt::from(i) + bigint_from_parts(&b, negative);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, typ })
        | (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: b + f, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "+ not defined for these values".to_string();
                Err(err_value)
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "+ not defined for these values".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_minus(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, typ }, ValueRecordWithType::Int { i: i2, .. }) => {
            int_value(checked_i64(i1, IntegerOperator::Subtract, i2), typ, eval_error_type)
        }

        (ValueRecordWithType::Float { f: f1, typ }, ValueRecordWithType::Float { f: f2, .. }) => {
            Ok(ValueRecordWithType::Float { f: f1 - f2, typ })
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, typ }) => {
            Ok(ValueRecordWithType::Float { f: i as f64 - f, typ })
        }

        (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::Int { i, .. }) => {
            Ok(ValueRecordWithType::Float { f: f - i as f64, typ })
        }

        (
            ValueRecordWithType::BigInt {
                b: b1,
                negative: n1,
                typ,
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => {
            let res = bigint_from_parts(&b1, n1) - bigint_from_parts(&b2, n2);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::BigInt { b, negative, typ }, ValueRecordWithType::Int { i, .. }) => {
            let res = bigint_from_parts(&b, negative) - BigInt::from(i);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, typ }) => {
            let res = BigInt::from(i) - bigint_from_parts(&b, negative);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, typ }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: b - f, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "- not defined for these values".to_string();
                Err(err_value)
            }
        }

        (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: f - b, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "- not defined for these values".to_string();
                Err(err_value)
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "- not defined for these values".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_mult(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, typ }, ValueRecordWithType::Int { i: i2, .. }) => {
            int_value(checked_i64(i1, IntegerOperator::Multiply, i2), typ, eval_error_type)
        }

        (ValueRecordWithType::Float { f: f1, typ }, ValueRecordWithType::Float { f: f2, .. }) => {
            Ok(ValueRecordWithType::Float { f: f1 * f2, typ })
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, typ })
        | (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::Int { i, .. }) => {
            Ok(ValueRecordWithType::Float { f: i as f64 * f, typ })
        }

        (
            ValueRecordWithType::BigInt {
                b: b1,
                negative: n1,
                typ,
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => {
            let res = bigint_from_parts(&b1, n1) * bigint_from_parts(&b2, n2);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::BigInt { b, negative, typ }, ValueRecordWithType::Int { i, .. }) => {
            let res = bigint_from_parts(&b, negative) * BigInt::from(i);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, typ }) => {
            let res = BigInt::from(i) * bigint_from_parts(&b, negative);
            Ok(valuerecord_from_bigint(res, &typ))
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, typ })
        | (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: b * f, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "* not defined for these values".to_string();
                Err(err_value)
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "* not defined for these values".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_div(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, typ }, ValueRecordWithType::Int { i: i2, .. }) => {
            int_value(checked_i64(i1, IntegerOperator::Divide, i2), typ, eval_error_type)
        }

        (ValueRecordWithType::Float { f: f1, typ }, ValueRecordWithType::Float { f: f2, .. }) => {
            Ok(ValueRecordWithType::Float { f: f1 / f2, typ })
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, typ }) => {
            Ok(ValueRecordWithType::Float { f: i as f64 / f, typ })
        }

        (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::Int { i, .. }) => {
            Ok(ValueRecordWithType::Float { f: f / i as f64, typ })
        }

        (
            ValueRecordWithType::BigInt {
                b: b1,
                negative: n1,
                typ,
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => {
            let res = checked_bigint(
                bigint_from_parts(&b1, n1),
                IntegerOperator::Divide,
                bigint_from_parts(&b2, n2),
            );
            bigint_value(res, &typ, eval_error_type)
        }

        (ValueRecordWithType::BigInt { b, negative, typ }, ValueRecordWithType::Int { i, .. }) => {
            let res = checked_bigint(
                bigint_from_parts(&b, negative),
                IntegerOperator::Divide,
                BigInt::from(i),
            );
            bigint_value(res, &typ, eval_error_type)
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, typ }) => {
            let res = checked_bigint(
                BigInt::from(i),
                IntegerOperator::Divide,
                bigint_from_parts(&b, negative),
            );
            bigint_value(res, &typ, eval_error_type)
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, typ }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: b / f, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "/ not defined for these values".to_string();
                Err(err_value)
            }
        }

        (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: f / b, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "/ not defined for these values".to_string();
                Err(err_value)
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "/ not defined for these values".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_rem(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, typ }, ValueRecordWithType::Int { i: i2, .. }) => {
            int_value(checked_i64(i1, IntegerOperator::Remainder, i2), typ, eval_error_type)
        }

        (ValueRecordWithType::Float { f: f1, typ }, ValueRecordWithType::Float { f: f2, .. }) => {
            Ok(ValueRecordWithType::Float { f: f1 % f2, typ })
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, typ }) => {
            Ok(ValueRecordWithType::Float { f: i as f64 % f, typ })
        }

        (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::Int { i, .. }) => {
            Ok(ValueRecordWithType::Float { f: f % i as f64, typ })
        }

        (
            ValueRecordWithType::BigInt {
                b: b1,
                negative: n1,
                typ,
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => {
            let res = checked_bigint(
                bigint_from_parts(&b1, n1),
                IntegerOperator::Remainder,
                bigint_from_parts(&b2, n2),
            );
            bigint_value(res, &typ, eval_error_type)
        }

        (ValueRecordWithType::BigInt { b, negative, typ }, ValueRecordWithType::Int { i, .. }) => {
            let res = checked_bigint(
                bigint_from_parts(&b, negative),
                IntegerOperator::Remainder,
                BigInt::from(i),
            );
            bigint_value(res, &typ, eval_error_type)
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, typ }) => {
            let res = checked_bigint(
                BigInt::from(i),
                IntegerOperator::Remainder,
                bigint_from_parts(&b, negative),
            );
            bigint_value(res, &typ, eval_error_type)
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, typ }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: b % f, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "% not defined for these values".to_string();
                Err(err_value)
            }
        }

        (ValueRecordWithType::Float { f, typ }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                Ok(ValueRecordWithType::Float { f: f % b, typ })
            } else {
                let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
                err_value.msg = "% not defined for these values".to_string();
                Err(err_value)
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "% not defined for these values".to_string();
            Err(err_value)
        }
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_equal(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    _eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    let res = match (v1, v2) {
        (ValueRecordWithType::Bool { b: b1, .. }, ValueRecordWithType::Bool { b: b2, .. }) => b1 == b2,

        (ValueRecordWithType::Int { i: i1, .. }, ValueRecordWithType::Int { i: i2, .. }) => i1 == i2,

        (
            ValueRecordWithType::BigInt {
                b: b1, negative: n1, ..
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => bigint_from_parts(&b1, n1) == bigint_from_parts(&b2, n2),

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Int { i, .. }) => {
            bigint_from_parts(&b, negative) == BigInt::from(i)
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            BigInt::from(i) == bigint_from_parts(&b, negative)
        }

        (ValueRecordWithType::String { text: s1, .. }, ValueRecordWithType::String { text: s2, .. }) => s1 == s2,

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, .. }) => (i as f64) == f,

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::Int { i, .. }) => f == i as f64,

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, .. })
        | (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                b == f
            } else {
                false
            }
        }

        (ValueRecordWithType::Float { f: f1, .. }, ValueRecordWithType::Float { f: f2, .. }) => f1 == f2,

        _ => {
            // TODO: discuss if error or false on different types. Maybe change the behaviour based on the targeted language?
            false
        }
    };

    Ok(ValueRecordWithType::Bool {
        b: res,
        typ: bool_type_record(),
    })
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_not_equal(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    let equal_check = operator_equal(v1, v2, eval_error_type);
    if let Ok(ValueRecordWithType::Bool { b: res, .. }) = equal_check {
        Ok(ValueRecordWithType::Bool {
            b: !res,
            typ: bool_type_record(),
        })
    } else {
        equal_check
    }
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_less(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    let res = match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, .. }, ValueRecordWithType::Int { i: i2, .. }) => i1 < i2,

        (ValueRecordWithType::Float { f: f1, .. }, ValueRecordWithType::Float { f: f2, .. }) => f1 < f2,

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, .. }) => (i as f64) < f,

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::Int { i, .. }) => f < i as f64,

        (
            ValueRecordWithType::BigInt {
                b: b1, negative: n1, ..
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => bigint_from_parts(&b1, n1) < bigint_from_parts(&b2, n2),

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Int { i, .. }) => {
            bigint_from_parts(&b, negative) < BigInt::from(i)
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            BigInt::from(i) < bigint_from_parts(&b, negative)
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                b < f
            } else {
                false
            }
        }

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                f < b
            } else {
                false
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "< not defined for these values".to_string();
            return Err(err_value);
        }
    };

    Ok(ValueRecordWithType::Bool {
        b: res,
        typ: bool_type_record(),
    })
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_less_equal(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    let res = match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, .. }, ValueRecordWithType::Int { i: i2, .. }) => i1 <= i2,

        (ValueRecordWithType::Float { f: f1, .. }, ValueRecordWithType::Float { f: f2, .. }) => f1 <= f2,

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, .. }) => (i as f64) <= f,

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::Int { i, .. }) => f <= i as f64,

        (
            ValueRecordWithType::BigInt {
                b: b1, negative: n1, ..
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => bigint_from_parts(&b1, n1) <= bigint_from_parts(&b2, n2),

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Int { i, .. }) => {
            bigint_from_parts(&b, negative) <= BigInt::from(i)
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            BigInt::from(i) <= bigint_from_parts(&b, negative)
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                b <= f
            } else {
                false
            }
        }

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                f <= b
            } else {
                false
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "<= not defined for these values".to_string();
            return Err(err_value);
        }
    };

    Ok(ValueRecordWithType::Bool {
        b: res,
        typ: bool_type_record(),
    })
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_greater(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    let res = match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, .. }, ValueRecordWithType::Int { i: i2, .. }) => i1 > i2,

        (ValueRecordWithType::Float { f: f1, .. }, ValueRecordWithType::Float { f: f2, .. }) => f1 > f2,

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, .. }) => (i as f64) > f,

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::Int { i, .. }) => f > i as f64,

        (
            ValueRecordWithType::BigInt {
                b: b1, negative: n1, ..
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => bigint_from_parts(&b1, n1) > bigint_from_parts(&b2, n2),

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Int { i, .. }) => {
            bigint_from_parts(&b, negative) > BigInt::from(i)
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            BigInt::from(i) > bigint_from_parts(&b, negative)
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                b > f
            } else {
                false
            }
        }

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                f > b
            } else {
                false
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = "> not defined for these values".to_string();
            return Err(err_value);
        }
    };

    Ok(ValueRecordWithType::Bool {
        b: res,
        typ: bool_type_record(),
    })
}

// TODO: eventually reuse Error case in ValueRecord
#[allow(clippy::result_large_err)]
pub fn operator_greater_equal(
    v1: ValueRecordWithType,
    v2: ValueRecordWithType,
    eval_error_type: &Type,
) -> Result<ValueRecordWithType, Value> {
    let res = match (v1, v2) {
        (ValueRecordWithType::Int { i: i1, .. }, ValueRecordWithType::Int { i: i2, .. }) => i1 >= i2,

        (ValueRecordWithType::Float { f: f1, .. }, ValueRecordWithType::Float { f: f2, .. }) => f1 >= f2,

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::Float { f, .. }) => (i as f64) >= f,

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::Int { i, .. }) => f >= i as f64,

        (
            ValueRecordWithType::BigInt {
                b: b1, negative: n1, ..
            },
            ValueRecordWithType::BigInt {
                b: b2, negative: n2, ..
            },
        ) => bigint_from_parts(&b1, n1) >= bigint_from_parts(&b2, n2),

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Int { i, .. }) => {
            bigint_from_parts(&b, negative) >= BigInt::from(i)
        }

        (ValueRecordWithType::Int { i, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            BigInt::from(i) >= bigint_from_parts(&b, negative)
        }

        (ValueRecordWithType::BigInt { b, negative, .. }, ValueRecordWithType::Float { f, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                b >= f
            } else {
                false
            }
        }

        (ValueRecordWithType::Float { f, .. }, ValueRecordWithType::BigInt { b, negative, .. }) => {
            if let Some(b) = bigint_from_parts(&b, negative).to_f64() {
                f >= b
            } else {
                false
            }
        }

        _ => {
            let mut err_value = Value::new(TypeKind::Error, eval_error_type.clone());
            err_value.msg = ">= not defined for these values".to_string();
            return Err(err_value);
        }
    };

    Ok(ValueRecordWithType::Bool {
        b: res,
        typ: bool_type_record(),
    })
}

#[cfg(test)]
#[allow(clippy::panic)]
mod tests {
    //! The operators on the operands that have no ordinary result: each one
    //! must come back as an evaluation error (never a panic, never a wrapped
    //! number), with the in-range cases next to them as the control.

    use super::*;

    fn eval_error_type() -> Type {
        Type::new(TypeKind::Error, "TracepointEvaluationError")
    }

    fn int(i: i64) -> ValueRecordWithType {
        ValueRecordWithType::Int {
            i,
            typ: simple_type_record(TypeKind::Int, "int"),
        }
    }

    fn big(value: i128) -> ValueRecordWithType {
        valuerecord_from_bigint(BigInt::from(value), &simple_type_record(TypeKind::Int, "BigInt"))
    }

    fn float(f: f64) -> ValueRecordWithType {
        ValueRecordWithType::Float {
            f,
            typ: simple_type_record(TypeKind::Float, "float"),
        }
    }

    type Binary = fn(ValueRecordWithType, ValueRecordWithType, &Type) -> Result<ValueRecordWithType, Value>;

    /// The `i64` result of `op(lhs, rhs)`, which must be an `Int`.
    fn int_result(op: Binary, lhs: ValueRecordWithType, rhs: ValueRecordWithType) -> i64 {
        match op(lhs, rhs, &eval_error_type()) {
            Ok(ValueRecordWithType::Int { i, .. }) => i,
            other => panic!("expected an Int result, got {other:?}"),
        }
    }

    /// The message of the evaluation error `result` must be.
    fn error_message(result: Result<ValueRecordWithType, Value>) -> String {
        match result {
            Err(value) => {
                assert_eq!(value.kind, TypeKind::Error, "an evaluation error has the Error kind");
                assert_eq!(value.typ.lang_type, "TracepointEvaluationError");
                value.msg
            }
            Ok(value) => panic!("expected an evaluation error, got the value {value:?}"),
        }
    }

    fn binary_error(op: Binary, lhs: ValueRecordWithType, rhs: ValueRecordWithType) -> String {
        error_message(op(lhs, rhs, &eval_error_type()))
    }

    #[test]
    fn division_and_remainder_by_zero_are_evaluation_errors() {
        assert_eq!(binary_error(operator_div, int(7), int(0)), "division by zero: 7 / 0");
        assert_eq!(binary_error(operator_rem, int(7), int(0)), "division by zero: 7 % 0");
        assert_eq!(binary_error(operator_div, int(0), int(0)), "division by zero: 0 / 0");
        assert_eq!(
            binary_error(operator_rem, int(i64::MIN), int(0)),
            "division by zero: -9223372036854775808 % 0"
        );
    }

    #[test]
    fn min_divided_by_minus_one_is_an_overflow_error() {
        assert_eq!(
            binary_error(operator_div, int(i64::MIN), int(-1)),
            "integer overflow: -9223372036854775808 / -1 does not fit in a 64-bit signed integer"
        );
        assert_eq!(
            binary_error(operator_rem, int(i64::MIN), int(-1)),
            "integer overflow: -9223372036854775808 % -1 does not fit in a 64-bit signed integer"
        );
    }

    #[test]
    fn results_an_i64_cannot_hold_are_overflow_errors() {
        assert_eq!(
            binary_error(operator_plus, int(i64::MAX), int(1)),
            "integer overflow: 9223372036854775807 + 1 does not fit in a 64-bit signed integer"
        );
        assert_eq!(
            binary_error(operator_mult, int(i64::MAX), int(2)),
            "integer overflow: 9223372036854775807 * 2 does not fit in a 64-bit signed integer"
        );
        assert_eq!(
            binary_error(operator_minus, int(i64::MIN), int(1)),
            "integer overflow: -9223372036854775808 - 1 does not fit in a 64-bit signed integer"
        );
        assert_eq!(
            binary_error(operator_mult, int(i64::MIN), int(-1)),
            "integer overflow: -9223372036854775808 * -1 does not fit in a 64-bit signed integer"
        );
        assert_eq!(
            error_message(operator_negation(int(i64::MIN), &eval_error_type())),
            "integer overflow: -(-9223372036854775808) does not fit in a 64-bit signed integer"
        );
    }

    /// The control: every operator still computes what it did, up to the
    /// edges of the `i64` range.
    #[test]
    fn in_range_integer_arithmetic_is_exact() {
        assert_eq!(int_result(operator_plus, int(i64::MAX - 1), int(1)), i64::MAX);
        assert_eq!(int_result(operator_minus, int(i64::MIN + 1), int(1)), i64::MIN);
        assert_eq!(int_result(operator_mult, int(-3), int(7)), -21);
        assert_eq!(int_result(operator_div, int(7), int(2)), 3);
        assert_eq!(
            int_result(operator_div, int(-7), int(2)),
            -3,
            "`/` truncates toward zero"
        );
        assert_eq!(
            int_result(operator_rem, int(-7), int(2)),
            -1,
            "`%` takes the dividend's sign"
        );
        assert_eq!(int_result(operator_div, int(i64::MIN), int(1)), i64::MIN);
        assert_eq!(int_result(operator_rem, int(i64::MAX), int(-1)), 0);
        match operator_negation(int(i64::MAX), &eval_error_type()) {
            Ok(ValueRecordWithType::Int { i, .. }) => assert_eq!(i, -i64::MAX),
            other => panic!("-i64::MAX must be an Int, got {other:?}"),
        }
    }

    /// A `BigInt` never overflows, but `num_bigint` panics on a zero divisor,
    /// whichever side the `BigInt` is on.
    #[test]
    fn bigint_division_and_remainder_by_zero_are_evaluation_errors() {
        let cases: [(Binary, ValueRecordWithType, ValueRecordWithType, &str); 6] = [
            (operator_div, big(5), big(0), "division by zero: 5 / 0"),
            (operator_rem, big(5), big(0), "division by zero: 5 % 0"),
            (operator_div, big(-5), int(0), "division by zero: -5 / 0"),
            (operator_rem, big(-5), int(0), "division by zero: -5 % 0"),
            (operator_div, int(5), big(0), "division by zero: 5 / 0"),
            (operator_rem, int(5), big(0), "division by zero: 5 % 0"),
        ];
        for (op, lhs, rhs, expected) in cases {
            assert_eq!(binary_error(op, lhs, rhs), expected);
        }
    }

    /// The control for `BigInt`: exact beyond the `i64` range.
    #[test]
    fn bigint_arithmetic_is_exact_beyond_i64() {
        let beyond = i128::from(i64::MAX) * 4;
        let expect_big = |result: Result<ValueRecordWithType, Value>, expected: i128| match result {
            Ok(ValueRecordWithType::BigInt { b, negative, .. }) => {
                assert_eq!(bigint_from_parts(&b, negative), BigInt::from(expected));
            }
            other => panic!("expected the BigInt {expected}, got {other:?}"),
        };
        expect_big(operator_div(big(beyond), int(-2), &eval_error_type()), beyond / -2);
        expect_big(
            operator_rem(big(beyond + 3), big(4), &eval_error_type()),
            (beyond + 3) % 4,
        );
        expect_big(
            operator_plus(big(beyond), int(i64::MAX), &eval_error_type()),
            beyond + i128::from(i64::MAX),
        );
    }

    /// `Float` division follows IEEE 754, as in the traced program: not an
    /// error, and not a panic.
    #[test]
    fn float_division_by_zero_follows_ieee_754() {
        match operator_div(float(1.0), int(0), &eval_error_type()) {
            Ok(ValueRecordWithType::Float { f, .. }) => assert_eq!(f, f64::INFINITY),
            other => panic!("1.0 / 0 must be +inf, got {other:?}"),
        }
        match operator_rem(int(1), float(0.0), &eval_error_type()) {
            Ok(ValueRecordWithType::Float { f, .. }) => assert!(f.is_nan()),
            other => panic!("1 % 0.0 must be NaN, got {other:?}"),
        }
    }
}
