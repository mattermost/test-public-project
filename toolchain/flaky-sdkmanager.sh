#!/usr/bin/env bash
#
# An sdkmanager that fails its first FLAKY_SDKMANAGER_FAILURES installs, like a truncated download, and
# then runs the real one. The test pipeline's bad-download scenario points SDKMANAGER at it.
#
# Environment:
#   REAL_SDKMANAGER             the sdkmanager to hand over to
#   FLAKY_SDKMANAGER_FAILURES   installs to fail, default 2
#   FLAKY_SDKMANAGER_STATE      file counting the installs so far, default ${RUNNER_TEMP:-/tmp}/flaky-sdkmanager-count

set -euo pipefail

state="${FLAKY_SDKMANAGER_STATE:-${RUNNER_TEMP:-/tmp}/flaky-sdkmanager-count}"
failures="${FLAKY_SDKMANAGER_FAILURES:-2}"

if [[ "$*" == *"--install"* ]]; then
    count=0
    if [[ -f "${state}" ]]; then
        count="$(cat "${state}")"
    fi
    count=$((count + 1))
    echo "${count}" > "${state}"
    if ((count <= failures)); then
        echo "flaky-sdkmanager: simulating a corrupt download (install ${count} of ${failures})" >&2
        echo "Warning: An error occurred while preparing SDK package: Error on ZipFile unknown archive." >&2
        exit 1
    fi
fi

exec "${REAL_SDKMANAGER}" "$@"
