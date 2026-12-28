// Runs webpack.config.js through webpack's own interface.
//
// The build step in repro.nim uses this instead of webpack-cli because the
// CLI sets the process title. On macOS node then asks LaunchServices for it,
// which Reprobuild refuses inside a build step and reports as network access,
// so the step failed after a good build. Remove this file and call
// `node_modules/webpack/bin/webpack.js` again once reprobuild-pm's issue
// 2026-12-28-a-node-step-that-sets-its-title-fails-as-network-access-on-macos
// is resolved.
'use strict';

const path = require('path');
const webpack = require('webpack');

const root = path.resolve(__dirname, '..');
process.chdir(root);

webpack(require(path.join(root, 'webpack.config.js')), (err, stats) => {
  if (err) {
    console.error(err.stack || err);
    process.exitCode = 2;
    return;
  }
  console.log(stats.toString({ colors: false }));
  if (stats.hasErrors()) process.exitCode = 1;
});
