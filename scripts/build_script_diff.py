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

"""Reports whether the code that given build script invocations run changed.

scripts/build.sh and scripts/install_prereqs.sh serve every product. Each has
shared code and one `case "$product-$platform-$method"` statement with a
branch per product, so a workflow that watches the whole file also runs when
only another product's branch changes.

This script compares scripts with their versions at a base revision, looking
only at the code that the given invocations can run:

  * everything outside the `case` statement, except the block that prints the
    usage message, which runs only when the script gets no arguments;
  * for each invocation, the first branch with a pattern that matches it.

An invocation is the value that the `case` statement matches. For
`scripts/build.sh Firestore iOS xcodebuild`, it is `Firestore-iOS-xcodebuild`.

If a script doesn't have this layout, the whole file is compared.

Exit status, like `diff`: 0 if nothing that the invocations run changed, 1 if
something did (the differences are printed), and 2 if the comparison failed.

Example, in a checkout of a pull request's merge commit:

  scripts/build_script_diff.py --base 'HEAD^1' --script scripts/build.sh \\
      Firestore-macOS-cmake Firestore-iOS-xcodebuild
"""

import argparse
import difflib
import fnmatch
import os
import re
import subprocess
import sys

# The statement that selects a branch for an invocation. scripts/build.sh
# calls its first argument "product"; scripts/install_prereqs.sh, "project".
CASE_START = re.compile(r'case "\$(product|project)-\$platform-\$method" in')

# A branch label: patterns separated by "|", indented by two spaces. Only
# patterns made of literal characters, "*", and "?" are understood.
LABEL = re.compile(r'  ([\w.*?-][\w.*?| -]*)\)')

# The first line of the block that prints the usage message and exits.
USAGE_START = 'if [[ $# -lt 1 ]]; then'


class LayoutError(Exception):
  """A script doesn't have the layout that this tool understands."""


def is_blank_or_comment(line):
  stripped = line.strip()
  return not stripped or stripped.startswith('#')


def parse(lines):
  """Splits a script at its `case "$product-$platform-$method"` statement.

  Args:
    lines: The lines of the script.

  Returns:
    A tuple (before, branches, after). `before` is the lines up to and
    including the `case` line, and `after` is the lines from `esac` on.
    `branches` has a (patterns, lines) tuple for each branch, in order, where
    `lines` runs from the branch's label to its `;;`.

  Raises:
    LayoutError: The script doesn't have the expected layout.
  """
  starts = [i for i, line in enumerate(lines) if CASE_START.fullmatch(line)]
  if len(starts) != 1:
    raise LayoutError('expected one `case "$product-$platform-$method" in` '
                      'line, found %d' % len(starts))
  start = starts[0]
  if 'esac' not in lines[start:]:
    raise LayoutError('no `esac` line ends the `case` statement')
  end = lines.index('esac', start)

  labels = [i for i in range(start + 1, end) if LABEL.fullmatch(lines[i])]
  if not labels:
    raise LayoutError('the `case` statement has no branches')

  branches = []
  between = lines[start + 1:labels[0]]
  for label, next_label in zip(labels, labels[1:] + [end]):
    terminators = [i for i in range(label + 1, next_label)
                   if lines[i].strip() == ';;']
    if not terminators:
      raise LayoutError('the branch `%s` has no `;;` line'
                        % lines[label].strip())
    last = terminators[-1]
    # A branch's code is indented more than its label. A line that isn't is
    # probably the label of another branch, with a pattern that this tool
    # doesn't understand.
    for line in lines[label + 1:last + 1]:
      if not is_blank_or_comment(line) and not line.startswith('   '):
        raise LayoutError('unexpected line in the branch `%s`: %s'
                          % (lines[label].strip(), line.strip()))
    patterns = LABEL.fullmatch(lines[label]).group(1).split('|')
    branches.append(([pattern.strip() for pattern in patterns],
                     lines[label:last + 1]))
    between.extend(lines[last + 1:next_label])

  # Anything else between branches would be code that isn't in any branch.
  for line in between:
    if not is_blank_or_comment(line):
      raise LayoutError('unexpected line between branches: ' + line.strip())
  return lines[:start + 1], branches, lines[end:]


def without_usage(lines):
  """Returns the lines without the block that prints the usage message.

  That block runs only when the script gets no arguments, so it can't affect
  an invocation. It lists every product, so it changes whenever a product is
  added or removed.
  """
  if USAGE_START not in lines:
    return lines
  start = lines.index(USAGE_START)
  if 'fi' not in lines[start:]:
    return lines
  end = lines.index('fi', start)
  if any(line == 'else' or line.startswith('elif ')
         for line in lines[start:end]):
    return lines
  return lines[:start] + lines[end + 1:]


def invoked_code(text, invocations):
  """Returns the lines of a script that the invocations can run.

  Raises:
    LayoutError: The script doesn't have the expected layout.
  """
  before, branches, after = parse(text.splitlines())
  selected = set()
  for invocation in invocations:
    # Like `case`, take the first branch that matches.
    for index, (patterns, _) in enumerate(branches):
      if any(fnmatch.fnmatchcase(invocation, pattern)
             for pattern in patterns):
        selected.add(index)
        break
  code = without_usage(before)
  for index in sorted(selected):
    code = code + branches[index][1]
  return code + after


def git(*args):
  return subprocess.run(('git',) + args, stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE, encoding='utf-8')


def base_content(base, path):
  """Returns a file's content at the base revision, or None if it's absent."""
  result = git('show', '%s:./%s' % (base, path))
  return result.stdout if result.returncode == 0 else None


def head_content(path):
  """Returns a file's content in the working tree, or None if it's absent."""
  if not os.path.isfile(path):
    return None
  with open(path, encoding='utf-8') as script:
    return script.read()


def print_changes(path, base_text, head_text, invocations):
  """Prints how the code that the invocations run differs between versions.

  Args:
    path: The script's path, for messages.
    base_text: The script's content at the base revision, or None.
    head_text: The script's content in the working tree, or None.
    invocations: The invocations to compare the code for.

  Returns:
    Whether the code differs.
  """
  versions = []
  for name, text in (('base', base_text), ('working tree', head_text)):
    if text is None:
      print('%s: not in the %s' % (path, name))
      versions.append([])
      continue
    try:
      versions.append(invoked_code(text, invocations))
    except LayoutError as error:
      print('%s (%s): %s. Comparing the whole file.' % (path, name, error))
      versions.append(text.splitlines())

  diff = list(difflib.unified_diff(versions[0], versions[1],
                                   path + ' (base)', path, lineterm=''))
  if not diff and (base_text is None) == (head_text is None):
    print('%s: no change to the code that the invocations run' % path)
    return False
  for line in diff:
    print(line)
  return True


def main():
  parser = argparse.ArgumentParser(
      description=__doc__,
      formatter_class=argparse.RawDescriptionHelpFormatter)
  parser.add_argument('--base', required=True,
                      help='the git revision to compare with, such as HEAD^1')
  parser.add_argument('--script', dest='scripts', action='append',
                      required=True, metavar='PATH',
                      help='a script to compare, as a path relative to the '
                           'current directory; repeat to compare several')
  parser.add_argument('invocations', nargs='+', metavar='INVOCATION',
                      help='a product-platform-method value, such as '
                           'Firestore-iOS-xcodebuild')
  args = parser.parse_args()

  verify = git('rev-parse', '--verify', '--quiet', args.base + '^{commit}')
  if verify.returncode != 0:
    print('error: `%s` is not a commit in this repository' % args.base,
          file=sys.stderr)
    return 2

  changed = False
  for path in args.scripts:
    base_text = base_content(args.base, path)
    head_text = head_content(path)
    if base_text is None and head_text is None:
      print('error: %s is in neither `%s` nor the working tree'
            % (path, args.base), file=sys.stderr)
      return 2
    if print_changes(path, base_text, head_text, args.invocations):
      changed = True
  return 1 if changed else 0


if __name__ == '__main__':
  sys.exit(main())
