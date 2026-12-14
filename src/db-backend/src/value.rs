use codetracer_trace_types::{Place, TypeKind, TypeRecord, TypeSpecificInfo};
use num_bigint::BigInt;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
// TODO? from types if needed use codetracer_trace_types::base64;

#[derive(Debug, Default, Clone, Serialize, Deserialize, PartialEq, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[serde(default)]
pub struct Value {
    pub kind: TypeKind,
    pub i: String,
    pub f: String,
    pub b: bool,
    pub c: String,
    pub text: String,
    pub c_text: String,
    pub elements: Vec<Value>,
    pub msg: String,
    pub r: String,
    pub address: String,
    pub ref_value: Option<Box<Value>>,
    pub is_mutable: bool,
    pub active_variant: String,
    pub active_variant_value: Option<Box<Value>>,
    pub typ: Type,
    /// True when this value is the answer to a user-entered watch
    /// expression rather than a recorded local.
    ///
    /// Serialises as `isWatch`, which is the field the Nim `Value` has
    /// declared (`common_types/language_features/value.nim`) and styled
    /// (`.value-watch`) since before any backend wrote it. Watches ride the
    /// `ct/load-locals` response, so this is what lets the State pane sort
    /// a watch row out of the locals list.
    pub is_watch: bool,
    /// Set when the locals budget (`value_budget`) cut this collection: its
    /// full length, of which `elements` carries the first ones; the rest are
    /// fetched with `ct/load-value-elements`. 0 when nothing was cut.
    ///
    /// Deliberately NOT `partiallyExpanded`: that field says the RECORDING is
    /// incomplete (drawn `..`), and a budget cut is a fact about the answer,
    /// not about the trace (`value_presentation/value_model.nim`, `partial`).
    pub elements_total: usize,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize, PartialEq, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[serde(default)]
pub struct Type {
    pub kind: TypeKind,
    pub lang_type: String,
    pub c_type: String,
    // pub elements: Vec<Type>,
    pub labels: Vec<String>,
    pub element_type: Option<Box<Type>>,
    pub member_types: Vec<Type>,
}

impl Value {
    pub fn new(kind: TypeKind, typ: Type) -> Value {
        Value {
            kind,
            typ,
            ..Default::default()
        }
    }
}

impl Type {
    pub fn new(kind: TypeKind, lang_type: &str) -> Type {
        Type {
            kind,
            lang_type: lang_type.to_string(),
            c_type: lang_type.to_string(),
            ..Default::default()
        }
    }
}

const BN254_PRIME_HEX: &str = "30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001";
const BN254_PROXIMITY_MAX_HEX: &str = "000000000000000000000000000000000000000000000000000000e8d4a51000";
const BN254_HEX_DIGITS: usize = 64;
const U64_MAX_HEX_DIGITS: usize = 16;

pub fn is_field_type_name(type_name: &str) -> bool {
    type_name == "Field" || type_name.ends_with("::Field")
}

fn unquoted_text(s: &str) -> &str {
    if s.len() >= 2 && s.starts_with('"') && s.ends_with('"') {
        &s[1..s.len() - 1]
    } else {
        s
    }
}

pub fn is_hex_literal_text(s: &str) -> bool {
    let body = unquoted_text(s);
    if body.len() < 3 {
        return false;
    }
    let bytes = body.as_bytes();
    if bytes[0] != b'0' || (bytes[1] != b'x' && bytes[1] != b'X') {
        return false;
    }
    bytes[2..].iter().all(|b| b.is_ascii_hexdigit())
}

fn hex_nibble_value(b: u8) -> u8 {
    match b {
        b'0'..=b'9' => b - b'0',
        b'a'..=b'f' => b - b'a' + 10,
        b'A'..=b'F' => b - b'A' + 10,
        _ => 0,
    }
}

fn nibble_to_hex_char(n: u8) -> char {
    if n < 10 {
        (b'0' + n) as char
    } else {
        (b'a' + (n - 10)) as char
    }
}

fn hex_digits_to_decimal(digits: &str) -> String {
    let mut dec: Vec<u8> = vec![0];
    for b in digits.bytes() {
        let mut carry = hex_nibble_value(b) as u16;
        for d in dec.iter_mut() {
            let sum = (*d as u16) * 16 + carry;
            *d = (sum % 10) as u8;
            carry = sum / 10;
        }
        while carry > 0 {
            dec.push((carry % 10) as u8);
            carry /= 10;
        }
    }
    while dec.len() > 1 && dec.last() == Some(&0) {
        dec.pop();
    }
    dec.iter().rev().map(|&d| (b'0' + d) as char).collect()
}

fn normalise_field_hex_parts(hex: &str) -> Option<(String, Option<String>)> {
    let body = unquoted_text(hex);
    if !is_hex_literal_text(body) {
        return None;
    }
    let lower = body[2..].to_ascii_lowercase();
    let trimmed = lower.trim_start_matches('0');
    let stripped = if trimmed.is_empty() {
        "0".to_string()
    } else {
        trimmed.to_string()
    };
    let padded64 = if stripped.len() <= BN254_HEX_DIGITS {
        Some(format!("{:0>width$}", stripped, width = BN254_HEX_DIGITS))
    } else {
        None
    };
    Some((stripped, padded64))
}

fn bn254_prime_proximity(padded64: &str) -> Option<String> {
    if padded64.len() != BN254_HEX_DIGITS || padded64 >= BN254_PRIME_HEX {
        return None;
    }
    let p_bytes = BN254_PRIME_HEX.as_bytes();
    let v_bytes = padded64.as_bytes();
    let mut diff = [0u8; BN254_HEX_DIGITS];
    let mut borrow: i16 = 0;
    for i in (0..BN254_HEX_DIGITS).rev() {
        let p_nib = hex_nibble_value(p_bytes[i]) as i16;
        let v_nib = hex_nibble_value(v_bytes[i]) as i16 + borrow;
        if p_nib >= v_nib {
            diff[i] = nibble_to_hex_char((p_nib - v_nib) as u8) as u8;
            borrow = 0;
        } else {
            diff[i] = nibble_to_hex_char((p_nib + 16 - v_nib) as u8) as u8;
            borrow = 1;
        }
    }
    if borrow != 0 {
        return None;
    }
    let diff_str = std::str::from_utf8(&diff).ok()?;
    if diff_str > BN254_PROXIMITY_MAX_HEX {
        return None;
    }
    let delta_hex = diff_str.trim_start_matches('0');
    if delta_hex.is_empty() {
        return None;
    }
    Some(hex_digits_to_decimal(delta_hex))
}

/// Format a Noir `Field` hex witness identically to `common/value_presentation/presenter.nim`:
/// - `0 < p - v <= 10^12`: `p - <delta> (0x<first4>…<last4>)`
/// - `<= 64-bit unsigned`: decimal (`10000`, `30`, `0`)
/// - Mid-range 256-bit elements: normalised hex (`0x…`)
pub fn format_noir_field(hex: &str) -> String {
    let Some((stripped, padded64)) = normalise_field_hex_parts(hex) else {
        return unquoted_text(hex).to_string();
    };
    if let Some(ref full) = padded64
        && let Some(delta_dec) = bn254_prime_proximity(full)
    {
        return format!("p - {} (0x{}…{})", delta_dec, &full[..4], &full[60..64]);
    }
    if stripped.len() <= U64_MAX_HEX_DIGITS {
        return hex_digits_to_decimal(&stripped);
    }
    format!("0x{}", stripped)
}

impl Value {
    fn list_repr(&self) -> String {
        let mut res: String = Default::default();
        for (i, element) in self.elements.iter().enumerate() {
            res += &element.text_repr();
            if i < self.elements.len() - 1 {
                res += ", "
            }
        }
        res
    }

    pub fn text_repr(&self) -> String {
        match self.kind {
            TypeKind::Int => self.i.to_string(),
            TypeKind::Float => self.f.to_string(),
            TypeKind::String => {
                if is_field_type_name(&self.typ.lang_type) && is_hex_literal_text(&self.text) {
                    format_noir_field(&self.text)
                } else {
                    format!("\"{}\"", self.text)
                }
            }
            TypeKind::CString => {
                format!("\"{}\"", self.c_text)
            }
            TypeKind::Char => {
                format!("'{}'", self.c)
            }
            TypeKind::Bool => {
                if self.b {
                    "true".to_string()
                } else {
                    "false".to_string()
                }
            }
            TypeKind::Seq => {
                let mut res: String = "[".to_string();
                res += &self.list_repr();
                res += "]";
                res.to_string()
            }
            TypeKind::Struct => {
                let mut res: String = "(".to_string();
                res += &self.list_repr();
                res += ")";
                res.to_string()
            }
            TypeKind::Raw => self.r.to_string(),
            TypeKind::Error => {
                format!("<error: {}>", self.msg)
            }
            TypeKind::None => "nil".to_string(),
            _ => {
                // TODO
                format!("{:?}", self)
            }
        }
    }
}
// TODO?

// #[derive(Debug, Default, Clone, Serialize, Deserialize)]
// #[serde(tag = "kind")]
// pub enum Value {
//   Int { i: i64 },
//   Float(f64),
//   Bool(bool),
//   String(std::string::String),
//   CString(std::string::String),
//   Char(char),
//   Error(std::string::String),
//   #[default]
//   Other
// }

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum ValueRecordWithType {
    Int {
        i: i64,
        typ: TypeRecord,
    },
    Float {
        f: f64,
        typ: TypeRecord,
    },
    Bool {
        b: bool,
        typ: TypeRecord,
    },
    String {
        text: String,
        typ: TypeRecord,
    },
    Sequence {
        /// The collection's true length when `elements` holds only its first
        /// elements: the worker loaded it with an element limit
        /// (`ReplayQuery::LoadValueLimited`). `None` when `elements` is all.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        len: Option<usize>,
        elements: Vec<ValueRecordWithType>,
        is_slice: bool,
        typ: TypeRecord,
    },
    Tuple {
        elements: Vec<ValueRecordWithType>,
        typ: TypeRecord,
    },
    Struct {
        field_values: Vec<ValueRecordWithType>,
        typ: TypeRecord, // (if TypeId: must point to), must be Type with STRUCT kind and TypeSpecificInfo::Struct
    },
    Variant {
        discriminator: String,              // TODO: eventually a more specific kind of value/type
        contents: Box<ValueRecordWithType>, // usually a Struct or a Tuple
        typ: TypeRecord,
    },
    // TODO: eventually add more pointer-like variants
    // or more fields (address?)
    Reference {
        dereferenced: Box<ValueRecordWithType>,
        address: u64,
        mutable: bool,
        typ: TypeRecord,
    },
    Raw {
        r: String,
        typ: TypeRecord,
    },
    Error {
        msg: String,
        typ: TypeRecord,
    },
    None {
        typ: TypeRecord,
    },
    Cell {
        place: Place,
    },
    BigInt {
        // TODO #[serde(with = "base64")]
        b: Vec<u8>, // Base64 encoded bytes of a big-endian unsigned integer
        negative: bool,
        typ: TypeRecord,
    },
    Char {
        c: char,
        typ: TypeRecord,
    },
}

impl ValueRecordWithType {
    /// Check if this value represents a "not found" or error state.
    /// This is used to determine when to try alternative name lookups (e.g., mangled names).
    pub fn is_not_found(&self) -> bool {
        match self {
            ValueRecordWithType::None { .. } => true,
            ValueRecordWithType::Error { .. } => true,
            // LLDB returns Raw with "<NONE>" when variable is not found
            ValueRecordWithType::Raw { r, .. } if r == "<NONE>" => true,
            _ => false,
        }
    }
}

pub fn to_ct_value(v: &ValueRecordWithType) -> Value {
    match v {
        ValueRecordWithType::Int { i, typ } => {
            let mut res = Value::new(TypeKind::Int, to_ct_type(typ));
            res.i = i.to_string();
            res
        }
        ValueRecordWithType::Float { f, typ } => {
            let mut res = Value::new(TypeKind::Float, to_ct_type(typ));
            res.f = f.to_string();
            res
        }
        ValueRecordWithType::String { text, typ } => {
            let mut res = Value::new(TypeKind::String, to_ct_type(typ));
            res.text = text.clone();
            res
        }
        ValueRecordWithType::Bool { b, typ } => {
            let mut res = Value::new(TypeKind::Bool, to_ct_type(typ));
            res.b = *b;
            res
        }
        ValueRecordWithType::Sequence {
            len,
            elements,
            typ,
            is_slice,
        } => {
            // TODO: is_slice should be in the type kind: SLICE?
            let ct_typ = if !is_slice {
                to_ct_type(typ)
            } else {
                Type::new(TypeKind::Slice, &typ.lang_type)
            };
            let mut res = Value::new(TypeKind::Seq, ct_typ);
            res.elements = elements.iter().map(to_ct_value).collect();
            if let Some(len) = len
                && *len > res.elements.len()
            {
                res.elements_total = *len;
            }
            res
        }
        ValueRecordWithType::Struct { field_values, typ } => {
            let mut res = Value::new(TypeKind::Struct, to_ct_type(typ));
            res.elements = field_values.iter().map(to_ct_value).collect();
            res
        }
        ValueRecordWithType::Tuple { elements, typ } => {
            let mut res = Value::new(TypeKind::Tuple, to_ct_type(typ));
            res.elements = elements.iter().map(to_ct_value).collect();
            res.typ.labels = elements
                .iter()
                .enumerate()
                .map(|(index, _)| format!("{index}"))
                .collect();
            res.typ.member_types = res.elements.iter().map(|value| value.typ.clone()).collect();
            res
        }
        ValueRecordWithType::Variant {
            discriminator,
            contents,
            typ,
        } => {
            let mut res = Value::new(TypeKind::Variant, Type::new(TypeKind::Variant, &typ.lang_type));
            res.active_variant = discriminator.to_string();
            res.active_variant_value = Some(Box::new(to_ct_value(contents)));
            res
        }
        ValueRecordWithType::Reference {
            dereferenced,
            address,
            mutable,
            typ,
        } => {
            let mut res = Value::new(TypeKind::Pointer, to_ct_type(typ));
            let dereferenced_value = to_ct_value(dereferenced);
            res.typ.element_type = Some(Box::new(dereferenced_value.typ.clone()));
            res.address = (*address).to_string();
            res.ref_value = Some(Box::new(dereferenced_value));
            res.is_mutable = *mutable;
            res
        }
        ValueRecordWithType::Raw { r, typ } => {
            let mut res = Value::new(TypeKind::Raw, to_ct_type(typ));
            res.r = r.clone();
            res
        }
        ValueRecordWithType::Error { msg, typ } => {
            let mut res = Value::new(TypeKind::Error, to_ct_type(typ));
            res.msg = msg.clone();
            res
        }
        ValueRecordWithType::None { typ } => Value::new(TypeKind::None, to_ct_type(typ)),
        ValueRecordWithType::Cell { .. } => {
            // supposed to map to place in value graph
            // TODO
            unimplemented!()
        }
        ValueRecordWithType::BigInt { b, negative, typ } => {
            let sign = if *negative {
                num_bigint::Sign::Minus
            } else {
                num_bigint::Sign::Plus
            };

            let num = BigInt::from_bytes_be(sign, b);

            let mut res = Value::new(TypeKind::Int, to_ct_type(typ));
            res.i = num.to_string();
            res
        }
        ValueRecordWithType::Char { c, typ } => {
            let mut res = Value::new(TypeKind::Char, to_ct_type(typ));
            res.c = c.to_string();
            res
        }
    }
}

pub fn to_ct_type(typ: &TypeRecord) -> Type {
    match typ.kind {
        TypeKind::Struct => {
            let mut t = Type::new(typ.kind, &typ.lang_type);
            t.labels = get_field_names(typ);
            t
        }
        _ => Type::new(typ.kind, &typ.lang_type),
    }
    // TODO: struct -> instance with labels/eventually other types
    // if type_record.kind != res.type
}

fn get_field_names(typ: &TypeRecord) -> Vec<String> {
    match &typ.specific_info {
        TypeSpecificInfo::Struct { fields } => fields.iter().map(|field| field.name.clone()).collect(),
        _ => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn field_value(hex: &str) -> Value {
        let mut v = Value::new(TypeKind::String, Type::new(TypeKind::String, "Field"));
        v.text = hex.to_string();
        v
    }

    #[test]
    fn noir_field_formats_normal_values_as_unquoted_decimal() {
        assert_eq!(
            field_value("0x0000000000000000000000000000000000000000000000000000000000000000").text_repr(),
            "0"
        );
        assert_eq!(
            field_value("0x0000000000000000000000000000000000000000000000000000000000002710").text_repr(),
            "10000"
        );
        assert_eq!(
            field_value("0x000000000000000000000000000000000000000000000000000000000000001e").text_repr(),
            "30"
        );
        assert_eq!(
            field_value("0x00000000000000000000000000000000000000000000000000000000000003e8").text_repr(),
            "1000"
        );
        assert_eq!(
            field_value("0x00000000000000000000000000000000000000000000000000000000000001c2").text_repr(),
            "450"
        );
        // Full u64 max (exceeds JS 2^53 safe integer)
        assert_eq!(
            field_value("0x000000000000000000000000000000000000000000000000ffffffffffffffff").text_repr(),
            "18446744073709551615"
        );
    }

    #[test]
    fn noir_field_formats_bn254_prime_proximity_compactly() {
        // p - 1
        assert_eq!(
            field_value("0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000000").text_repr(),
            "p - 1 (0x3064…0000)"
        );
        // p - 250
        assert_eq!(
            field_value("0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593efffff07").text_repr(),
            "p - 250 (0x3064…ff07)"
        );
        // p - 10^12 (exact upper boundary: 0xf0000001 - 0xe8d4a51000)
        assert_eq!(
            field_value("0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f4ab1b5af001").text_repr(),
            "p - 1000000000000 (0x3064…f001)"
        );
        // p - (10^12 + 1) falls back to normalised hex
        assert_eq!(
            field_value("0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f4ab1b5af000").text_repr(),
            "0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f4ab1b5af000"
        );
    }

    #[test]
    fn non_field_strings_keep_quotes() {
        let mut s = Value::new(TypeKind::String, Type::new(TypeKind::String, "String"));
        s.text = "hello".to_string();
        assert_eq!(s.text_repr(), "\"hello\"");

        let mut addr = Value::new(TypeKind::String, Type::new(TypeKind::String, "AztecAddress"));
        addr.text = "0x0000000000000000000000000000000000000000000000000000000000002710".to_string();
        assert_eq!(
            addr.text_repr(),
            "\"0x0000000000000000000000000000000000000000000000000000000000002710\""
        );
    }
}
