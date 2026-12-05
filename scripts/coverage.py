#!/usr/bin/env python3

# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Line coverage regression gate for SDKs tested with Swift Package Manager.

Each SDK has a baseline in scripts/coverage_baselines/<NAME>.json. It holds
the configuration (test schemes, source directories, platform) and the
measured line coverage. CI fails when an SDK's total line coverage drops below
its baseline by more than the tolerance.

Commands:
  measure  Run the SDK's test schemes with coverage and print the coverage.
  check    Fail if total line coverage dropped by more than the tolerance.
  update   Measure and write the baseline. To create a baseline, also pass
           --scheme, --source-dir, and optionally --platform.

With --from-derived-data DIR, `measure`, `check`, and `update` read the
coverage of tests that already ran with `-enableCodeCoverage YES
-derivedDataPath DIR` instead of running them. CI uses this to reuse an
existing test job.

Line counts come from `llvm-cov export` of the run's Coverage.profdata and the
test bundles, because `xccov` leaves out some Swift files. The gate compares
total line coverage; per-file numbers are recorded and the largest changes
are printed for reference.

Examples:
  scripts/coverage.py check \\
      --baseline scripts/coverage_baselines/FirebaseInstallations.json
  scripts/coverage.py update \\
      --baseline scripts/coverage_baselines/FirebaseFoo.json \\
      --scheme FooUnit --source-dir FirebaseFoo/Sources --platform macOS
"""

import argparse
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..'))
SCHEME_DIR = os.path.join(REPO_ROOT, '.swiftpm', 'xcode', 'xcshareddata',
                          'xcschemes')
SCHEME_SOURCE_DIR = os.path.join(REPO_ROOT, 'scripts', 'spm_test_schemes')
SOURCE_EXTENSIONS = ('.m', '.mm', '.c', '.cc', '.cpp', '.swift')
DEFAULT_TOLERANCE = 0.5
DESTINATIONS = {
    'macOS': 'platform=macOS',
    'iOS': 'platform=iOS Simulator,name=Firebase-iPhone-15-Pro',
    'tvOS': 'platform=tvOS Simulator,name=Firebase-Apple-TV-4K-Gen-2',
}
# How many changed files to list in reports.
MAX_CHANGED_FILES = 15


def run(command, capture=True, stderr=None):
  """Runs a command in the repository root and returns its output."""
  result = subprocess.run(command, cwd=REPO_ROOT, text=True,
                          stdout=subprocess.PIPE if capture else None,
                          stderr=stderr)
  if result.returncode != 0:
    sys.exit('Command failed ({}): {}'.format(result.returncode,
                                              ' '.join(command)))
  return result.stdout if capture else ''


def source_files(source_dirs, excludes):
  """Returns the source files to measure, relative to the repository."""
  files = []
  for source_dir in source_dirs:
    for root, _, names in os.walk(os.path.join(REPO_ROOT, source_dir)):
      for name in names:
        path = os.path.relpath(os.path.join(root, name), REPO_ROOT)
        if not name.endswith(SOURCE_EXTENSIONS):
          continue
        if any(path == e or path.startswith(e.rstrip('/') + '/')
               for e in excludes):
          continue
        files.append(path)
  return sorted(files)


def xcode_version():
  """Returns the Xcode version, for example "Xcode 26.4 (17E192)"."""
  lines = run(['xcodebuild', '-version']).strip().splitlines()
  return ' '.join(line.replace('Build version ', '(') + ')'
                  if line.startswith('Build version') else line
                  for line in lines[:2])


def deployment_target_flags():
  """Returns the deployment targets that scripts/build.sh uses for SPM."""
  match = re.match(r'Xcode (\d+)', xcode_version())
  major = int(match.group(1)) if match else 0
  return [
      'IPHONEOS_DEPLOYMENT_TARGET=15.0',
      'TVOS_DEPLOYMENT_TARGET=15.0',
      'MACOSX_DEPLOYMENT_TARGET=' + ('12.0' if major >= 27 else '11.0'),
  ]


def run_tests(config, derived_data, destination, xcodebuild_args):
  """Runs the configured schemes with coverage into derived_data."""
  os.makedirs(SCHEME_DIR, exist_ok=True)
  for scheme in config['schemes']:
    shutil.copy(os.path.join(SCHEME_SOURCE_DIR, scheme + '.xcscheme'),
                SCHEME_DIR)
  # Remove profiles from earlier runs, so only this run's are found.
  shutil.rmtree(os.path.join(derived_data, 'Build', 'ProfileData'),
                ignore_errors=True)
  for scheme in config['schemes']:
    run(['xcodebuild', 'test', '-scheme', scheme,
         '-destination', destination or DESTINATIONS[config['platform']],
         '-enableCodeCoverage', 'YES',
         '-derivedDataPath', derived_data,
         '-collect-test-diagnostics', 'never']
        + deployment_target_flags() + xcodebuild_args, capture=False)


def test_binaries(derived_data):
  """Returns the executables of the test bundles that were built."""
  binaries = []
  for bundle in glob.glob(os.path.join(derived_data, 'Build', 'Products',
                                       '*', '*.xctest')):
    name = os.path.splitext(os.path.basename(bundle))[0]
    for candidate in (os.path.join(bundle, 'Contents', 'MacOS', name),
                      os.path.join(bundle, name)):
      if os.path.isfile(candidate):
        binaries.append(candidate)
        break
  return sorted(binaries)


def read_coverage(config, derived_data):
  """Returns line coverage from the newest profile in derived_data."""
  profiles = glob.glob(os.path.join(derived_data, 'Build', 'ProfileData', '*',
                                    'Coverage.profdata'))
  if not profiles:
    sys.exit('No Coverage.profdata in {}. Run the tests with '
             '-enableCodeCoverage YES -derivedDataPath {}.'.format(
                 derived_data, derived_data))
  binaries = test_binaries(derived_data)
  if not binaries:
    sys.exit('No test bundles in {}.'.format(derived_data))
  files = source_files(config['sources'], config.get('exclude', []))
  if not files:
    sys.exit('No source files in {}.'.format(', '.join(config['sources'])))
  command = ['xcrun', 'llvm-cov', 'export', '-summary-only',
             '-instr-profile', max(profiles, key=os.path.getmtime),
             binaries[0]]
  for binary in binaries[1:]:
    command += ['-object', binary]
  report = json.loads(run(command + files))

  measured = {}
  repo_root = os.path.realpath(REPO_ROOT)
  for entry in report['data'][0]['files']:
    path = os.path.relpath(os.path.realpath(entry['filename']), repo_root)
    lines = entry['summary']['lines']
    measured[path] = {'lines': lines['count'], 'covered': lines['covered']}
  measured = {path: value for path, value in measured.items()
              if path in files}
  return {
      'config': config,
      'xcode': xcode_version(),
      'total': summarize(measured.values()),
      'files': {path: with_percent(value)
                for path, value in sorted(measured.items())},
      # Source files that no test bundle compiled on this platform, for
      # example files excluded from the targets. They don't count.
      'unmeasured': [path for path in files if path not in measured],
  }


def with_percent(counts):
  """Adds the coverage percentage to line counts."""
  percent = 0.0
  if counts['lines']:
    percent = 100.0 * counts['covered'] / counts['lines']
  return dict(counts, percent=round(percent, 2))


def summarize(values):
  """Sums line counts."""
  values = list(values)
  return with_percent({
      'lines': sum(value['lines'] for value in values),
      'covered': sum(value['covered'] for value in values),
  })


def compare(baseline, current, tolerance, baseline_path):
  """Returns (ok, report lines) comparing current coverage to the baseline."""
  lines = []
  if baseline.get('xcode') != current.get('xcode'):
    lines.append('Note: the baseline was recorded with {}, not {}. Coverage '
                 'can differ slightly between Xcode versions.'.format(
                     baseline.get('xcode'), current.get('xcode')))

  changes = []
  for path in sorted(set(baseline['files']) | set(current['files'])):
    before = baseline['files'].get(path)
    after = current['files'].get(path)
    if before is None:
      changes.append((after['percent'], 'new      {:7.2f}%  {}'.format(
          after['percent'], path)))
    elif after is None:
      changes.append((before['percent'], 'removed  {:7.2f}%  {}'.format(
          before['percent'], path)))
    elif before['percent'] != after['percent']:
      delta = after['percent'] - before['percent']
      changes.append((abs(delta), 'changed  {:7.2f}% -> {:7.2f}%  {}'.format(
          before['percent'], after['percent'], path)))
  if changes:
    lines.append('Largest per-file changes:')
    for _, text in sorted(changes, reverse=True)[:MAX_CHANGED_FILES]:
      lines.append('  ' + text)

  before = baseline['total']['percent']
  after = current['total']['percent']
  lines.append('Total line coverage: {:.2f}% ({} of {} lines); baseline '
               '{:.2f}%, tolerance {} points.'.format(
                   after, current['total']['covered'],
                   current['total']['lines'], before, tolerance))
  update = 'scripts/coverage.py update --baseline {}'.format(baseline_path)
  if after < before - tolerance:
    lines.append('error: line coverage dropped by {:.2f} points. Add tests '
                 'for the uncovered code. If the drop is intended, update '
                 'the baseline in this PR with `{}`.'.format(
                     before - after, update))
    return False, lines
  if after > before + tolerance:
    lines.append('notice: line coverage rose by {:.2f} points. Raise the '
                 'baseline with `{}`.'.format(after - before, update))
  return True, lines


def write_json(path, value):
  with open(path, 'w', encoding='utf-8') as fd:
    json.dump(value, fd, indent=2, sort_keys=True)
    fd.write('\n')


def read_json(path):
  with open(path, encoding='utf-8') as fd:
    return json.load(fd)


def main():
  parser = argparse.ArgumentParser(
      description=__doc__,
      formatter_class=argparse.RawDescriptionHelpFormatter)
  parser.add_argument('command', choices=['measure', 'check', 'update'])
  parser.add_argument('--baseline', required=True,
                      help='The SDK baseline, for example '
                      'scripts/coverage_baselines/FirebaseInstallations.json.')
  parser.add_argument('--scheme', action='append',
                      help='Test scheme from scripts/spm_test_schemes. Can be '
                      'repeated. Read from the baseline if not given.')
  parser.add_argument('--source-dir', action='append',
                      help='Directory whose code counts, relative to the '
                      'repository. Can be repeated. Read from the baseline '
                      'if not given.')
  parser.add_argument('--exclude', action='append',
                      help='File or directory to leave out. Can be repeated.')
  parser.add_argument('--platform', choices=sorted(DESTINATIONS),
                      help='Platform to measure on. Defaults to the '
                      "baseline's, or macOS.")
  parser.add_argument('--destination',
                      help='Overrides the xcodebuild destination.')
  parser.add_argument('--from-derived-data', metavar='DIR',
                      help='Read coverage from tests that already ran with '
                      '-enableCodeCoverage YES -derivedDataPath DIR.')
  parser.add_argument('--xcodebuild-arg', action='append', default=[],
                      help='Extra argument for xcodebuild. Can be repeated.')
  parser.add_argument('--tolerance', type=float, default=DEFAULT_TOLERANCE,
                      help='How many points total coverage may drop. '
                      'Defaults to %(default)s.')
  parser.add_argument('--out', help='Also write the measured coverage here.')
  parser.add_argument('--markdown', metavar='FILE',
                      help='Append the report to FILE, for example '
                      '$GITHUB_STEP_SUMMARY.')
  args = parser.parse_args()

  baseline_path = os.path.relpath(os.path.abspath(args.baseline), REPO_ROOT)
  baseline = None
  if os.path.exists(args.baseline):
    baseline = read_json(args.baseline)
  config = dict(baseline['config']) if baseline else {}
  if args.scheme:
    config['schemes'] = args.scheme
  if args.source_dir:
    config['sources'] = args.source_dir
  if args.exclude:
    config['exclude'] = args.exclude
  if args.platform:
    config['platform'] = args.platform
  config.setdefault('platform', 'macOS')
  config.setdefault('exclude', [])
  if not config.get('schemes') or not config.get('sources'):
    sys.exit('{} doesn\'t exist yet. Pass --scheme and --source-dir to create '
             'it with `update`.'.format(args.baseline))

  if args.from_derived_data:
    current = read_coverage(config, os.path.abspath(args.from_derived_data))
  else:
    with tempfile.TemporaryDirectory(prefix='coverage-') as derived_data:
      run_tests(config, derived_data, args.destination, args.xcodebuild_arg)
      current = read_coverage(config, derived_data)
  if args.out:
    write_json(args.out, current)

  if args.command == 'measure':
    print(json.dumps(current, indent=2, sort_keys=True))
    return 0
  if args.command == 'update':
    write_json(args.baseline, current)
    print('Updated {}: {:.2f}% ({} of {} lines).'.format(
        baseline_path, current['total']['percent'],
        current['total']['covered'], current['total']['lines']))
    return 0
  if baseline is None:
    sys.exit('{} doesn\'t exist. Create it with `update`.'.format(
        args.baseline))

  ok, lines = compare(baseline, current, args.tolerance, baseline_path)
  print('\n'.join(lines))
  if args.markdown:
    with open(args.markdown, 'a', encoding='utf-8') as fd:
      fd.write('\n## Line coverage: {}\n\n```\n{}\n```\n'.format(
          os.path.splitext(os.path.basename(args.baseline))[0],
          '\n'.join(lines)))
  return 0 if ok else 1


if __name__ == '__main__':
  sys.exit(main())
