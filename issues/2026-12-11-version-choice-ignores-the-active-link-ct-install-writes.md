# Version choice ignores the `active` link that `ct install` writes

| field       | value |
| ----------- | ----- |
| Status      | open, decision needed: the intended order is the owner's call, and the behaviour stays as it is until then |
| Recorded    | 2026-12-11 |
| Kind        | DIVERGENCE, pending a decision (Medium: `ct` and CodeTracer can run, load and describe different versions of one installed component) |
| Observed in | codetracer `agents` @ `1b96d69af` (reproduction below; Nim 2.2.12) |
| Area        | `src/common/plugin_model/distribution.nim` (`selectVersion`), `src/ct/launch/plugin_components.nim` (`activeVersionAt`, `selectedVersionsAt`, `discoverPlugins`), `src/ct/launch/help_delegate.nim` (`scanInstalledComponents`) |
| Pinned by   | `src/ct/launch/active_link_divergence_test.nim`, an expected-divergence suite that documents today's behaviour and is not a requirement |

## Summary

`ct install <name>@<version>` records the version it installed as a symlink
in the launcher's user root, `<user root>/active/<name>`. CodeTracer looks
for that link one directory deeper, in the components level
(`<user root>/components/v1/active/<name>`), so it never sees it. With two
versions installed and the link naming the lower one, CodeTracer takes the
highest version. The launcher is reported to follow the link and run the
lower one. Which of the two is intended has not been decided.

## CodeTracer's rule

`selectVersion` (`src/common/plugin_model/distribution.nim:377-407`) applies
three rules in order, per components level:

1. A `.ctrc` pin wins outright (`:390-394`). A pinned version that is not
   installed selects nothing.
2. Otherwise, the version an `active` link names (`:395-402`). A link naming
   a version that is not installed selects nothing.
3. Otherwise, the lexicographically greatest version (`:403-407`, compared
   by `lexGreater`, `:365-375`).

The `active` version comes from `activeVersionAt`
(`src/ct/launch/plugin_components.nim:148-165`). It reads
`<level>/active/<name>` (`:154`) and takes the text after the last `@` of
the link's target. The user level is `<user root>/components/v1`
(`src/ct/launch/component_roots.nim:89`, and `help_delegate.nim:461` in that
module's own level list). Two functions apply the rule to a level, and every
reader of the choice calls one of them (`--ui=` resolution is the exception;
see "Related"):

- `selectedVersionsAt` (`plugin_components.nim:206-255`, the call at `:245`)
  is read by `ct --help` and shell completion
  (`help_delegate.scanInstalledComponents`, `help_delegate.nim:503`, the
  call at `:571`).
- `discoverPlugins` (`plugin_components.nim:261-324`, the call at `:279`) is
  read through `discoverInstalledPlugins` (`:326-338`) by the plugins a
  running CodeTracer loads (`src/frontend/host/plugin_processes.nim:160`)
  and by `ct plugins status` (`src/ct/plugins_cli.nim:38`).

## The launcher's rule

What `ct install` writes is recorded in this repository. The component goes
to `<user root>/components/v1/<name>@<version>`, and then
`ln -sfn "../components/v1/<name>@<version>" "<user root>/active/<name>"`
runs (quoted in `src/ct/launch/plugin_components_test.nim:149-157` and
`src/common/plugin_model/distribution.nim:24-25`). The end-to-end suite
asserts the link's place with the real binary: after `ct install`,
`<user root>/active/demo-plugin` exists and
`<user root>/components/v1/active/demo-plugin` does not
(`src/ct/launch/plugin_distribution_e2e_test.nim:469-474`).

Which version `ct <word>` then runs is the launcher's routing rule, which
lives in the launcher's own sources. Those sources were not available to the
session that filed this issue, so the rule is not quoted here. It is
reported to follow the link: with the link naming the lower version, `ct`
runs the lower version. No test in this repository measures it.

### A conflicting note

`plugin_distribution_e2e_test.nim:459-468` says the opposite. It states that
the launcher's router looks for the link at `<level>/active/<name>`, as
CodeTracer does, so that neither side follows the link `ct install` writes
and "every real install is decided by rule 3, the highest version". Its
assertions do not measure that statement. They check where the installer put
the link and what CodeTracer selects; none of them runs `ct <word>` with two
versions installed and the link on the lower one. Whichever is true today,
the two sides should be measured on one tree before a decision is carried
out (see "Verifying the launcher half").

## Reproduction

Two versions each of a plugin (`demo-plugin`) and of a command component
(`demo-tool`, whose version `N` declares the command `cmd-vN`), installed
`2.0.0` first and `1.0.0` second, so that the link names the lower version
while the higher one stays installed. The tree is built with the installer's
own steps, and CodeTracer's production code is pointed at it through
`CODETRACER_COMPONENTS_ROOT=<user root>/components/v1`:

```text
./active/demo-plugin -> ../components/v1/demo-plugin@1.0.0
./active/demo-tool -> ../components/v1/demo-tool@1.0.0
./components/v1/demo-plugin@1.0.0/plugin.json
./components/v1/demo-plugin@2.0.0/plugin.json
./components/v1/demo-tool@1.0.0/capabilities
./components/v1/demo-tool@2.0.0/capabilities
```

CodeTracer's answer at `1b96d69af`, condensed from the reproduction's output:

```text
activeVersionAt(<user root>/components/v1, demo-plugin) = ''
selectedVersionsAt (demo-plugin): rule=vsrHighest version=2.0.0
  'demo-plugin' resolves to 2.0.0, the highest installed here
selectedVersionsAt (demo-tool): rule=vsrHighest version=2.0.0

discoverPlugins:
  demo-plugin@2.0.0  (user)  <user root>/components/v1/demo-plugin@2.0.0
    'demo-plugin' resolves to 2.0.0, the highest installed here

ct plugins status (pluginsStatus):
  package demo-plugin 2.0.0  (user)  <user root>/components/v1/demo-plugin@2.0.0

ct --help's component scan (scanInstalledComponents):
  demo-tool@2.0.0 (user) declares cmd-v2
  cmd-v1 -> no component lists it
```

The same link placed at `<user root>/components/v1/active/<name>` is
followed (`vsrActiveSymlink`, `1.0.0`): only the link's place differs, not
the rule. `src/ct/launch/active_link_divergence_test.nim` builds this tree
and asserts each of these answers.

## The divergence, and what a user sees

If the launcher follows the link, then with `1.0.0` linked and `2.0.0`
installed:

- `ct cmd-v1` runs `demo-tool` 1.0.0, while `ct --help` and completion
  describe 2.0.0: they list `cmd-v2`, which `ct` does not route, and omit
  `cmd-v1`, which it does.
- A running CodeTracer loads `demo-plugin` 2.0.0, and `ct plugins status`
  reports 2.0.0, although the user's last `ct install` chose 1.0.0. Rolling
  back a broken plugin with `ct install demo-plugin@1.0.0` changes nothing
  CodeTracer loads; only a `.ctrc` pin or `ct uninstall demo-plugin@2.0.0`
  does. The report says "the highest installed here" and never mentions the
  link, so nothing explains the difference.

If the launcher does not follow the link (the conflicting note), `ct` and
CodeTracer agree on 2.0.0, and the link `ct install` writes is read by
neither: the rollback is ignored on both sides.

## Decision needed

When several versions of a component are installed and no `.ctrc` pin names
one, which version is the one in use?

1. **Follow the link.** CodeTracer reads `<user root>/active/<name>`, where
   `ct install` writes it, before it falls back to the highest version.
   `ct install <name>@<older>` becomes a rollback that both sides honour.
   Consequences: the mapping from a components level to its link directory
   has to be one rule shared with the launcher (the system and distribution
   levels and the `CODETRACER_COMPONENTS_PATH` entries have no user root);
   a link left naming an uninstalled version selects nothing under today's
   rule 2, which would hide an installed component; and the suites that
   place the link at `<level>/active/` (`plugin_components_test.nim`,
   `help_delegate_version_choice_test.nim`) move with it, as does
   `plat10-distribution-mutation-control.sha256`, which digests
   `plugin_components.nim`.
2. **The highest version wins.** Neither side reads the link, and
   `ct install` stops writing it or it becomes informational. If the
   launcher follows the link today, its routing changes. Simple and
   deterministic, but a rollback then needs `ct uninstall` of the newer
   version or a `.ctrc` pin, and the lexicographic order (`1.10.0` sorts
   below `1.9.0`) decides every upgrade.
3. **An explicit setting.** The version in use is whatever an explicit,
   user-level setting names, and both sides read it, with the highest
   version as the default. The closest thing today is a `.ctrc` pin, which
   both sides already read but which belongs to a project and is shadowed
   by any nearer `.ctrc`. This is the most visible choice and the most
   work: a new setting and a command to write it, a parser on both sides,
   and a migration for the `active/` links that already exist.

Recommended: **1, follow the link**, once the launcher half is measured. It
honours the choice the user already made through `ct`, it gives `ct` and
CodeTracer one answer if the launcher follows the link today (as reported),
and on CodeTracer's side it changes one function (`activeVersionAt`). If the
measurement shows that the launcher does not follow the link, option 1 needs
a launcher change as well, and option 2 becomes the cheaper way to make the
two agree.

## Verifying the launcher half

`plugin_distribution_e2e_test.nim` already drives the real launcher with a
scratch user root and a local mirror. A case there that installs a command
component at `2.0.0` and then at `1.0.0`, runs `ct cmd-v1` and `ct cmd-v2`,
and compares the version that ran with `selectedVersionsAt` would measure
both halves on one tree. It needs the launcher build that suite names
(`CODETRACER_LAUNCHER_BIN`).

## Related

`component_roots.findComponentBinary` (`component_roots.nim:112-141`, used by
`--ui=` resolution in `src/ct/launch/ui_dispatch.nim:151`) applies a third
rule: the lexicographically greatest directory that holds the binary, with
neither `.ctrc` pins nor `active` links consulted. A decision here should say
whether it covers that reader too.
