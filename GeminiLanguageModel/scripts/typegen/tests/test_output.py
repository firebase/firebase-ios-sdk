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

import contextlib
import io
import os
import subprocess
import tempfile
import unittest
from unittest import mock

from swift_typegen import output


class TestOutput(unittest.TestCase):

  def setUp(self):
    super().setUp()
    self.temp_dir = tempfile.TemporaryDirectory()
    self.out = self.temp_dir.name

  def tearDown(self):
    self.temp_dir.cleanup()
    super().tearDown()

  def _touch(self, name: str) -> str:
    path = os.path.join(self.out, name)
    with open(path, "w", encoding="utf-8") as f:
      f.write("// old\n")
    return path

  def test_write_files_writes_sources(self):
    written = output.write_files(
        [("A.swift", "struct A {}\n"), ("B.swift", "struct B {}\n")],
        self.out,
    )
    self.assertEqual(
        written,
        [
            os.path.join(self.out, "A.swift"),
            os.path.join(self.out, "B.swift"),
        ],
    )
    with open(written[0], encoding="utf-8") as f:
      self.assertEqual(f.read(), "struct A {}\n")

  def test_write_files_creates_output_dir(self):
    nested = os.path.join(self.out, "nested", "dir")
    output.write_files([("A.swift", "")], nested)
    self.assertTrue(os.path.exists(os.path.join(nested, "A.swift")))

  def test_write_files_removes_case_conflicting_files(self):
    self._touch("UrlContext.swift")
    output.write_files(
        [("URLContext.swift", "struct URLContext {}\n")], self.out
    )
    self.assertIn("URLContext.swift", os.listdir(self.out))
    self.assertNotIn("UrlContext.swift", os.listdir(self.out))

  def test_prune_stale_files(self):
    kept = self._touch("Kept.swift")
    self._touch("Stale.swift")
    self._touch("Preserved.swift")
    self._touch("README.md")

    output.prune_stale_files(
        self.out, [kept], preserved_files={"Preserved.swift"}
    )

    self.assertEqual(
        sorted(os.listdir(self.out)),
        ["Kept.swift", "Preserved.swift", "README.md"],
    )


class TestSwiftFormat(unittest.TestCase):

  @mock.patch("swift_typegen.output.subprocess.run")
  @mock.patch("swift_typegen.output.shutil.which")
  def test_run_swift_format_prefers_swift_format_binary(self, which, run):
    which.side_effect = lambda name: (
        "/usr/local/bin/swift-format"
        if name == "swift-format"
        else "/usr/bin/swift"
    )
    run.return_value = subprocess.CompletedProcess(
        args=[], returncode=0, stdout="", stderr=""
    )
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
      output.run_swift_format(["A.swift", "B.swift"], verbose=True)
    which.assert_called_once_with("swift-format")
    run.assert_called_once()
    self.assertEqual(
        run.call_args.args[0],
        ["/usr/local/bin/swift-format", "format", "-i", "A.swift", "B.swift"],
    )
    self.assertIn("Formatted 2 files with `swift-format`.", out.getvalue())

  @mock.patch("swift_typegen.output.subprocess.run")
  @mock.patch("swift_typegen.output.shutil.which")
  def test_run_swift_format_falls_back_to_swift(self, which, run):
    which.side_effect = lambda name: (
        "/usr/bin/swift" if name == "swift" else None
    )
    run.return_value = subprocess.CompletedProcess(
        args=[], returncode=0, stdout="", stderr=""
    )
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
      output.run_swift_format(["A.swift", "B.swift"], verbose=True)
    self.assertEqual(
        which.call_args_list,
        [mock.call("swift-format"), mock.call("swift")],
    )
    run.assert_called_once()
    self.assertEqual(
        run.call_args.args[0],
        ["/usr/bin/swift", "format", "-i", "A.swift", "B.swift"],
    )
    self.assertIn(
        "falling back to `swift format` (formatting with Google-internal"
        " `swift-format` is preferred)",
        out.getvalue(),
    )
    self.assertIn("Formatted 2 files with `swift format`.", out.getvalue())

  @mock.patch("swift_typegen.output.subprocess.run")
  @mock.patch(
      "swift_typegen.output.shutil.which",
      return_value="/usr/local/bin/swift-format",
  )
  def test_run_swift_format_silent_when_not_verbose(self, _, run):
    run.return_value = subprocess.CompletedProcess(
        args=[], returncode=0, stdout="", stderr=""
    )
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
      output.run_swift_format(["A.swift"])
    run.assert_called_once()
    self.assertEqual(out.getvalue(), "")

  @mock.patch("swift_typegen.output.shutil.which", return_value=None)
  def test_run_swift_format_warns_when_missing(self, _):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
      output.run_swift_format(["A.swift"])
    self.assertIn(
        "neither `swift-format` nor `swift` found on PATH", out.getvalue()
    )

  @mock.patch(
      "swift_typegen.output.subprocess.run",
      side_effect=OSError("Permission denied"),
  )
  @mock.patch(
      "swift_typegen.output.shutil.which",
      return_value="/usr/local/bin/swift-format",
  )
  def test_run_swift_format_warns_on_oserror(self, _, _run):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
      output.run_swift_format(["A.swift"])
    self.assertIn(
        "`swift-format` could not be executed: Permission denied",
        out.getvalue(),
    )

  @mock.patch("swift_typegen.output.subprocess.run")
  @mock.patch(
      "swift_typegen.output.shutil.which",
      return_value="/usr/local/bin/swift-format",
  )
  def test_run_swift_format_warns_on_failure(self, _, run):
    run.return_value = subprocess.CompletedProcess(
        args=[], returncode=1, stdout="", stderr="bad input"
    )
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
      output.run_swift_format(["A.swift"])
    self.assertIn(
        "`swift-format` exited with status 1: bad input", out.getvalue()
    )

  @mock.patch("swift_typegen.output.shutil.which")
  def test_run_swift_format_skips_empty_paths(self, which):
    output.run_swift_format([])
    which.assert_not_called()
