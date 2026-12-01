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

import io
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import xcresult_test_timings as timings


class XcresultTestTimingsTest(unittest.TestCase):

  def test_parse_xctest_parameterized_and_retries(self):
    tests_payload = {
        'testNodes': [
            {
                'nodeType': 'Test Plan',
                'name': 'Test Scheme Action',
                'children': [
                    {
                        'nodeType': 'Unit test bundle',
                        'name': 'IntegrationTests-SPM.xctest',
                        'children': [
                            {
                                'nodeType': 'Test Suite',
                                'name': 'All tests',
                                'children': [
                                    {
                                        'nodeType': 'Test Suite',
                                        'name': 'IntegrationTests',
                                        'children': [
                                            {
                                                'nodeType': 'Test Case',
                                                'name': 'testCountTokens_text()',
                                                'result': 'Passed',
                                                'durationInSeconds': 1.25,
                                            },
                                            {
                                                'nodeType': 'Test Case',
                                                'name': 'testFlakyXCTest()',
                                                'result': 'Passed',
                                                'children': [
                                                    {
                                                        'nodeType': 'Repetition',
                                                        'name': 'Iteration 1',
                                                        'result': 'Failed',
                                                        'durationInSeconds': 2.5,
                                                    },
                                                    {
                                                        'nodeType': 'Repetition',
                                                        'name': 'Iteration 2',
                                                        'result': 'Passed',
                                                        'durationInSeconds': 1.1,
                                                    },
                                                ],
                                            },
                                        ],
                                    },
                                    {
                                        'nodeType': 'Test Suite',
                                        'name': 'GenerateContentIntegrationTests',
                                        'children': [
                                            {
                                                'nodeType': 'Test Case',
                                                'name': 'generateContent(_:modelName:)',
                                                'result': 'Passed',
                                                'children': [
                                                    {
                                                        'nodeType': 'Arguments',
                                                        'name': 'Agent Platform | global, gemini-2.5-flash-lite',
                                                        'result': 'Passed',
                                                        'durationInSeconds': 3.4,
                                                    },
                                                    {
                                                        'nodeType': 'Arguments',
                                                        'name': 'Google AI (v1beta),\ngemini-3.1-flash-lite',
                                                        'result': 'Passed',
                                                        'durationInSeconds': 4.8,
                                                        'children': [
                                                            {
                                                                'nodeType': 'Repetition',
                                                                'name': 'Iteration 1',
                                                                'result': 'Failed',
                                                                'durationInSeconds': 2.0,
                                                            },
                                                            {
                                                                'nodeType': 'Repetition',
                                                                'name': 'Iteration 2',
                                                                'result': 'Passed',
                                                                'durationInSeconds': 2.8,
                                                            },
                                                        ],
                                                    },
                                                ],
                                            },
                                            {
                                                'nodeType': 'Test Case',
                                                'name': 'skippedTest()',
                                                'result': 'Skipped',
                                            },
                                        ],
                                    },
                                ],
                            }
                        ],
                    }
                ],
            }
        ]
    }
    summary_payload = {
        'result': 'Passed',
        'startTime': 1000.0,
        'finishTime': 1020.0,
        'totalTestCount': 5,
        'passedTests': 4,
        'failedTests': 0,
        'skippedTests': 1,
    }

    invocations = timings.parse_invocations(tests_payload)
    self.assertEqual(len(invocations), 5)

    flaky_xctest = next(i for i in invocations if i.test_name == 'testFlakyXCTest()')
    self.assertAlmostEqual(flaky_xctest.duration_seconds, 3.6)
    self.assertEqual(flaky_xctest.attempt_count, 2)
    self.assertEqual(flaky_xctest.retry_count, 1)

    param_retried = next(
        i for i in invocations if 'gemini-3.1-flash-lite' in i.arguments
    )
    self.assertEqual(param_retried.suite, 'GenerateContentIntegrationTests')
    self.assertAlmostEqual(param_retried.duration_seconds, 4.8)
    self.assertEqual(param_retried.attempt_count, 2)
    self.assertEqual(param_retried.retry_count, 1)

    skipped = next(i for i in invocations if i.test_name == 'skippedTest()')
    self.assertEqual(skipped.duration_seconds, 0.0)
    self.assertEqual(skipped.result, 'Skipped')

    run_summary = timings.parse_run_summary(
        summary_payload, invocations, 'FirebaseAI Integration Tests'
    )
    self.assertAlmostEqual(run_summary.wall_clock_seconds, 20.0)

    report = timings.format_markdown_report(run_summary, invocations, top_n=2)
    self.assertIn('### FirebaseAI Integration Tests', report)
    self.assertIn(
        '(5 total, 4 passed, 0 failed, 1 skipped, 5 invocations, 2 retries)',
        report,
    )
    self.assertIn('**Wall-clock duration:** 20.00s', report)
    self.assertIn('**Summed test duration:** 13.05s', report)
    self.assertIn('**Setup / teardown / runner overhead:** 6.95s', report)
    self.assertIn('Agent Platform \\| global, gemini-2.5-flash-lite', report)
    self.assertIn('Google AI (v1beta), gemini-3.1-flash-lite', report)
    self.assertIn('2.00s (Failed), 2.80s (Passed)', report)
    self.assertIn('Slowest test invocations (top 2 of 5)', report)

  def test_nested_suites_wrappers_and_test_case_run_nodes(self):
    tests_payload = {
        'testNodes': [
            {
                'nodeType': 'Test Case',
                'name': 'rootTest()',
                'result': 'Passed',
                'children': [
                    {
                        'nodeType': 'Test Case Run',
                        'name': 'Run 1',
                        'result': 'Passed',
                        'durationInSeconds': 0.5,
                    }
                ],
            },
            {
                'nodeType': 'Test Suite',
                'name': 'Selected tests',
                'children': [
                    {
                        'nodeType': 'Test Suite',
                        'name': 'Outer',
                        'children': [
                            {
                                'nodeType': 'Test Suite',
                                'name': 'Inner',
                                'children': [
                                    {
                                        'nodeType': 'Test Case',
                                        'name': 'wrappedArgs(_:)',
                                        'result': 'Passed',
                                        'children': [
                                            {
                                                'nodeType': 'Device',
                                                'name': 'iPhone 15 Pro',
                                                'nodeIdentifier': 'dev-1',
                                                'children': [
                                                    {
                                                        'nodeType': 'Test Plan Configuration',
                                                        'name': 'Default',
                                                        'nodeIdentifier': 'cfg-1',
                                                        'children': [
                                                            {
                                                                'nodeType': 'Arguments',
                                                                'name': 'arg1',
                                                                'result': 'Passed',
                                                                'durationInSeconds': 1.75,
                                                            }
                                                        ],
                                                    }
                                                ],
                                            }
                                        ],
                                    },
                                    {
                                        'nodeType': 'Test Case',
                                        'name': 'retriedAcrossRepetitions(_:)',
                                        'result': 'Passed',
                                        'children': [
                                            {
                                                'nodeType': 'Repetition',
                                                'name': 'Iteration 1',
                                                'result': 'Failed',
                                                'children': [
                                                    {
                                                        'nodeType': 'Arguments',
                                                        'name': 'model-a',
                                                        'result': 'Failed',
                                                        'durationInSeconds': 2.0,
                                                    },
                                                    {
                                                        'nodeType': 'Arguments',
                                                        'name': 'model-b',
                                                        'result': 'Passed',
                                                        'durationInSeconds': 1.0,
                                                    },
                                                ],
                                            },
                                            {
                                                'nodeType': 'Repetition',
                                                'name': 'Iteration 2',
                                                'result': 'Passed',
                                                'children': [
                                                    {
                                                        'nodeType': 'Arguments',
                                                        'name': 'model-a',
                                                        'result': 'Passed',
                                                        'durationInSeconds': 1.5,
                                                    }
                                                ],
                                            },
                                        ],
                                    },
                                    {
                                        'nodeType': 'Test Case',
                                        'name': 'wrappedNoArgs()',
                                        'result': 'Passed',
                                        'children': [
                                            {
                                                'nodeType': 'Device',
                                                'name': 'iPhone 15 Pro',
                                                'children': [
                                                    {
                                                        'nodeType': 'Repetition',
                                                        'name': 'Iteration 1',
                                                        'result': 'Failed',
                                                        'children': [
                                                            {
                                                                'nodeType': 'Test Case Run',
                                                                'name': 'Run 1',
                                                                'result': 'Failed',
                                                                'durationInSeconds': 1.2,
                                                            }
                                                        ],
                                                    },
                                                    {
                                                        'nodeType': 'Repetition',
                                                        'name': 'Iteration 2',
                                                        'result': 'Passed',
                                                        'durationInSeconds': 0.8,
                                                    },
                                                ],
                                            }
                                        ],
                                    },
                                ],
                            }
                        ],
                    }
                ],
            },
        ]
    }

    invocations = timings.parse_invocations(tests_payload)
    self.assertEqual(len(invocations), 5)

    root_inv = next(i for i in invocations if i.test_name == 'rootTest()')
    self.assertEqual(root_inv.suite, '(root)')
    self.assertAlmostEqual(root_inv.duration_seconds, 0.5)
    self.assertEqual(root_inv.attempt_count, 1)
    self.assertEqual(root_inv.retry_count, 0)

    wrapped_args = next(i for i in invocations if i.test_name == 'wrappedArgs(_:)')
    self.assertEqual(wrapped_args.suite, 'Outer.Inner')
    self.assertEqual(wrapped_args.arguments, 'arg1')
    self.assertAlmostEqual(wrapped_args.duration_seconds, 1.75)

    model_a = next(i for i in invocations if i.arguments == 'model-a')
    self.assertEqual(model_a.result, 'Passed')
    self.assertEqual(model_a.attempt_count, 2)
    self.assertEqual(model_a.retry_count, 1)
    self.assertAlmostEqual(model_a.duration_seconds, 3.5)

    model_b = next(i for i in invocations if i.arguments == 'model-b')
    self.assertEqual(model_b.result, 'Passed')
    self.assertEqual(model_b.attempt_count, 1)
    self.assertEqual(model_b.retry_count, 0)
    self.assertAlmostEqual(model_b.duration_seconds, 1.0)

    wrapped_no_args = next(i for i in invocations if i.test_name == 'wrappedNoArgs()')
    self.assertEqual(wrapped_no_args.attempt_count, 2)
    self.assertEqual(wrapped_no_args.retry_count, 1)
    self.assertAlmostEqual(wrapped_no_args.duration_seconds, 2.0)

  def test_expected_failures_empty_and_missing_summary_fields(self):
    empty_invocations = timings.parse_invocations({'testNodes': []})
    self.assertEqual(empty_invocations, [])
    self.assertEqual(timings.parse_invocations({'testNodes': None}), [])

    invocations = [
        timings.InvocationTiming(
            suite='KnownIssuesSuite',
            test_name='expectedFailTest()',
            arguments='',
            result='Expected Failure',
            duration_seconds=1.0,
        ),
        timings.InvocationTiming(
            suite='KnownIssuesSuite',
            test_name='passingTest()',
            arguments='',
            result='Passed',
            duration_seconds=2.0,
        ),
    ]
    # Bool values should be ignored as non-int / non-numeric and fall back cleanly.
    summary = timings.parse_run_summary(
        {
            'result': None,
            'startTime': True,
            'finishTime': False,
            'totalTestCount': True,
        },
        invocations,
        'Expected Failure Run',
    )
    self.assertEqual(summary.result, 'unknown')
    self.assertIsNone(summary.wall_clock_seconds)
    self.assertEqual(summary.total_tests, 2)
    self.assertEqual(summary.passed_tests, 1)
    self.assertEqual(summary.failed_tests, 0)
    self.assertEqual(summary.skipped_tests, 0)
    self.assertEqual(summary.expected_failures, 1)

    report = timings.format_markdown_report(summary, invocations)
    self.assertIn(
        '(2 total, 1 passed, 0 failed, 0 skipped, 1 expected failures, 2 invocations, 0 retries)',
        report,
    )
    self.assertIn('| Expected Failures |', report)
    self.assertIn('| KnownIssuesSuite | 2 | 1 | 0 | 0 | 1 | 0 | 3.00s | 100.0% |', report)

    empty_report = timings.format_markdown_report(
        timings.parse_run_summary({}, [], 'Empty Run'),
        [],
    )
    self.assertIn('_No test invocations found in result bundle._', empty_report)

  def test_markdown_escaping_and_format_duration(self):
    self.assertEqual(timings.format_duration(0.0), '0.00s')
    self.assertEqual(timings.format_duration(59.994), '59.99s')
    self.assertEqual(timings.format_duration(59.996), '1m 0.00s')
    self.assertEqual(timings.format_duration(60.0), '1m 0.00s')
    self.assertEqual(timings.format_duration(119.996), '2m 0.00s')
    self.assertEqual(timings.format_duration(125.5), '2m 5.50s')

    self.assertEqual(
        timings.escape_markdown_cell('Optional<String> | <nil>'),
        'Optional&lt;String&gt; \\| &lt;nil&gt;',
    )
    self.assertEqual(
        timings.escape_markdown_cell('a\\|b\\'),
        'a\\\\\\|b\\\\',
    )
    self.assertEqual(
        timings.format_markdown_code_cell('testSimple()'),
        '`testSimple()`',
    )
    self.assertEqual(
        timings.format_markdown_code_cell('uses `single` and ``double`` | <T>'),
        '```uses `single` and ``double`` \\| <T>```',
    )
    self.assertEqual(
        timings.format_markdown_code_cell('`wrapped`'),
        '`` `wrapped` ``',
    )

  def test_resolve_xcresult_path(self):
    self.assertEqual(
        timings.resolve_xcresult_path('/tmp/explicit.xcresult', 'Ignored', 'Ignored'),
        '/tmp/explicit.xcresult',
    )
    with self.assertRaises(ValueError):
      timings.resolve_xcresult_path(None, None, None)

    with mock.patch.object(
        timings.xcresult_logs, 'find_xcresult_path', return_value='/tmp/found.xcresult'
    ) as find_mock:
      self.assertEqual(
          timings.resolve_xcresult_path(None, 'Foo/Bar.xcworkspace/', 'MyScheme'),
          '/tmp/found.xcresult',
      )
      find_mock.assert_called_with('Bar', 'MyScheme')

      self.assertEqual(
          timings.resolve_xcresult_path(None, 'Foo/Baz.xcodeproj', 'MyScheme'),
          '/tmp/found.xcresult',
      )
      find_mock.assert_called_with('Baz', 'MyScheme')

      self.assertEqual(
          timings.resolve_xcresult_path(None, 'DerivedName', 'MyScheme'),
          '/tmp/found.xcresult',
      )
      find_mock.assert_called_with('DerivedName', 'MyScheme')

      with mock.patch('os.getcwd', return_value='/tmp/firebase-ios-sdk'):
        self.assertEqual(
            timings.resolve_xcresult_path(None, None, 'MyScheme'),
            '/tmp/found.xcresult',
        )
        find_mock.assert_called_with('firebase-ios-sdk', 'MyScheme')

  def test_concurrent_overlap_reporting(self):
    invocations = [
        timings.InvocationTiming(
            suite='ServerPromptTemplateIntegrationTests',
            test_name='testA()',
            arguments='cfg1',
            result='Passed',
            duration_seconds=6.0,
        ),
        timings.InvocationTiming(
            suite='ServerPromptTemplateIntegrationTests',
            test_name='testB()',
            arguments='cfg2',
            result='Passed',
            duration_seconds=6.0,
        ),
    ]
    run_summary = timings.RunSummary(
        title='Concurrent Run',
        result='Passed',
        wall_clock_seconds=8.0,
        total_tests=2,
        passed_tests=2,
        failed_tests=0,
        skipped_tests=0,
    )
    report = timings.format_markdown_report(run_summary, invocations)
    self.assertIn('**Concurrent test overlap (summed > wall-clock):** 4.00s', report)

  def test_step_summary_precedence_and_unset_env(self):
    summary_payload = {
        'result': 'Passed',
        'startTime': 10.0,
        'finishTime': 12.5,
        'totalTestCount': 1,
        'passedTests': 1,
        'failedTests': 0,
        'skippedTests': 0,
    }
    tests_payload = {'testNodes': []}

    with tempfile.TemporaryDirectory() as tmp_dir:
      explicit_file = os.path.join(tmp_dir, 'explicit.md')
      env_file = os.path.join(tmp_dir, 'env.md')
      stdout_buf = io.StringIO()
      with mock.patch.object(
          timings,
          'run_xcresulttool_json',
          side_effect=[summary_payload, tests_payload],
      ), mock.patch.dict(
          os.environ, {'GITHUB_STEP_SUMMARY': env_file}
      ), mock.patch.object(sys, 'stdout', stdout_buf):
        exit_code = timings.main([
            '--path',
            '/tmp/fake.xcresult',
            '--step-summary',
            explicit_file,
            '--github-step-summary',
        ])
      self.assertEqual(exit_code, 0)
      self.assertTrue(os.path.exists(explicit_file))
      self.assertFalse(os.path.exists(env_file))

      stdout_buf = io.StringIO()
      env_without_summary = {
          k: v for k, v in os.environ.items() if k != 'GITHUB_STEP_SUMMARY'
      }
      with mock.patch.object(
          timings,
          'run_xcresulttool_json',
          side_effect=[summary_payload, tests_payload],
      ), mock.patch.dict(os.environ, env_without_summary, clear=True), mock.patch.object(
          sys, 'stdout', stdout_buf
      ):
        exit_code = timings.main([
            '--path',
            '/tmp/fake.xcresult',
            '--github-step-summary',
        ])
      self.assertEqual(exit_code, 0)
      self.assertIn('### Test Timing Breakdown', stdout_buf.getvalue())

  def test_main_writes_stdout_and_github_step_summary(self):
    summary_payload = {
        'result': 'Passed',
        'startTime': 10.0,
        'finishTime': 12.5,
        'totalTestCount': 1,
        'passedTests': 1,
        'failedTests': 0,
        'skippedTests': 0,
    }
    tests_payload = {
        'testNodes': [
            {
                'nodeType': 'Test Suite',
                'name': 'CountTokensIntegrationTests',
                'children': [
                    {
                        'nodeType': 'Test Case',
                        'name': 'countTokens_text(_:)',
                        'result': 'Passed',
                        'children': [
                            {
                                'nodeType': 'Arguments',
                                'name': 'Google AI (v1beta)',
                                'result': 'Passed',
                                'durationInSeconds': 1.5,
                            }
                        ],
                    }
                ],
            }
        ]
    }

    with tempfile.TemporaryDirectory() as tmp_dir:
      summary_file = os.path.join(tmp_dir, 'step_summary.md')
      stdout_buf = io.StringIO()
      with mock.patch.object(
          timings,
          'run_xcresulttool_json',
          side_effect=[summary_payload, tests_payload],
      ), mock.patch.dict(
          os.environ, {'GITHUB_STEP_SUMMARY': summary_file}
      ), mock.patch.object(sys, 'stdout', stdout_buf):
        exit_code = timings.main([
            '--path',
            '/tmp/fake.xcresult',
            '--title',
            'CI Timing Check',
            '--github-step-summary',
        ])

      self.assertEqual(exit_code, 0)
      stdout_text = stdout_buf.getvalue()
      with open(summary_file, 'r', encoding='utf-8') as handle:
        file_text = handle.read()
      self.assertEqual(stdout_text, file_text)
      self.assertIn('### CI Timing Check', file_text)
      self.assertIn('Google AI (v1beta)', file_text)


if __name__ == '__main__':
  unittest.main()
