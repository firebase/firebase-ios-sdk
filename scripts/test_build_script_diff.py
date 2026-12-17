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

"""Tests for build_script_diff.py.

Run with:

  python3 scripts/test_build_script_diff.py
"""

import os
import subprocess
import sys
import tempfile
import textwrap
import unittest

import build_script_diff

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(SCRIPTS_DIR, 'build_script_diff.py')

# A script with the layout of scripts/build.sh.
SCRIPT = textwrap.dedent('''\
    #!/usr/bin/env bash
    set -euo pipefail

    if [[ $# -lt 1 ]]; then
      cat 1>&2 <<EOF
    USAGE: $0 product [platform] [method]
    product can be one of:
      Alpha
      Beta
    EOF
      exit 1
    fi

    product="$1"
    platform="$2"
    method="$3"

    function shared() {
      echo shared
    }

    case "$product-$platform-$method" in
      Alpha-*-xcodebuild | AlphaPlus-*-xcodebuild)
          shared
          echo alpha
          ;;

      # A comment about Beta.
      Beta-iOS-*)
        echo beta
        ;;

      *-*-spm)
        echo spm
        ;;

      *)
        echo "unknown" 1>&2
        exit 1
        ;;
    esac

    echo done
    ''')

GAMMA_BRANCH = '''\
  # Gamma is new.
  Gamma-*-*)
    echo gamma
    ;;

'''


def code(text, *invocations):
  return build_script_diff.invoked_code(text, invocations)


class InvokedCodeTest(unittest.TestCase):

  def assertSameCode(self, text, *invocations):
    self.assertNotEqual(text, SCRIPT, 'the test did not change the script')
    self.assertEqual(code(text, *invocations), code(SCRIPT, *invocations))

  def assertDifferentCode(self, text, *invocations):
    self.assertNotEqual(code(text, *invocations), code(SCRIPT, *invocations))

  def test_includes_shared_code_and_the_selected_branch(self):
    lines = code(SCRIPT, 'Alpha-iOS-xcodebuild')
    self.assertIn('  echo shared', lines)
    self.assertIn('      echo alpha', lines)
    self.assertIn('echo done', lines)
    self.assertNotIn('    echo beta', lines)
    self.assertNotIn('    echo spm', lines)

  def test_another_pattern_of_a_label_selects_the_branch(self):
    self.assertIn('      echo alpha', code(SCRIPT, 'AlphaPlus-tvOS-xcodebuild'))

  def test_first_matching_branch_wins(self):
    lines = code(SCRIPT, 'Beta-iOS-spm')
    self.assertIn('    echo beta', lines)
    self.assertNotIn('    echo spm', lines)

  def test_unmatched_invocation_selects_the_default_branch(self):
    lines = code(SCRIPT, 'Gamma-iOS-xcodebuild')
    self.assertIn('    echo "unknown" 1>&2', lines)
    self.assertNotIn('      echo alpha', lines)

  def test_branch_with_a_nested_case_statement(self):
    nested = ('    case "$platform" in\n'
              '      iOS)\n'
              '        echo nested\n'
              '        ;;\n'
              '    esac\n'
              '    echo beta\n')
    lines = code(SCRIPT.replace('    echo beta\n', nested), 'Beta-iOS-test')
    self.assertIn('        echo nested', lines)
    self.assertIn('    echo beta', lines)
    self.assertNotIn('    echo spm', lines)

  def test_change_to_another_branch_is_ignored(self):
    text = SCRIPT.replace('echo beta', 'echo beta2')
    self.assertSameCode(text, 'Alpha-iOS-xcodebuild', 'Delta-iOS-spm')

  def test_change_to_the_selected_branch_counts(self):
    text = SCRIPT.replace('echo alpha', 'echo alpha2')
    self.assertDifferentCode(text, 'Alpha-iOS-xcodebuild')

  def test_change_to_the_default_branch_counts_when_selected(self):
    text = SCRIPT.replace('"unknown"', '"unsupported"')
    self.assertDifferentCode(text, 'Gamma-iOS-xcodebuild')
    self.assertSameCode(text, 'Alpha-iOS-xcodebuild')

  def test_change_before_the_case_statement_counts(self):
    text = SCRIPT.replace('echo shared', 'echo shared2')
    self.assertDifferentCode(text, 'Beta-iOS-test')

  def test_change_after_the_case_statement_counts(self):
    text = SCRIPT.replace('echo done', 'echo finished')
    self.assertDifferentCode(text, 'Beta-iOS-test')

  def test_usage_message_is_ignored(self):
    text = SCRIPT.replace('  Beta\n', '  Beta\n  Gamma\n')
    self.assertSameCode(text, 'Alpha-iOS-xcodebuild')

  def test_new_branch_for_another_product_is_ignored(self):
    text = SCRIPT.replace('  Beta\n', '  Beta\n  Gamma\n')
    text = text.replace('  *-*-spm)\n', GAMMA_BRANCH + '  *-*-spm)\n')
    self.assertIn('echo gamma', text)
    self.assertSameCode(text, 'Alpha-iOS-xcodebuild', 'Beta-iOS-test',
                        'Delta-iOS-spm')

  def test_new_branch_that_matches_the_invocation_counts(self):
    text = SCRIPT.replace('  *-*-spm)\n', GAMMA_BRANCH + '  *-*-spm)\n')
    self.assertDifferentCode(text, 'Gamma-iOS-spm')

  def test_comment_between_branches_is_ignored(self):
    text = SCRIPT.replace('# A comment about Beta.', '# Another comment.')
    self.assertSameCode(text, 'Alpha-iOS-xcodebuild', 'Beta-iOS-test')

  def test_usage_block_with_an_else_branch_is_kept(self):
    with_else = SCRIPT.replace('  exit 1\nfi\n',
                               '  exit 1\nelse\n  echo args\nfi\n')
    self.assertIn('  echo args', code(with_else, 'Alpha-iOS-xcodebuild'))
    self.assertIn('  Alpha', code(with_else, 'Alpha-iOS-xcodebuild'))
    self.assertNotIn('  Alpha', code(SCRIPT, 'Alpha-iOS-xcodebuild'))

  def test_project_variable_name(self):
    text = SCRIPT.replace('$product-', '$project-')
    self.assertIn('    echo beta', code(text, 'Beta-iOS-test'))


class LayoutTest(unittest.TestCase):

  def assertLayoutError(self, text):
    self.assertNotEqual(text, SCRIPT, 'the test did not change the script')
    with self.assertRaises(build_script_diff.LayoutError):
      code(text, 'Alpha-iOS-xcodebuild')

  def test_no_case_statement(self):
    self.assertLayoutError('#!/usr/bin/env bash\necho hello\n')

  def test_two_case_statements(self):
    self.assertLayoutError(SCRIPT + SCRIPT)

  def test_case_statement_without_esac(self):
    self.assertLayoutError(SCRIPT.replace('\nesac\n', '\n'))

  def test_branch_without_terminator(self):
    self.assertLayoutError(SCRIPT.replace('    echo beta\n    ;;\n',
                                          '    echo beta\n'))

  def test_fall_through_terminator(self):
    self.assertLayoutError(SCRIPT.replace('    echo beta\n    ;;\n',
                                          '    echo beta\n    ;&\n'))

  def test_code_between_branches(self):
    self.assertLayoutError(SCRIPT.replace('  # A comment about Beta.\n',
                                          '  echo stray\n'))

  def test_pattern_that_is_not_understood(self):
    # The Beta branch would otherwise be read as part of the Alpha branch.
    self.assertLayoutError(SCRIPT.replace('  Beta-iOS-*)', '  Beta-[a-z]OS-*)'))

  def test_branch_code_that_is_not_indented(self):
    self.assertLayoutError(SCRIPT.replace('    echo beta\n', 'echo beta\n'))


class RepositoryScriptsTest(unittest.TestCase):
  """The scripts that sdk.firestore.yml compares must have the layout."""

  def parse(self, name):
    with open(os.path.join(SCRIPTS_DIR, name), encoding='utf-8') as script:
      return build_script_diff.parse(script.read().splitlines())

  def test_build_sh(self):
    before, branches, _ = self.parse('build.sh')
    self.assertGreater(len(branches), 1)
    # The usage message is found, so adding a product doesn't count.
    self.assertLess(len(build_script_diff.without_usage(before)), len(before))

  def test_install_prereqs_sh(self):
    _, branches, _ = self.parse('install_prereqs.sh')
    self.assertGreater(len(branches), 1)


class CommandLineTest(unittest.TestCase):

  def setUp(self):
    self.directory = tempfile.TemporaryDirectory()
    self.addCleanup(self.directory.cleanup)
    self.root = self.directory.name
    os.mkdir(os.path.join(self.root, 'scripts'))
    self.write('scripts/build.sh', SCRIPT)
    self.write('scripts/plain.sh', 'echo one\n')
    self.git('init', '--quiet')
    self.git('add', '.')
    self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.com',
             '-c', 'commit.gpgsign=false', 'commit', '--quiet', '-m', 'Base')

  def git(self, *args):
    subprocess.run(('git',) + args, cwd=self.root, check=True,
                   stdout=subprocess.DEVNULL)

  def write(self, path, text):
    with open(os.path.join(self.root, path), 'w', encoding='utf-8') as script:
      script.write(text)

  def run_tool(self, *args):
    return subprocess.run((sys.executable, TOOL) + args, cwd=self.root,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          encoding='utf-8')

  def compare(self, *scripts):
    args = ['--base', 'HEAD']
    for script in scripts or ('scripts/build.sh',):
      args += ['--script', script]
    return self.run_tool(*args, 'Alpha-iOS-xcodebuild', 'Delta-iOS-spm')

  def test_no_change(self):
    result = self.compare()
    self.assertEqual(result.returncode, 0, result.stderr)
    self.assertIn('no change', result.stdout)

  def test_change_to_another_branch(self):
    self.write('scripts/build.sh', SCRIPT.replace('echo beta', 'echo beta2'))
    self.assertEqual(self.compare().returncode, 0)

  def test_change_to_a_selected_branch(self):
    self.write('scripts/build.sh', SCRIPT.replace('echo spm', 'echo spm2'))
    result = self.compare()
    self.assertEqual(result.returncode, 1, result.stderr)
    self.assertIn('-    echo spm\n+    echo spm2\n', result.stdout)

  def test_change_to_one_of_several_scripts(self):
    self.write('scripts/build.sh', SCRIPT.replace('echo done', 'echo end'))
    result = self.compare('scripts/plain.sh', 'scripts/build.sh')
    self.assertEqual(result.returncode, 1, result.stderr)
    self.assertIn('+echo end', result.stdout)

  def test_script_without_the_layout_compares_the_whole_file(self):
    result = self.compare('scripts/plain.sh')
    self.assertEqual(result.returncode, 0, result.stderr)
    self.assertIn('Comparing the whole file', result.stdout)
    self.write('scripts/plain.sh', 'echo two\n')
    self.assertEqual(self.compare('scripts/plain.sh').returncode, 1)

  def test_script_that_loses_the_layout(self):
    self.write('scripts/build.sh', SCRIPT.replace('    echo beta\n    ;;\n',
                                                  '    echo beta\n'))
    result = self.compare()
    self.assertEqual(result.returncode, 1, result.stderr)
    self.assertIn('has no `;;` line', result.stdout)

  def test_new_script(self):
    self.write('scripts/new.sh', SCRIPT)
    self.assertEqual(self.compare('scripts/new.sh').returncode, 1)

  def test_deleted_script(self):
    os.remove(os.path.join(self.root, 'scripts/build.sh'))
    self.assertEqual(self.compare().returncode, 1)

  def test_missing_script(self):
    result = self.compare('scripts/missing.sh')
    self.assertEqual(result.returncode, 2)
    self.assertIn('scripts/missing.sh is in neither', result.stderr)

  def test_unknown_base(self):
    result = self.run_tool('--base', 'HEAD^1', '--script', 'scripts/build.sh',
                           'Alpha-iOS-xcodebuild')
    self.assertEqual(result.returncode, 2)
    self.assertIn('`HEAD^1` is not a commit', result.stderr)

  def test_no_invocations(self):
    result = self.run_tool('--base', 'HEAD', '--script', 'scripts/build.sh')
    self.assertEqual(result.returncode, 2)


if __name__ == '__main__':
  unittest.main()
