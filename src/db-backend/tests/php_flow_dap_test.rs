use std::collections::HashMap;
use std::path::PathBuf;

use ct_dap_client::test_support::{FlowTestConfig, FlowTestRunner, StepAction, SteppingTestConfig};

mod test_harness;
use test_harness::{Language, TestRecording, find_php_recorder};

fn find_db_backend() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_replay-server"))
}

#[test]
fn test_php_debugger_line_jump() {
    if !test_harness::is_command_available("php") {
        test_harness::skip_or_fail_missing_prerequisite(
            "test_php_debugger_line_jump",
            "`php` is not on PATH",
            "install PHP 8.x (the codetracer dev shell does not provide it) or run inside the \
             codetracer-php-recorder sibling's dev shell",
        );
        return;
    }

    if find_php_recorder().is_none() {
        test_harness::skip_or_fail_missing_prerequisite(
            "test_php_debugger_line_jump",
            "the PHP recorder is not found",
            "check out and build the codetracer-php-recorder sibling, or set CODETRACER_PHP_RECORDER_PATH",
        );
        return;
    }

    let db_backend = find_db_backend();

    let source_path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("test-programs/php/php_flow_test.php");
    assert!(
        source_path.exists(),
        "PHP test program not found at {}",
        source_path.display()
    );

    // Get PHP version for labeling
    let version_label = std::process::Command::new("php")
        .arg("--version")
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.split_whitespace().nth(1).map(|v| v.to_string()))
        .unwrap_or_else(|| "unknown".to_string());

    // Record the trace
    let recording =
        TestRecording::create_db_trace(&source_path, Language::Php, &version_label).expect("PHP recording failed");

    // Breakpoint at line 6, the entry of calculate_sum: the recorder keeps a
    // call's entry step at its `function` line. Since the recorder records a
    // step per executed statement (codetracer-php-recorder ec75871), `Next`
    // from that entry reaches the body's first statement, line 7, and the
    // next one line 8. (Before, the entry was followed by a second step on
    // line 6, which is what this test used to expect.)
    let config = SteppingTestConfig {
        source_file: source_path.to_str().unwrap().to_string(),
        breakpoint_line: 6,
        steps: vec![(StepAction::Next, 7), (StepAction::Next, 8)],
    };

    let mut runner =
        FlowTestRunner::new_db_trace(&db_backend, &recording.trace_dir).expect("DAP init failed for PHP trace");
    runner
        .run_stepping_test(&config)
        .expect("PHP stepping/line jump test failed");
    runner.finish().expect("disconnect failed");

    println!("PHP DAP line jump test passed!");
}

#[test]
fn test_php_flow_dap_variables_and_values() {
    if !test_harness::is_command_available("php") {
        test_harness::skip_or_fail_missing_prerequisite(
            "test_php_flow_dap_variables_and_values",
            "`php` is not on PATH",
            "install PHP 8.x (the codetracer dev shell does not provide it) or run inside the \
             codetracer-php-recorder sibling's dev shell",
        );
        return;
    }

    if find_php_recorder().is_none() {
        test_harness::skip_or_fail_missing_prerequisite(
            "test_php_flow_dap_variables_and_values",
            "the PHP recorder is not found",
            "check out and build the codetracer-php-recorder sibling, or set CODETRACER_PHP_RECORDER_PATH",
        );
        return;
    }

    let db_backend = find_db_backend();
    let source_path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("test-programs/php/php_flow_test.php");
    assert!(
        source_path.exists(),
        "PHP test program not found at {}",
        source_path.display()
    );

    let version_label = std::process::Command::new("php")
        .arg("--version")
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.split_whitespace().nth(1).map(|v| v.to_string()))
        .unwrap_or_else(|| "unknown".to_string());

    let recording =
        TestRecording::create_db_trace(&source_path, Language::Php, &version_label).expect("PHP recording failed");

    let mut expected_values = HashMap::new();
    expected_values.insert("a".to_string(), 10);
    expected_values.insert("b".to_string(), 32);
    expected_values.insert("sum_val".to_string(), 42);
    expected_values.insert("doubled".to_string(), 84);
    expected_values.insert("final_result".to_string(), 94);

    let config = FlowTestConfig {
        source_file: source_path.to_str().unwrap().to_string(),
        breakpoint_line: 7,
        expected_variables: vec!["a", "b", "sum_val", "doubled", "final_result"]
            .into_iter()
            .map(String::from)
            .collect(),
        excluded_identifiers: vec!["echo".to_string(), "calculate_sum".to_string()],
        expected_values,
    };

    let mut runner =
        FlowTestRunner::new_db_trace(&db_backend, &recording.trace_dir).expect("DAP init failed for PHP trace");
    runner.run_and_verify(&config).expect("PHP flow test failed");
    runner.finish().expect("disconnect failed");
}
