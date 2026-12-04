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

"""Compares the tests run by CocoaPods and by Swift Package Manager.

Before an SDK's CocoaPods CI jobs are removed, every test that its CocoaPods
test specs run should also run with SPM. This script reads the test results
from xcodebuild result bundles (`.xcresult`) of both runs and matches tests by
their `Suite/testName` identifier.

It fails when a test that ran with CocoaPods (passed, failed, or expected
failure) is missing from the SPM results or was skipped there, unless the test
matches a pattern in the allowlist file. Tests that only run with SPM, and test
failures on either side, are reported but don't fail the check.

Allowlist format, one entry per line:
  <Suite/testName or fnmatch pattern>  # <reason>

Usage:
  compare_test_results.py --cocoapods A.xcresult [...] --spm B.xcresult [...]
      [--allowlist FILE ...] [--markdown FILE]
"""

import argparse
import fnmatch
import json
import subprocess
import sys

RAN = ('Passed', 'Failed', 'Expected Failure')


def load_tests(result_bundle):
  """Returns {test identifier: result} for every test case in a bundle."""
  output = subprocess.check_output([
      'xcrun', 'xcresulttool', 'get', 'test-results', 'tests', '--path',
      result_bundle
  ])
  tests = {}

  def walk(node, suite):
    node_type = node.get('nodeType')
    if node_type == 'Test Case':
      identifier = node.get('nodeIdentifier') or '%s/%s' % (suite,
                                                            node.get('name'))
      tests[identifier] = node.get('result', 'unknown')
      return
    if node_type == 'Test Suite':
      suite = node.get('name', suite)
    for child in node.get('children', []):
      walk(child, suite)

  for node in json.loads(output).get('testNodes', []):
    walk(node, '')
  return tests


def merge(bundles):
  """Merges results from several bundles. A run result wins over a skip."""
  merged = {}
  for bundle in bundles:
    for identifier, result in load_tests(bundle).items():
      if identifier not in merged or result in RAN:
        merged[identifier] = result
  return merged


def load_allowlists(filenames):
  entries = []
  for filename in filenames:
    entries.extend(load_allowlist(filename))
  return entries


def load_allowlist(filename):
  entries = []
  with open(filename, encoding='utf-8') as fd:
    for number, raw in enumerate(fd, 1):
      line = raw.strip()
      if not line or line.startswith('#'):
        continue
      pattern, _, reason = line.partition('#')
      pattern = pattern.strip()
      if not reason.strip():
        sys.exit('%s:%d: allowlist entry needs a "# reason"' %
                 (filename, number))
      entries.append((pattern, reason.strip()))
  return entries


def allowlist_match(identifier, allowlist):
  """Returns the first (pattern, reason) entry that matches, or None."""
  for pattern, reason in allowlist:
    if fnmatch.fnmatchcase(identifier, pattern):
      return pattern, reason
  return None


def count(tests, results):
  return sum(1 for r in tests.values() if r in results)


def main():
  parser = argparse.ArgumentParser(
      description=__doc__.split('\n\n')[0],
      formatter_class=argparse.RawDescriptionHelpFormatter)
  parser.add_argument('--cocoapods', nargs='+', required=True,
                      metavar='XCRESULT')
  parser.add_argument('--spm', nargs='+', required=True, metavar='XCRESULT')
  parser.add_argument('--allowlist', metavar='FILE', action='append',
                      default=[], help='may be repeated')
  parser.add_argument('--markdown', metavar='FILE',
                      help='also append a Markdown report to FILE, for '
                      'example $GITHUB_STEP_SUMMARY')
  args = parser.parse_args()

  cocoapods = merge(args.cocoapods)
  spm = merge(args.spm)
  allowlist = load_allowlists(args.allowlist)

  # A run that crashed before any test ran (for example, a test host that
  # failed to launch) is reported as a single failed pseudo-test. Comparing it
  # would report every test as a gap, so stop instead.
  for name, tests in (('CocoaPods', cocoapods), ('SPM', spm)):
    if not count(tests, ('Passed',)):
      print('error: no %s test passed, so the %s run probably failed '
            'before running tests. Results:' % (name, name))
      for identifier, result in sorted(tests.items()):
        print('- %s: %s' % (identifier, result))
      return 2

  missing, skipped, allowed = [], [], []
  matched_patterns = set()
  for identifier in sorted(cocoapods):
    if cocoapods[identifier] not in RAN:
      continue
    spm_result = spm.get(identifier)
    if spm_result in RAN:
      continue
    match = allowlist_match(identifier, allowlist)
    if match:
      matched_patterns.add(match[0])
      allowed.append((identifier, spm_result or 'missing', match[1]))
    elif spm_result is None:
      missing.append(identifier)
    else:
      skipped.append(identifier)
  spm_only = sorted(i for i in spm if i not in cocoapods and spm[i] in RAN)
  failures = sorted(
      ('CocoaPods', i) for i, r in cocoapods.items() if r == 'Failed') + sorted(
          ('SPM', i) for i, r in spm.items() if r == 'Failed')
  unused = [p for p, _ in allowlist if p not in matched_patterns]

  lines = []
  lines.append('| | Tests | Ran | Skipped | Failed |')
  lines.append('|---|---|---|---|---|')
  for name, tests in (('CocoaPods', cocoapods), ('SPM', spm)):
    lines.append('| %s | %d | %d | %d | %d |' %
                 (name, len(tests), count(tests, RAN),
                  count(tests, ('Skipped',)), count(tests, ('Failed',))))
  lines.append('')

  def section(title, items):
    lines.append('%s: %d' % (title, len(items)))
    for item in items:
      lines.append('- %s' % item)
    lines.append('')

  section('Ran with CocoaPods but missing from SPM', missing)
  section('Ran with CocoaPods but skipped with SPM', skipped)
  section('Allowed differences',
          ['%s (%s): %s' % entry for entry in allowed])
  section('Only run with SPM', spm_only)
  section('Test failures (not counted as gaps)',
          ['%s: %s' % entry for entry in failures])
  if unused:
    section('Allowlist entries that matched nothing', unused)

  ok = not missing and not skipped
  lines.append('Result: %s' % (
      'OK, every test that ran with CocoaPods also ran with SPM.' if ok else
      'FAILED, %d test(s) ran with CocoaPods but not with SPM.' %
      (len(missing) + len(skipped))))
  report = '\n'.join(lines)
  print(report)
  if args.markdown:
    with open(args.markdown, 'a', encoding='utf-8') as fd:
      fd.write('## CocoaPods vs SPM test reconciliation\n\n%s\n' % report)
  return 0 if ok else 1


if __name__ == '__main__':
  sys.exit(main())
