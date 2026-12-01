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

"""Extracts suite, test, argument, and retry timings from .xcresult bundles.

USAGE:
  xcresult_test_timings.py --path <result_bundle.xcresult> [options]
  xcresult_test_timings.py --project <path> --scheme <scheme> [options]
"""

import argparse
from dataclasses import dataclass, field
import json
import os
import re
import subprocess
import sys
from typing import Any, Optional

import xcresult_logs

_WRAPPER_SUITE_NAMES = frozenset({'All tests', 'Selected tests'})
_ATTEMPT_NODE_TYPES = frozenset({'Repetition', 'Test Case Run'})
_WRAPPER_NODE_TYPES = frozenset({
    'Repetition',
    'Device',
    'Test Plan Configuration',
    'Test Case Run',
})


@dataclass
class AttemptTiming:
  name: str
  result: str
  duration_seconds: float


@dataclass
class InvocationTiming:
  suite: str
  test_name: str
  arguments: str
  result: str
  duration_seconds: float
  attempts: list[AttemptTiming] = field(default_factory=list)

  @property
  def attempt_count(self) -> int:
    return max(1, len(self.attempts))

  @property
  def retry_count(self) -> int:
    return max(0, self.attempt_count - 1)


@dataclass
class SuiteSummary:
  suite: str
  invocations: int = 0
  passed: int = 0
  failed: int = 0
  skipped: int = 0
  expected_failures: int = 0
  retries: int = 0
  duration_seconds: float = 0.0


@dataclass
class RunSummary:
  title: str
  result: str
  wall_clock_seconds: Optional[float]
  total_tests: int
  passed_tests: int
  failed_tests: int
  skipped_tests: int
  expected_failures: int = 0


def run_xcresulttool_json(
    subcommand: list[str], xcresult_path: str
) -> dict[str, Any]:
  cmd = ['xcrun', 'xcresulttool', 'get', *subcommand, '--path', xcresult_path]
  output = subprocess.check_output(cmd)
  return json.loads(output)


def _is_number(value: Any) -> bool:
  return isinstance(value, (int, float)) and not isinstance(value, bool)


def _is_int(value: Any) -> bool:
  return isinstance(value, int) and not isinstance(value, bool)


def _node_duration(node: dict[str, Any]) -> Optional[float]:
  value = node.get('durationInSeconds')
  if _is_number(value):
    return float(value)
  return None


def _resolve_duration(
    node: dict[str, Any],
    attempts: Optional[list[AttemptTiming]] = None,
) -> float:
  direct = _node_duration(node)
  if direct is not None:
    return direct
  if attempts:
    return sum(a.duration_seconds for a in attempts)
  total = 0.0
  for child in node.get('children') or []:
    total += _resolve_duration(child)
  return total


def _extract_attempts(node: dict[str, Any]) -> list[AttemptTiming]:
  attempts: list[AttemptTiming] = []
  for child in node.get('children') or []:
    node_type = child.get('nodeType')
    if node_type in _ATTEMPT_NODE_TYPES:
      duration = _node_duration(child)
      if duration is None:
        nested = _extract_attempts(child)
        duration = (
            sum(a.duration_seconds for a in nested)
            if nested
            else _resolve_duration(child)
        )
      attempts.append(
          AttemptTiming(
              name=child.get('name') or node_type,
              result=child.get('result') or 'unknown',
              duration_seconds=duration,
          )
      )
    elif node_type in _WRAPPER_NODE_TYPES:
      attempts.extend(_extract_attempts(child))
  return attempts


def _collect_wrapped_arguments(
    node: dict[str, Any],
    scope_path: tuple[tuple[str, str], ...],
    enclosing_attempts: tuple[dict[str, Any], ...],
    collected: list[
        tuple[
            tuple[tuple[str, str], ...],
            tuple[dict[str, Any], ...],
            dict[str, Any],
        ]
    ],
) -> None:
  for child in node.get('children') or []:
    node_type = child.get('nodeType')
    if node_type == 'Arguments':
      collected.append((scope_path, enclosing_attempts, child))
    elif node_type in _ATTEMPT_NODE_TYPES:
      _collect_wrapped_arguments(
          child,
          scope_path,
          (*enclosing_attempts, child),
          collected,
      )
    elif node_type in _WRAPPER_NODE_TYPES:
      scope_entry = (
          node_type or '',
          child.get('nodeIdentifier') or child.get('name') or '',
      )
      _collect_wrapped_arguments(
          child,
          (*scope_path, scope_entry),
          enclosing_attempts,
          collected,
      )


def _walk_test_nodes(
    nodes: list[dict[str, Any]],
    suite_stack: list[str],
    invocations: list[InvocationTiming],
) -> None:
  for node in nodes:
    node_type = node.get('nodeType')
    name = node.get('name') or ''
    children = node.get('children') or []

    if node_type == 'Test Suite':
      next_stack = suite_stack
      if name and name not in _WRAPPER_SUITE_NAMES:
        next_stack = [*suite_stack, name]
      _walk_test_nodes(children, next_stack, invocations)
      continue

    if node_type == 'Test Case':
      suite_name = '.'.join(suite_stack) if suite_stack else '(root)'
      test_result = node.get('result') or 'unknown'
      collected_args: list[
          tuple[
              tuple[tuple[str, str], ...],
              tuple[dict[str, Any], ...],
              dict[str, Any],
          ]
      ] = []
      _collect_wrapped_arguments(node, (), (), collected_args)
      if collected_args:
        grouped_invocations: dict[
            tuple[tuple[tuple[str, str], ...], str], InvocationTiming
        ] = {}
        for scope_path, enclosing_attempts, arg_node in collected_args:
          arg_name = arg_node.get('name') or ''
          if enclosing_attempts:
            attempt_node = enclosing_attempts[-1]
            inner_attempts = _extract_attempts(arg_node)
            duration = _resolve_duration(arg_node, inner_attempts)
            attempt_result = (
                arg_node.get('result')
                or attempt_node.get('result')
                or test_result
            )
            attempt = AttemptTiming(
                name=attempt_node.get('name')
                or attempt_node.get('nodeType')
                or 'Attempt',
                result=attempt_result,
                duration_seconds=duration,
            )
            key = (scope_path, arg_name)
            existing = grouped_invocations.get(key)
            if existing is None:
              inv = InvocationTiming(
                  suite=suite_name,
                  test_name=name,
                  arguments=arg_name,
                  result=attempt_result,
                  duration_seconds=duration,
                  attempts=[attempt],
              )
              grouped_invocations[key] = inv
              invocations.append(inv)
            else:
              existing.attempts.append(attempt)
              existing.duration_seconds += duration
              existing.result = attempt_result
          else:
            attempts = _extract_attempts(arg_node)
            duration = _resolve_duration(arg_node, attempts)
            invocations.append(
                InvocationTiming(
                    suite=suite_name,
                    test_name=name,
                    arguments=arg_name,
                    result=arg_node.get('result') or test_result,
                    duration_seconds=duration,
                    attempts=attempts,
                )
            )
      else:
        attempts = _extract_attempts(node)
        duration = _resolve_duration(node, attempts)
        invocations.append(
            InvocationTiming(
                suite=suite_name,
                test_name=name,
                arguments='',
                result=test_result,
                duration_seconds=duration,
                attempts=attempts,
            )
        )
      continue

    if children:
      _walk_test_nodes(children, suite_stack, invocations)


def parse_invocations(tests_payload: dict[str, Any]) -> list[InvocationTiming]:
  invocations: list[InvocationTiming] = []
  _walk_test_nodes(tests_payload.get('testNodes') or [], [], invocations)
  return invocations


def parse_run_summary(
    summary_payload: dict[str, Any],
    invocations: list[InvocationTiming],
    title: str,
) -> RunSummary:
  start_time = summary_payload.get('startTime')
  finish_time = summary_payload.get('finishTime')
  wall_clock: Optional[float] = None
  if _is_number(start_time) and _is_number(finish_time):
    wall_clock = max(0.0, float(finish_time) - float(start_time))

  passed = summary_payload.get('passedTests')
  failed = summary_payload.get('failedTests')
  skipped = summary_payload.get('skippedTests')
  expected_failures = summary_payload.get('expectedFailures')
  total = summary_payload.get('totalTestCount')

  if not _is_int(total):
    total = len(invocations)
  if not _is_int(passed):
    passed = sum(1 for inv in invocations if inv.result == 'Passed')
  if not _is_int(failed):
    failed = sum(1 for inv in invocations if inv.result == 'Failed')
  if not _is_int(skipped):
    skipped = sum(1 for inv in invocations if inv.result == 'Skipped')
  if not _is_int(expected_failures):
    expected_failures = sum(
        1 for inv in invocations if inv.result == 'Expected Failure'
    )

  return RunSummary(
      title=title,
      result=summary_payload.get('result') or 'unknown',
      wall_clock_seconds=wall_clock,
      total_tests=total,
      passed_tests=passed,
      failed_tests=failed,
      skipped_tests=skipped,
      expected_failures=expected_failures,
  )


def summarize_suites(invocations: list[InvocationTiming]) -> list[SuiteSummary]:
  by_suite: dict[str, SuiteSummary] = {}
  for inv in invocations:
    summary = by_suite.get(inv.suite)
    if summary is None:
      summary = SuiteSummary(suite=inv.suite)
      by_suite[inv.suite] = summary
    summary.invocations += 1
    if inv.result == 'Passed':
      summary.passed += 1
    elif inv.result == 'Failed':
      summary.failed += 1
    elif inv.result == 'Skipped':
      summary.skipped += 1
    elif inv.result == 'Expected Failure':
      summary.expected_failures += 1
    summary.retries += inv.retry_count
    summary.duration_seconds += inv.duration_seconds

  return sorted(by_suite.values(), key=lambda s: (-s.duration_seconds, s.suite))


def format_duration(seconds: float) -> str:
  total_centiseconds = max(0, round(seconds * 100))
  if total_centiseconds >= 6000:
    minutes, rem_centiseconds = divmod(total_centiseconds, 6000)
    return f'{minutes}m {rem_centiseconds / 100:.2f}s'
  return f'{total_centiseconds / 100:.2f}s'


def escape_markdown_cell(text: str) -> str:
  normalized = ' '.join(text.replace('\r', '\n').split())
  return (
      normalized.replace('\\', '\\\\')
      .replace('|', '\\|')
      .replace('<', '&lt;')
      .replace('>', '&gt;')
  )


def format_markdown_code_cell(text: str) -> str:
  normalized = ' '.join(text.replace('\r', '\n').split())
  if not normalized:
    return '—'
  escaped = re.sub(r'(\\+)(?=\|)', r'\1\1', normalized).replace('|', '\\|')
  longest_run = max(
      (len(match.group(0)) for match in re.finditer(r'`+', escaped)),
      default=0,
  )
  fence = '`' * (longest_run + 1)
  if escaped.startswith('`') or escaped.endswith('`'):
    return f'{fence} {escaped} {fence}'
  return f'{fence}{escaped}{fence}'


def _format_attempt_details(attempts: list[AttemptTiming]) -> str:
  if len(attempts) <= 1:
    return ''
  parts = [
      f'{format_duration(attempt.duration_seconds)} ({attempt.result})'
      for attempt in attempts
  ]
  return ', '.join(parts)


def format_markdown_report(
    run_summary: RunSummary,
    invocations: list[InvocationTiming],
    top_n: int = 25,
) -> str:
  sorted_invocations = sorted(
      invocations,
      key=lambda inv: (
          -inv.duration_seconds,
          inv.suite,
          inv.test_name,
          inv.arguments,
      ),
  )
  suites = summarize_suites(invocations)
  summed_duration = sum(inv.duration_seconds for inv in invocations)
  total_retries = sum(inv.retry_count for inv in invocations)

  lines: list[str] = [f'### {run_summary.title}', '']
  result_parts = [
      f'{run_summary.total_tests} total',
      f'{run_summary.passed_tests} passed',
      f'{run_summary.failed_tests} failed',
      f'{run_summary.skipped_tests} skipped',
  ]
  if run_summary.expected_failures > 0:
    result_parts.append(f'{run_summary.expected_failures} expected failures')
  result_parts.append(f'{len(invocations)} invocations')
  result_parts.append(f'{total_retries} retries')
  lines.append(
      f'- **Result:** {run_summary.result} ({", ".join(result_parts)})'
  )
  if run_summary.wall_clock_seconds is not None:
    wall_str = format_duration(run_summary.wall_clock_seconds)
    lines.append(f'- **Wall-clock duration:** {wall_str}')
  lines.append(
      f'- **Summed test duration:** {format_duration(summed_duration)}'
  )
  if run_summary.wall_clock_seconds is not None:
    delta = run_summary.wall_clock_seconds - summed_duration
    if delta >= 0:
      lines.append(
          f'- **Setup / teardown / runner overhead:** {format_duration(delta)}'
      )
    else:
      lines.append(
          '- **Concurrent test overlap (summed > wall-clock):** '
          f'{format_duration(abs(delta))}'
      )
  lines.append('')

  if not invocations:
    lines.append('_No test invocations found in result bundle._')
    lines.append('')
    return '\n'.join(lines)

  show_expected_failures = any(s.expected_failures > 0 for s in suites)
  lines.append('#### Suite breakdown')
  lines.append('')
  if show_expected_failures:
    lines.append(
        '| Suite | Invocations | Passed | Failed | Skipped | '
        'Expected Failures | Retries | Duration | Share |'
    )
    lines.append(
        '| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |'
    )
  else:
    lines.append(
        '| Suite | Invocations | Passed | Failed | Skipped | '
        'Retries | Duration | Share |'
    )
    lines.append('| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |')
  for suite in suites:
    share = (
        (suite.duration_seconds / summed_duration * 100.0)
        if summed_duration > 0
        else 0.0
    )
    if show_expected_failures:
      lines.append(
          f'| {escape_markdown_cell(suite.suite)} | {suite.invocations} | '
          f'{suite.passed} | {suite.failed} | {suite.skipped} | '
          f'{suite.expected_failures} | {suite.retries} | '
          f'{format_duration(suite.duration_seconds)} | {share:.1f}% |'
      )
    else:
      lines.append(
          f'| {escape_markdown_cell(suite.suite)} | {suite.invocations} | '
          f'{suite.passed} | {suite.failed} | {suite.skipped} | '
          f'{suite.retries} | {format_duration(suite.duration_seconds)} | '
          f'{share:.1f}% |'
      )
  lines.append('')

  top_invocations = (
      sorted_invocations[:top_n] if top_n > 0 else sorted_invocations
  )
  if top_n > 0 and len(sorted_invocations) > top_n:
    heading = (
        f'#### Slowest test invocations (top {len(top_invocations)} '
        f'of {len(sorted_invocations)})'
    )
  else:
    heading = f'#### Test invocations ({len(sorted_invocations)})'
  lines.append(heading)
  lines.append('')
  lines.append('| Suite | Test | Arguments | Attempts | Result | Duration |')
  lines.append('| --- | --- | --- | ---: | --- | ---: |')
  for inv in top_invocations:
    args_cell = escape_markdown_cell(inv.arguments) if inv.arguments else '—'
    lines.append(
        f'| {escape_markdown_cell(inv.suite)} | '
        f'{format_markdown_code_cell(inv.test_name)} | {args_cell} | '
        f'{inv.attempt_count} | {escape_markdown_cell(inv.result)} | '
        f'{format_duration(inv.duration_seconds)} |'
    )
  lines.append('')

  if (top_n > 0 and len(sorted_invocations) > top_n) or total_retries > 0:
    lines.append('<details>')
    lines.append(
        '<summary>All test invocations &amp; retry breakdown '
        f'({len(sorted_invocations)})</summary>'
    )
    lines.append('')
    lines.append(
        '| Suite | Test | Arguments | Attempts | Attempt breakdown | '
        'Result | Duration |'
    )
    lines.append('| --- | --- | --- | ---: | --- | --- | ---: |')
    for inv in sorted_invocations:
      args_cell = escape_markdown_cell(inv.arguments) if inv.arguments else '—'
      attempt_details = _format_attempt_details(inv.attempts) or '—'
      lines.append(
          f'| {escape_markdown_cell(inv.suite)} | '
          f'{format_markdown_code_cell(inv.test_name)} | {args_cell} | '
          f'{inv.attempt_count} | {escape_markdown_cell(attempt_details)} | '
          f'{escape_markdown_cell(inv.result)} | '
          f'{format_duration(inv.duration_seconds)} |'
      )
    lines.append('')
    lines.append('</details>')
    lines.append('')

  return '\n'.join(lines)


def resolve_xcresult_path(
    path: Optional[str],
    project: Optional[str],
    scheme: Optional[str],
) -> str:
  if path:
    return path
  if not scheme:
    raise ValueError('Either --path or --scheme must be provided.')
  if project:
    if project.rstrip('/').endswith('.xcworkspace'):
      project_name = xcresult_logs.project_from_workspace_path(project)
    elif project.rstrip('/').endswith('.xcodeproj'):
      project_name = xcresult_logs.project_from_xcodeproj_path(project)
    else:
      project_name = project
  else:
    project_name = os.path.basename(os.getcwd())
  return xcresult_logs.find_xcresult_path(project_name, scheme)


def parse_args(argv: Optional[list[str]] = None) -> argparse.Namespace:
  parser = argparse.ArgumentParser(
      description='Print a Markdown timing breakdown from an .xcresult bundle.'
  )
  parser.add_argument('--path', help='Path to the .xcresult bundle.')
  parser.add_argument(
      '--project',
      help=(
          'Path to .xcodeproj/.xcworkspace (or DerivedData project name) '
          'when omitting --path.'
      ),
  )
  parser.add_argument(
      '--scheme',
      help=(
          'Xcode scheme name when discovering the newest .xcresult in '
          'DerivedData.'
      ),
  )
  parser.add_argument(
      '--title',
      default='Test Timing Breakdown',
      help='Heading title for the Markdown report.',
  )
  parser.add_argument(
      '--top',
      type=int,
      default=25,
      help='Maximum rows in the slowest-tests table (0 shows all).',
  )
  parser.add_argument(
      '--step-summary',
      help='Optional Markdown file path to append the report to.',
  )
  parser.add_argument(
      '--github-step-summary',
      action='store_true',
      help=(
          'Append the report to $GITHUB_STEP_SUMMARY when that env var '
          'is set.'
      ),
  )
  return parser.parse_args(argv)


def main(argv: Optional[list[str]] = None) -> int:
  args = parse_args(argv)
  xcresult_path = resolve_xcresult_path(args.path, args.project, args.scheme)
  summary_payload = run_xcresulttool_json(
      ['test-results', 'summary'], xcresult_path
  )
  tests_payload = run_xcresulttool_json(
      ['test-results', 'tests'], xcresult_path
  )

  invocations = parse_invocations(tests_payload)
  run_summary = parse_run_summary(summary_payload, invocations, args.title)
  report = format_markdown_report(run_summary, invocations, top_n=args.top)

  sys.stdout.write(report)
  if not report.endswith('\n'):
    sys.stdout.write('\n')

  summary_path = args.step_summary
  if not summary_path and args.github_step_summary:
    summary_path = os.environ.get('GITHUB_STEP_SUMMARY')

  if summary_path:
    with open(summary_path, 'a', encoding='utf-8') as handle:
      handle.write(report)
      if not report.endswith('\n'):
        handle.write('\n')

  return 0


if __name__ == '__main__':
  sys.exit(main())
