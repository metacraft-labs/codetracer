## ct_home_entry_point_test_helper — the child that `ct_home_entry_point_test`
## has `ct` start in another directory.
##
## `ct ct-help` runs every installed component's binary as
## `<bin> ct-describe-commands` (`launch/help_delegate.runDescribeCommands`).
## This program is the one component that suite installs. It writes, to the
## file `$CT_HOME_PROBE_REPORT` names, the directory it runs in, the
## `CODETRACER_HOME` it inherited and what `ct_home.codetracerHome()` resolves
## for it — the directory every per-user location of this process would live
## under. It describes no commands (nothing on stdout, exit 0), so the help
## screen `ct` assembles is unaffected.
##
## Without `CT_HOME_PROBE_REPORT` it does nothing at all.
##
## Its name makes it a test program, so `config.nims` force-imports
## `test_support/state_isolation` into it, which would replace a
## `CODETRACER_HOME` outside the temp directory with a scratch one before this
## code runs. Every value the suite hands `ct` resolves under the suite's temp
## directory, so the probe reports what it inherited.

import std/[json, os]

import ../../common/ct_home

const ProbeReportEnvVar* = "CT_HOME_PROBE_REPORT"
  ## Where the report goes: a JSON object with `argv`, `cwd`, `envSet`, `env`
  ## and `home`.

when isMainModule:
  let reportPath = getEnv(ProbeReportEnvVar)
  if reportPath.len > 0:
    let report = %*{
      "argv": commandLineParams(),
      "cwd": getCurrentDir(),
      "envSet": existsEnv(CodetracerHomeEnvVar),
      "env": getEnv(CodetracerHomeEnvVar),
      "home": codetracerHome()}
    writeFile(reportPath, $report)
  quit(QuitSuccess)
