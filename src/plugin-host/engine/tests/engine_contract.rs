//! The engine's contract with `ct-plugin-host`, on the engine the host ships
//! (wasmi, `build.sh --engine wasmi`), through both of its surfaces: the Rust
//! one (`Engine`, `Instance`) and the C ABI the Nim host links (`cte_*`).
//!
//! Every module here is written in the WebAssembly text format and assembled
//! with the `wat` crate, so each case states exactly what the guest does.
//! What is asserted is what the host relies on (`src/lib.rs`'s header and
//! `ct_plugin_host.nim`): the status a call ends with and its message, the
//! values that cross the boundary (an `i32` sign-extended to `i64`), the
//! memory limit, the per-call deadline, the allow-list of imports, and the
//! C ABI's buffers, which must never be written past what the caller gave.
//!
//!   cargo test --no-default-features --features wasmi
//!
//! (The default features add wasmtime; these cases do not depend on it.)

#![cfg(feature = "wasmi")]

use std::ffi::{c_char, c_void, CStr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ct_plugin_engine::*;

const PAGE: usize = 64 * 1024;

/// Generous for a deadline that must NOT fire: wasmi in a debug build runs
/// these few-instruction calls in microseconds.
const NO_DEADLINE_MS: u64 = 60_000;

fn engine(mode: DeadlineMode) -> Engine {
    Engine::new(EngineKind::Wasmi, mode, &EngineOptions::default()).expect("a wasmi engine")
}

fn module(e: &Engine, wat_text: &str) -> Module {
    let bytes = wat::parse_str(wat_text).expect("the test's module assembles");
    e.module(&bytes).expect("the test's module compiles")
}

fn no_imports() -> Box<HostCall> {
    Box::new(|id, _, _, _| Err(format!("import {} was not expected", id)))
}

fn instance(e: &Engine, wat_text: &str, memory_bytes: usize, call: Box<HostCall>) -> Instance {
    let m = module(e, wat_text);
    match e.instantiate(&m, Limits { memory_bytes }, call) {
        Ok(i) => i,
        Err(x) => panic!("instantiate: {:#}", x),
    }
}

/// The two modes the wasmi engine runs a call in: `Fuel` is what the host
/// ships (`ct_plugin_host.nim`), `None` the bench's baseline. A call's outcome
/// must not depend on which.
const MODES: [DeadlineMode; 2] = [DeadlineMode::None, DeadlineMode::Fuel];

// ---------------------------------------------------------------------------
// Values across the boundary
// ---------------------------------------------------------------------------

const VALUES_WAT: &str = r#"
(module
  (memory (export "memory") 1)
  (func (export "minus_one") (result i32) i32.const -1)
  (func (export "big") (result i64) i64.const -5000000000)
  (func (export "two") (result i32 i32) i32.const 7 i32.const -8)
  (func (export "mix") (param i32 i64) (result i64)
    local.get 0
    i64.extend_i32_s
    local.get 1
    i64.add)
  (func (export "boom") unreachable))
"#;

#[test]
fn results_come_back_as_i64_with_an_i32_sign_extended() {
    for mode in MODES {
        let e = engine(mode);
        let mut i = instance(&e, VALUES_WAT, 16 * PAGE, no_imports());
        let r = i.call("minus_one", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Ok, "{:?}: {}", mode, r.message);
        assert_eq!(r.results, vec![-1], "{:?}", mode);
        let r = i.call("big", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Ok, "{:?}: {}", mode, r.message);
        assert_eq!(r.results, vec![-5_000_000_000], "{:?}", mode);
        let r = i.call("two", &[], NO_DEADLINE_MS);
        assert_eq!(r.results, vec![7, -8], "{:?}", mode);
    }
}

#[test]
fn arguments_reach_the_export_with_their_declared_types() {
    for mode in MODES {
        let e = engine(mode);
        let mut i = instance(&e, VALUES_WAT, 16 * PAGE, no_imports());
        // `mix(i32 -2, i64 2^40)`: an i32 parameter takes the low 32 bits of
        // its argument, an i64 parameter all 64.
        let r = i.call("mix", &[-2, 1 << 40], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Ok, "{:?}: {}", mode, r.message);
        assert_eq!(r.results, vec![(1i64 << 40) - 2], "{:?}", mode);
    }
}

#[test]
fn a_missing_export_and_a_wrong_argument_count_are_named() {
    for mode in MODES {
        let e = engine(mode);
        let mut i = instance(&e, VALUES_WAT, 16 * PAGE, no_imports());
        let r = i.call("nope", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::NoSuchExport, "{:?}", mode);
        assert_eq!(r.message, "no export 'nope'");
        assert!(r.results.is_empty());
        let r = i.call("mix", &[1], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::BadArguments, "{:?}", mode);
        assert_eq!(r.message, "'mix' takes 2 arguments, not 1");
        let r = i.call("minus_one", &[1, 2, 3], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::BadArguments, "{:?}", mode);
        assert_eq!(r.message, "'minus_one' takes 0 arguments, not 3");
        // Neither refusal costs the instance anything.
        assert_eq!(i.call("minus_one", &[], NO_DEADLINE_MS).results, vec![-1]);
    }
}

#[test]
fn a_trap_is_reported_as_a_trap() {
    for mode in MODES {
        let e = engine(mode);
        let mut i = instance(&e, VALUES_WAT, 16 * PAGE, no_imports());
        let r = i.call("boom", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Trap, "{:?}: {}", mode, r.message);
        assert!(!r.message.is_empty());
        assert!(r.results.is_empty());
    }
}

// ---------------------------------------------------------------------------
// Imports: the host's allow-list and its callback
// ---------------------------------------------------------------------------

const IMPORTS_WAT: &str = r#"
(module
  (import "ct" "probe" (func $probe (param i32 i64) (result i32)))
  (import "ct" "wide" (func $wide (result i64)))
  (import "ct" "refuse" (func $refuse))
  (memory (export "memory") 1)
  (data (i32.const 100) "ping")
  ;; Hands the host (-1, 2^40 + 5) and returns what the host answered.
  (func (export "probe") (result i32)
    (call $probe (i32.const -1) (i64.const 1099511627781)))
  (func (export "wide") (result i64) (call $wide))
  ;; The host's view of memory: the address and length of "ping".
  (func (export "ping") (result i32)
    (call $probe (i32.const 100) (i64.const 4)))
  (func (export "refuse") (result i32)
    (call $refuse)
    i32.const 99)
  (func (export "boom") unreachable))
"#;

fn import_engine(mode: DeadlineMode) -> Engine {
    let mut e = engine(mode);
    let specs = [
        ("ct", "probe", "iI:i"),
        ("ct", "wide", ":I"),
        ("ct", "refuse", ":"),
    ];
    for (id, (m, n, sig)) in specs.iter().enumerate() {
        let (params, results) = parse_signature(sig).expect("a signature");
        e.add_import(
            id as u32,
            &ImportSpec {
                module: m.to_string(),
                name: n.to_string(),
                params,
                results,
            },
        )
        .expect("the import is declared");
    }
    e
}

#[derive(Default)]
struct Seen {
    calls: Vec<(u32, Vec<i64>)>,
    memory_len: usize,
    bytes: Vec<u8>,
}

fn recording_host(seen: Arc<Mutex<Seen>>) -> Box<HostCall> {
    Box::new(move |id, args, results, mem| {
        let mut s = seen.lock().unwrap();
        s.calls.push((id, args.to_vec()));
        s.memory_len = mem.len();
        match id {
            0 => {
                if args[0] >= 0 && (args[0] + args[1]) as usize <= mem.len() {
                    s.bytes = mem[args[0] as usize..(args[0] + args[1]) as usize].to_vec();
                }
                // Wider than an i32: the guest sees the low 32 bits.
                results[0] = (1i64 << 32) - 3;
                Ok(())
            }
            1 => {
                results[0] = -7_000_000_000;
                Ok(())
            }
            _ => Err("the host refused: ct.refuse is not for this plugin".to_string()),
        }
    })
}

#[test]
fn an_import_call_reaches_the_host_with_its_id_arguments_and_memory() {
    for mode in MODES {
        let e = import_engine(mode);
        let seen = Arc::new(Mutex::new(Seen::default()));
        let mut i = instance(&e, IMPORTS_WAT, 16 * PAGE, recording_host(seen.clone()));
        let r = i.call("probe", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Ok, "{:?}: {}", mode, r.message);
        // The host's i64 answer, narrowed to the import's i32 result.
        assert_eq!(r.results, vec![-3], "{:?}", mode);
        let r = i.call("wide", &[], NO_DEADLINE_MS);
        assert_eq!(r.results, vec![-7_000_000_000], "{:?}", mode);
        let r = i.call("ping", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Ok, "{:?}: {}", mode, r.message);
        let s = seen.lock().unwrap();
        // An i32 argument arrives sign-extended; an i64 one whole.
        assert_eq!(s.calls[0], (0, vec![-1, (1i64 << 40) + 5]), "{:?}", mode);
        assert_eq!(s.calls[1], (1, vec![]), "{:?}", mode);
        // The callback is handed the instance's linear memory.
        assert_eq!(s.memory_len, PAGE, "{:?}", mode);
        assert_eq!(s.bytes, b"ping".to_vec(), "{:?}", mode);
    }
}

#[test]
fn a_host_refusal_ends_the_call_with_the_hosts_own_message() {
    for mode in MODES {
        let e = import_engine(mode);
        let seen = Arc::new(Mutex::new(Seen::default()));
        let mut i = instance(&e, IMPORTS_WAT, 16 * PAGE, recording_host(seen.clone()));
        let r = i.call("refuse", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::HostRefused, "{:?}: {}", mode, r.message);
        assert_eq!(
            r.message, "the host refused: ct.refuse is not for this plugin",
            "{:?}",
            mode
        );
        assert!(r.results.is_empty(), "{:?}", mode);
        // The refusal belonged to that call: the next trap is a trap.
        assert_eq!(
            i.call("boom", &[], NO_DEADLINE_MS).status,
            Status::Trap,
            "{:?}",
            mode
        );
        assert_eq!(
            i.call("probe", &[], NO_DEADLINE_MS).status,
            Status::Ok,
            "{:?}",
            mode
        );
    }
}

#[test]
fn an_import_the_host_did_not_declare_is_an_instantiation_error_naming_it() {
    let e = import_engine(DeadlineMode::Fuel);
    let m = module(&e, r#"(module (import "env" "system" (func (param i32))))"#);
    let err = e
        .instantiate(
            &m,
            Limits {
                memory_bytes: 16 * PAGE,
            },
            no_imports(),
        )
        .err()
        .expect("an undeclared import is refused");
    let text = format!("{:#}", err);
    assert!(text.contains("env") && text.contains("system"), "{}", text);
    // A declared name with another signature is not the declared import.
    let m = module(&e, r#"(module (import "ct" "wide" (func (result i32))))"#);
    assert!(e
        .instantiate(
            &m,
            Limits {
                memory_bytes: 16 * PAGE
            },
            no_imports()
        )
        .is_err());
}

#[test]
fn signatures_are_parsed_from_i_and_capital_i() {
    assert_eq!(
        parse_signature("ii:i"),
        Some((vec![Ty::I32, Ty::I32], vec![Ty::I32]))
    );
    assert_eq!(
        parse_signature("iIii:i"),
        Some((vec![Ty::I32, Ty::I64, Ty::I32, Ty::I32], vec![Ty::I32]))
    );
    assert_eq!(parse_signature(":I"), Some((vec![], vec![Ty::I64])));
    assert_eq!(parse_signature(":"), Some((vec![], vec![])));
    assert_eq!(parse_signature("ii"), None);
    assert_eq!(parse_signature("f:i"), None);
    assert_eq!(parse_signature("i:x"), None);
}

// ---------------------------------------------------------------------------
// The memory limit
// ---------------------------------------------------------------------------

const GROW_WAT: &str = r#"
(module
  (memory (export "memory") 1)
  (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0)))
  (func (export "boom") unreachable))
"#;

#[test]
fn memory_grows_up_to_the_limit_and_no_further() {
    for mode in MODES {
        let e = engine(mode);
        let mut i = instance(&e, GROW_WAT, 3 * PAGE, no_imports());
        assert_eq!(i.memory().len(), PAGE);
        // Exactly to the limit is allowed: memory.grow answers the old size.
        let r = i.call("grow", &[2], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Ok, "{:?}: {}", mode, r.message);
        assert_eq!(r.results, vec![1], "{:?}", mode);
        assert_eq!(i.memory().len(), 3 * PAGE, "{:?}", mode);
        // One page past it ends the call as a memory-limit hit.
        let r = i.call("grow", &[1], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::MemoryLimit, "{:?}: {}", mode, r.message);
        assert_eq!(i.memory().len(), 3 * PAGE, "{:?}", mode);
        // The hit belonged to that call: the next trap is a trap.
        let r = i.call("boom", &[], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Trap, "{:?}: {}", mode, r.message);
    }
}

#[test]
fn a_module_without_a_maximum_grows_within_the_limit() {
    let e = engine(DeadlineMode::Fuel);
    let mut i = instance(&e, GROW_WAT, 64 * PAGE, no_imports());
    for k in 1..8 {
        let r = i.call("grow", &[1], NO_DEADLINE_MS);
        assert_eq!(r.status, Status::Ok, "{}", r.message);
        assert_eq!(r.results, vec![k]);
    }
    assert_eq!(i.memory().len(), 8 * PAGE);
}

#[test]
fn a_module_cannot_grow_past_its_own_maximum() {
    let e = engine(DeadlineMode::Fuel);
    let wat_text = r#"
      (module
        (memory (export "memory") 1 2)
        (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0))))"#;
    let mut i = instance(&e, wat_text, 64 * PAGE, no_imports());
    assert_eq!(i.call("grow", &[1], NO_DEADLINE_MS).results, vec![1]);
    let r = i.call("grow", &[1], NO_DEADLINE_MS);
    assert_ne!(
        r.results,
        vec![2],
        "grew past the module's maximum: {:?}",
        r.status
    );
    assert_eq!(i.memory().len(), 2 * PAGE);
}

#[test]
fn the_memory_view_is_the_instances_linear_memory() {
    let e = engine(DeadlineMode::Fuel);
    let wat_text = r#"
      (module
        (memory (export "memory") 2)
        (data (i32.const 65540) "seen")
        (func (export "poke") (param i32 i32) (i32.store8 (local.get 0) (local.get 1))))"#;
    let mut i = instance(&e, wat_text, 16 * PAGE, no_imports());
    assert_eq!(i.memory().len(), 2 * PAGE);
    assert_eq!(&i.memory()[65540..65544], b"seen");
    assert_eq!(i.call("poke", &[7, 42], NO_DEADLINE_MS).status, Status::Ok);
    assert_eq!(i.memory()[7], 42);
    // A module that exports no memory has none to show.
    let mut bare = instance(
        &e,
        r#"(module (func (export "f")))"#,
        16 * PAGE,
        no_imports(),
    );
    assert!(bare.memory().is_empty());
}

// ---------------------------------------------------------------------------
// The deadline (fuel, in slices, the wall clock read between them)
// ---------------------------------------------------------------------------

const LOOP_WAT: &str = r#"
(module
  (memory (export "memory") 1)
  (func (export "forever")
    (loop $l (br $l)))
  ;; n iterations; returns n.
  (func (export "count") (param $n i32) (result i32)
    (local $i i32)
    (block $done
      (loop $l
        (br_if $done (i32.ge_u (local.get $i) (local.get $n)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $l)))
    (local.get $i)))
"#;

/// How long a call that must be cut off at its deadline may take before the
/// test gives up on it: a hang detector, far above any deadline used here, so
/// a deadline that never fires fails its test instead of hanging the run.
const HANG: Duration = Duration::from_secs(30);

/// `work` on a thread of its own, its answer within `HANG` or a failure
/// naming `what`. (A call that never ends keeps its thread; the test binary's
/// exit takes it down.)
fn within_hang<T: Send + 'static>(what: &str, work: impl FnOnce() -> T + Send + 'static) -> T {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(work());
    });
    rx.recv_timeout(HANG)
        .unwrap_or_else(|_| panic!("{} was still running after {:?}", what, HANG))
}

#[test]
fn an_endless_loop_is_cut_off_at_its_deadline() {
    let e = engine(DeadlineMode::Fuel);
    let mut i = instance(&e, LOOP_WAT, 16 * PAGE, no_imports());
    let t0 = Instant::now();
    let (mut i, r) = within_hang("a loop with a deadline of 100 ms", move || {
        let r = i.call("forever", &[], 100);
        (i, r)
    });
    let took = t0.elapsed();
    assert_eq!(r.status, Status::Deadline, "{}", r.message);
    assert!(
        r.message.starts_with("deadline of 100 ms passed after "),
        "{}",
        r.message
    );
    assert!(
        took >= Duration::from_millis(100),
        "cut off after {:?}",
        took
    );
    // The same instance takes its next call with a deadline of its own.
    let r = i.call("count", &[1000], NO_DEADLINE_MS);
    assert_eq!(r.status, Status::Ok, "{}", r.message);
    assert_eq!(r.results, vec![1000]);
    let r = within_hang("a second loop with a deadline of 50 ms", move || {
        i.call("forever", &[], 50)
    });
    assert_eq!(r.status, Status::Deadline, "{}", r.message);
}

#[test]
fn a_call_longer_than_one_fuel_slice_runs_to_its_end() {
    // A slice is 100,000 fuel; two million iterations take many of them.
    let e = engine(DeadlineMode::Fuel);
    let mut i = instance(&e, LOOP_WAT, 16 * PAGE, no_imports());
    let r = i.call("count", &[2_000_000], NO_DEADLINE_MS);
    assert_eq!(r.status, Status::Ok, "{}", r.message);
    assert_eq!(r.results, vec![2_000_000]);
}

#[test]
fn a_start_function_runs_at_instantiation_under_fuel() {
    let e = engine(DeadlineMode::Fuel);
    let wat_text = r#"
      (module
        (memory (export "memory") 1)
        (func $init
          (local $i i32)
          (loop $l
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br_if $l (i32.lt_u (local.get $i) (i32.const 10000))))
          (i32.store (i32.const 0) (local.get $i)))
        (start $init))"#;
    let mut i = instance(&e, wat_text, 16 * PAGE, no_imports());
    assert_eq!(&i.memory()[0..4], &10000u32.to_le_bytes());
}

#[test]
fn the_wasmi_engine_has_no_epoch_mode() {
    let err = Engine::new(
        EngineKind::Wasmi,
        DeadlineMode::Epoch,
        &EngineOptions::default(),
    )
    .err()
    .expect("wasmi refuses epoch interruption");
    assert!(format!("{:#}", err).contains("epoch"), "{:#}", err);
}

// ---------------------------------------------------------------------------
// The C ABI (what `engine.nim` links)
// ---------------------------------------------------------------------------

const CANARY: u8 = 0xA5;

fn cs(s: &str) -> std::ffi::CString {
    std::ffi::CString::new(s).unwrap()
}

fn text_of(buf: &[u8]) -> String {
    let end = buf
        .iter()
        .position(|b| *b == 0)
        .expect("the error text is terminated");
    String::from_utf8_lossy(&buf[..end]).into_owned()
}

#[test]
fn c_engine_new_writes_its_error_within_the_buffer_it_was_given() {
    // kind 1 (wasmi), mode 1 (epoch): refused, with a message.
    let mut buf = vec![CANARY; 256];
    let e = cte_engine_new(1, 1, 0, 0, buf.as_mut_ptr() as *mut c_char, buf.len());
    assert!(e.is_null());
    assert!(text_of(&buf).contains("epoch"), "{}", text_of(&buf));
    // Truncated to the capacity, terminator included, nothing past it.
    let mut small = vec![CANARY; 16];
    let e = cte_engine_new(1, 1, 0, 0, small.as_mut_ptr() as *mut c_char, 8);
    assert!(e.is_null());
    assert_eq!(small[7], 0);
    assert_eq!(text_of(&small), text_of(&buf)[..7]);
    assert!(small[8..].iter().all(|b| *b == CANARY));
    // No capacity, or no buffer: nothing is written, and nothing breaks.
    let mut none = vec![CANARY; 4];
    assert!(cte_engine_new(1, 1, 0, 0, none.as_mut_ptr() as *mut c_char, 0).is_null());
    assert!(none.iter().all(|b| *b == CANARY));
    assert!(cte_engine_new(1, 1, 0, 0, std::ptr::null_mut(), 64).is_null());
    // Freeing the null it returned is a no-op: the Nim binding frees
    // whatever handle it holds.
    unsafe { cte_engine_free(e) };
}

#[test]
fn c_imports_are_numbered_in_declaration_order() {
    let mut err = vec![0u8; 256];
    let e = cte_engine_new(1, 2, 0, 0, err.as_mut_ptr() as *mut c_char, err.len());
    assert!(!e.is_null(), "{}", text_of(&err));
    unsafe {
        assert_eq!(
            cte_engine_add_import(e, cs("ct").as_ptr(), cs("a").as_ptr(), cs("ii:").as_ptr()),
            0
        );
        assert_eq!(
            cte_engine_add_import(e, cs("ct").as_ptr(), cs("b").as_ptr(), cs(":I").as_ptr()),
            1
        );
        // A signature that does not parse is refused and takes no number.
        assert_eq!(
            cte_engine_add_import(e, cs("ct").as_ptr(), cs("c").as_ptr(), cs("q:").as_ptr()),
            -1
        );
        assert_eq!(
            cte_engine_add_import(e, cs("ct").as_ptr(), cs("d").as_ptr(), cs("I:i").as_ptr()),
            2
        );
        cte_engine_free(e);
    }
}

/// What the C callback below saw, through its `ctx`.
#[derive(Default)]
struct CSeen {
    ids: Vec<u32>,
    args: Vec<Vec<i64>>,
    nresults: Vec<u32>,
    bytes: Vec<u8>,
    /// The room the engine gave each refusal's message.
    caps: Vec<usize>,
}

/// The host's side of the C ABI: id 0 answers 41 + its second argument and
/// reads the guest's bytes; id 1 refuses with a long message. It never
/// panics (a panic cannot unwind out of an `extern "C"` function): what it
/// saw is recorded, and the test asserts on that.
extern "C" fn c_host(
    ctx: *mut c_void,
    id: u32,
    args: *const i64,
    nargs: u32,
    results: *mut i64,
    nresults: u32,
    mem: *mut u8,
    mem_len: usize,
    err: *mut c_char,
    cap: usize,
) -> i32 {
    let seen = unsafe { &mut *(ctx as *mut CSeen) };
    let a = if nargs == 0 {
        vec![]
    } else {
        unsafe { std::slice::from_raw_parts(args, nargs as usize).to_vec() }
    };
    seen.ids.push(id);
    seen.args.push(a.clone());
    seen.nresults.push(nresults);
    if id == 0 && a.len() == 2 && nresults == 1 {
        let m = unsafe { std::slice::from_raw_parts(mem, mem_len) };
        let (start, end) = (a[0] as usize, (a[0] + a[1]) as usize);
        seen.bytes = m.get(start..end).map(|b| b.to_vec()).unwrap_or_default();
        unsafe { *results = 41 + a[1] };
        return 0;
    }
    seen.caps.push(cap);
    if cap > 0 {
        let msg = long_refusal();
        let n = msg.len().min(cap - 1);
        unsafe {
            std::ptr::copy_nonoverlapping(msg.as_ptr(), err as *mut u8, n);
            *err.add(n) = 0;
        }
    }
    1
}

fn long_refusal() -> String {
    // Longer than a line, shorter than the engine's 512-byte buffer.
    format!(
        "refused by the host: {}",
        "the capability is not granted; ".repeat(10)
    )
}

const C_WAT: &str = r#"
(module
  (import "ct" "take" (func $take (param i32 i32) (result i32)))
  (import "ct" "refuse" (func $refuse))
  (memory (export "memory") 1)
  (data (i32.const 200) "hello host")
  (func (export "take") (result i32) (call $take (i32.const 200) (i32.const 10)))
  (func (export "refuse") (call $refuse))
  (func (export "pair") (result i32 i32) i32.const 5 i32.const 6)
  (func (export "add") (param i32 i32) (result i32) (i32.add (local.get 0) (local.get 1)))
  (func (export "forever") (loop $l (br $l))))
"#;

struct CRig {
    e: *mut CEngine,
    m: *mut CModule,
    i: *mut CInstance,
    seen: Box<CSeen>,
}

// A rig is used by one thread at a time (`within_hang` moves it to the thread
// that makes the call), as the host uses an instance from its worker.
unsafe impl Send for CRig {}

impl CRig {
    fn new(memory_bytes: usize) -> CRig {
        let mut err = vec![0u8; 512];
        let errp = err.as_mut_ptr() as *mut c_char;
        // kind 1: wasmi; mode 2: fuel, as `ct_plugin_host.nim` asks.
        let e = cte_engine_new(1, 2, 0, 0, errp, err.len());
        assert!(!e.is_null(), "{}", text_of(&err));
        let bytes = wat::parse_str(C_WAT).unwrap();
        unsafe {
            assert_eq!(
                cte_engine_add_import(
                    e,
                    cs("ct").as_ptr(),
                    cs("take").as_ptr(),
                    cs("ii:i").as_ptr()
                ),
                0
            );
            assert_eq!(
                cte_engine_add_import(
                    e,
                    cs("ct").as_ptr(),
                    cs("refuse").as_ptr(),
                    cs(":").as_ptr()
                ),
                1
            );
            let m = cte_module_new(e, bytes.as_ptr(), bytes.len(), errp, err.len());
            assert!(!m.is_null(), "{}", text_of(&err));
            let mut seen = Box::new(CSeen::default());
            let ctx = &mut *seen as *mut CSeen as *mut c_void;
            let i = cte_instance_new(e, m, memory_bytes, c_host, ctx, errp, err.len());
            assert!(!i.is_null(), "{}", text_of(&err));
            CRig { e, m, i, seen }
        }
    }

    fn call(
        &mut self,
        name: &str,
        args: &[i64],
        results: &mut [i64],
        nresults: u32,
        deadline_ms: u64,
    ) -> (i32, String) {
        let mut err = vec![CANARY; 1024];
        let rc = unsafe {
            cte_call(
                self.i,
                cs(name).as_ptr(),
                if args.is_empty() {
                    std::ptr::null()
                } else {
                    args.as_ptr()
                },
                args.len() as u32,
                results.as_mut_ptr(),
                nresults,
                deadline_ms,
                err.as_mut_ptr() as *mut c_char,
                err.len(),
            )
        };
        let text = if rc == 0 {
            String::new()
        } else {
            text_of(&err)
        };
        (rc, text)
    }
}

impl Drop for CRig {
    fn drop(&mut self) {
        unsafe {
            cte_instance_free(self.i);
            cte_module_free(self.m);
            cte_engine_free(self.e);
        }
    }
}

#[test]
fn c_call_hands_the_host_its_arguments_and_the_guests_memory() {
    let mut rig = CRig::new(16 * PAGE);
    let mut out = [0i64; 1];
    let (rc, text) = rig.call("take", &[], &mut out, 1, NO_DEADLINE_MS);
    assert_eq!(rc, Status::Ok as i32, "{}", text);
    assert_eq!(out[0], 51);
    assert_eq!(rig.seen.ids, vec![0]);
    assert_eq!(rig.seen.args, vec![vec![200, 10]]);
    assert_eq!(rig.seen.nresults, vec![1]);
    assert_eq!(rig.seen.bytes, b"hello host".to_vec());
}

#[test]
fn c_call_returns_the_hosts_refusal_whole() {
    let mut rig = CRig::new(16 * PAGE);
    let mut out = [0i64; 1];
    let (rc, text) = rig.call("refuse", &[], &mut out, 0, NO_DEADLINE_MS);
    assert_eq!(rc, Status::HostRefused as i32);
    // The engine gave the host room for a message longer than a line, and
    // hands the caller all of it.
    assert_eq!(rig.seen.caps.len(), 1);
    assert!(
        rig.seen.caps[0] > long_refusal().len(),
        "{:?}",
        rig.seen.caps
    );
    assert_eq!(text, long_refusal());
}

#[test]
fn c_call_copies_no_more_results_than_asked_for() {
    let mut rig = CRig::new(16 * PAGE);
    let mut out = [-1i64, -1, -1];
    let (rc, text) = rig.call("pair", &[], &mut out, 1, NO_DEADLINE_MS);
    assert_eq!(rc, Status::Ok as i32, "{}", text);
    assert_eq!(out, [5, -1, -1]);
    let (rc, _) = rig.call("pair", &[], &mut out, 2, NO_DEADLINE_MS);
    assert_eq!(rc, Status::Ok as i32);
    assert_eq!(out, [5, 6, -1]);
    let (rc, text) = rig.call("add", &[40, 2], &mut out, 1, NO_DEADLINE_MS);
    assert_eq!(rc, Status::Ok as i32, "{}", text);
    assert_eq!(out[0], 42);
}

#[test]
fn c_call_reports_each_failure_with_its_status_and_message() {
    let mut rig = CRig::new(16 * PAGE);
    let mut out = [77i64; 2];
    let (rc, text) = rig.call("missing", &[], &mut out, 1, NO_DEADLINE_MS);
    assert_eq!(rc, Status::NoSuchExport as i32);
    assert_eq!(text, "no export 'missing'");
    let (rc, text) = rig.call("add", &[1], &mut out, 1, NO_DEADLINE_MS);
    assert_eq!(rc, Status::BadArguments as i32);
    assert_eq!(text, "'add' takes 2 arguments, not 1");
    // A failed call leaves the caller's results alone.
    assert_eq!(out, [77, 77]);
    let (rc, text) = within_hang("a loop with a deadline of 100 ms", move || {
        rig.call("forever", &[], &mut out, 0, 100)
    });
    assert_eq!(rc, Status::Deadline as i32, "{}", text);
    assert!(text.starts_with("deadline of 100 ms passed"), "{}", text);
}

#[test]
fn c_memory_is_the_instances_linear_memory() {
    let rig = CRig::new(16 * PAGE);
    let mut len = 0usize;
    let p = unsafe { cte_memory(rig.i, &mut len) };
    assert_eq!(len, PAGE);
    let m = unsafe { std::slice::from_raw_parts(p, len) };
    assert_eq!(&m[200..210], b"hello host");
}

#[test]
fn c_module_new_names_what_is_wrong_with_a_module() {
    let mut err = vec![0u8; 512];
    let e = cte_engine_new(1, 2, 0, 0, err.as_mut_ptr() as *mut c_char, err.len());
    assert!(!e.is_null());
    let junk = b"\0asm\x01\0\0\0\xff\xff";
    let m = unsafe {
        cte_module_new(
            e,
            junk.as_ptr(),
            junk.len(),
            err.as_mut_ptr() as *mut c_char,
            err.len(),
        )
    };
    assert!(m.is_null());
    assert!(!text_of(&err).is_empty());
    let text = unsafe { CStr::from_ptr(err.as_ptr() as *const c_char) }
        .to_string_lossy()
        .into_owned();
    assert_eq!(text, text_of(&err));
    unsafe {
        cte_module_free(m);
        cte_engine_free(e);
    }
}

#[test]
fn c_instance_new_names_the_import_the_host_did_not_declare() {
    let mut err = vec![0u8; 512];
    let errp = err.as_mut_ptr() as *mut c_char;
    // An engine that declares `ct.refuse` only: the module also imports
    // `ct.take`.
    let e = cte_engine_new(1, 2, 0, 0, errp, err.len());
    assert!(!e.is_null(), "{}", text_of(&err));
    let bytes = wat::parse_str(C_WAT).unwrap();
    unsafe {
        assert_eq!(
            cte_engine_add_import(
                e,
                cs("ct").as_ptr(),
                cs("refuse").as_ptr(),
                cs(":").as_ptr()
            ),
            0
        );
        let m = cte_module_new(e, bytes.as_ptr(), bytes.len(), errp, err.len());
        assert!(!m.is_null(), "{}", text_of(&err));
        let mut seen = CSeen::default();
        let ctx = &mut seen as *mut CSeen as *mut c_void;
        let i = cte_instance_new(e, m, 16 * PAGE, c_host, ctx, errp, err.len());
        assert!(i.is_null());
        let text = text_of(&err);
        assert!(text.contains("ct") && text.contains("take"), "{}", text);
        assert!(seen.ids.is_empty());
        cte_instance_free(i);
        cte_module_free(m);
        cte_engine_free(e);
    }
}
