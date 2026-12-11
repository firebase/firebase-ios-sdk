#!/bin/bash

# Copyright 2019 Google LLC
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

# USAGE: run_firestore_emulator.sh { run | start | stop }
#
# Downloads and runs the Firestore emulator

set -euo pipefail

# Firestore emulator v1.23.0 requires Java 25+ (class file version 69.0).
java_major_version() {
  local java_bin="$1"
  local ver
  ver=$("$java_bin" -version 2>&1 | awk -F'"' '/version/ {print $2; exit}')
  echo "${ver%%[^0-9]*}"
}

is_java_25_plus() {
  local java_bin="$1"
  local major
  [[ -x "$java_bin" ]] || return 1
  major=$(java_major_version "$java_bin" || echo 0)
  [[ "$major" =~ ^[0-9]+$ ]] && (( major >= 25 ))
}

find_java_25_plus() {
  local candidate jh
  if [[ -n "${JAVA_HOME:-}" ]] && is_java_25_plus "${JAVA_HOME}/bin/java"; then
    echo "${JAVA_HOME}/bin/java"
    return 0
  fi
  for candidate in \
    "${JAVA_HOME_25_ARM64:+${JAVA_HOME_25_ARM64}/bin/java}" \
    "${JAVA_HOME_25_X64:+${JAVA_HOME_25_X64}/bin/java}"; do
    if [[ -n "$candidate" ]] && is_java_25_plus "$candidate"; then
      echo "$candidate"
      return 0
    fi
  done
  if command -v java >/dev/null 2>&1; then
    candidate="$(command -v java)"
    if is_java_25_plus "$candidate"; then
      echo "$candidate"
      return 0
    fi
  fi
  for candidate in \
    /opt/homebrew/opt/openjdk@25/bin/java \
    /opt/homebrew/opt/openjdk/bin/java \
    /usr/local/opt/openjdk@25/bin/java \
    /usr/local/opt/openjdk/bin/java; do
    if is_java_25_plus "$candidate"; then
      echo "$candidate"
      return 0
    fi
  done
  if [[ -x /usr/libexec/java_home ]]; then
    jh=$(/usr/libexec/java_home -v 25+ 2>/dev/null || true)
    if [[ -n "$jh" ]] && is_java_25_plus "${jh}/bin/java"; then
      echo "${jh}/bin/java"
      return 0
    fi
  fi
  if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/java" ]]; then
    echo "${JAVA_HOME}/bin/java"
  else
    echo "java"
  fi
}

JAVA="$(find_java_25_plus)"

VERSION='1.23.0'
FILENAME="cloud-firestore-emulator-v${VERSION}.jar"
URL="https://storage.googleapis.com/firebase-preview-drop/emulator/${FILENAME}"

cache_dir="${HOME}/.cache/firebase/emulators"
jar="${cache_dir}/${FILENAME}"

cd $(git rev-parse --show-toplevel)
pid_file="cloud-firestore-emulator.pid"
log_file="cloud-firestore-emulator.log"

function help() {
  cat 1>&2 <<EOF
run_firestore_emulator.sh {run|start|stop}
EOF
}

# Downloads the emulator jar if it doesn't already exist
function ensure_exists() {
  if [[ ! -f "$jar" ]]; then
    echo "Downloading Firestore emulator" 1>&2
    mkdir -p "${cache_dir}"
    curl -s -o "${jar}" "${URL}"
  fi
}

# Runs the emulator synchronously
function run() {
  EXPERIMENTAL_MODE="${EXPERIMENTAL_MODE:-true}" exec "$JAVA" -jar "$jar" "$@"
}

# Verifies the emulator isn't already running at the PID in the pid_file
function check_not_running() {
  if [[ -f "${pid_file}" ]]; then
    pid=$(cat "${pid_file}")
    if kill -0 "${pid}" >& /dev/null; then
      echo "Firestore emulator already running as PID ${pid}" 1>&2
      return 1
    fi

    echo "Removing stale PID file" 1>&2
    rm "${pid_file}"
  fi
}

# Starts the emulator in the background
function start() {
  check_not_running

  run "$@" >& "${log_file}" &
  pid="$!"
  echo "$pid" > "${pid_file}"
  echo "Firestore emulator running as PID ${pid}" 1>&2
}

# Stops the emulator if it's running
function stop() {
  if [[ -f "${pid_file}" ]]; then
    pid=$(cat "${pid_file}")
    kill "${pid}" || true
    rm "${pid_file}"
  fi
}

command=run
if [[ $# -gt 0 ]]; then
  command="$1"
  shift
fi

case "${command}" in
  run)
    ensure_exists
    run "$@"
    ;;

  start)
    ensure_exists
    start "$@"
    ;;

  stop)
    stop
    ;;

  download)
    ensure_exists
    ;;

  *)
    help
    exit 1
    ;;
esac
