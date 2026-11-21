'use strict';

// Runs the Jest 29 CLI that is nested under jest/node_modules for a worktree.
// Usage: node run-jest29.cjs <sourceDir> [extra jest args...]

const fs = require('fs');
const path = require('path');

const sourceDir = path.resolve(process.argv[2] || process.cwd());
const extraArgs = process.argv.slice(3);

// The top-level jest-cli is SPFx's Jest 25, so only the nested Jest 29 CLI is accepted.
function resolveCli(nodeModules) {
  const nested = path.join(nodeModules, 'jest', 'node_modules', 'jest-cli');
  if (fs.existsSync(path.join(nested, 'package.json'))) {
    return nested;
  }
  throw new Error(
    'Jest 29 CLI not found at jest/node_modules/jest-cli under ' + nodeModules
  );
}

const linkedModules = path.join(sourceDir, 'node_modules');
if (!fs.existsSync(linkedModules)) {
  throw new Error('node_modules missing at ' + linkedModules);
}

const nodeModules = fs.realpathSync(linkedModules);
const installRoot = path.dirname(nodeModules);
const cli = resolveCli(nodeModules);
const pkg = JSON.parse(fs.readFileSync(path.join(cli, 'package.json'), 'utf8'));
if (!String(pkg.version).startsWith('29.')) {
  throw new Error('Expected Jest 29 CLI, found ' + pkg.version + ' at ' + cli);
}

const config = path.join(sourceDir, 'jest.config.js');
// cwd must be the physical install (npm cache or the real repo), not a
// worktree/junction. Otherwise import-local/require resolution still loads
// SPFx's hoisted jest-cli@25 and jsdom 29 crashes on testEnvironmentOptions.
process.chdir(installRoot);
process.argv = [
  process.execPath,
  path.join(cli, 'bin', 'jest.js'),
  '--coverage=false',
  '--watchAll=false',
  '--rootDir=' + sourceDir,
];
if (fs.existsSync(config)) {
  process.argv.push('--config=' + config);
}
// Worktrees are always a cold ts-jest compile (cache keys embed the worktree
// path), so suites take far longer than in the main checkout and the default
// 5000ms per-test timeout produces false failures under that load.
if (!extraArgs.some((a) => a.startsWith('--testTimeout'))) {
  process.argv.push('--testTimeout=20000');
}
process.argv.push(...extraArgs);

// Load the package entry, not bin/jest.js (bin calls import-local).
require(cli).run();
