#!/usr/bin/env bash
#
# Tests for resolve_toolchain.sh against a fake Android SDK and a fake sdkmanager.
# Run: toolchain/test_resolve_toolchain.sh

set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
resolver="${script_dir}/resolve_toolchain.sh"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
checks=0

check() {
    # description, expected, actual
    checks=$((checks + 1))
    if [[ "$2" == "$3" ]]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected '$2', got '$3'"
        failures=$((failures + 1))
    fi
}

output_value() {
    grep -E "^$1=" "${out}" | tail -n 1 | cut -d= -f2-
}

# A fake sdkmanager: installs the package into the fake SDK, failing the first FAKE_FAIL_FIRST calls
# (and leaving a partial directory behind, like a truncated download).
write_fake_sdkmanager() {
    cat > "${work}/sdkmanager" <<'EOF'
#!/usr/bin/env bash
set -eu
package="${*: -1}"
calls_file="${FAKE_CALLS_FILE}"
echo "${package}" >> "${calls_file}"
calls="$(wc -l < "${calls_file}" | tr -d ' ')"
case "${package}" in
    ndk\;*) target="${ANDROID_HOME}/ndk/${package#ndk;}" ;;
    build-tools\;*) target="${ANDROID_HOME}/build-tools/${package#build-tools;}" ;;
    platforms\;*) target="${ANDROID_HOME}/platforms/${package#platforms;}" ;;
    *) exit 2 ;;
esac
if [[ "${calls}" -le "${FAKE_FAIL_FIRST:-0}" ]]; then
    mkdir -p "${target}"
    touch "${target}/partial"
    exit 1
fi
mkdir -p "${target}"
EOF
    chmod +x "${work}/sdkmanager"
}

# new_case: a fresh SDK with the expected toolchains on it, and clean outputs.
new_case() {
    case_dir="$(mktemp -d "${work}/case.XXXXXX")"
    export ANDROID_HOME="${case_dir}/sdk"
    mkdir -p "${ANDROID_HOME}/ndk/27.3.13750724" "${ANDROID_HOME}/build-tools/36.1.0" \
        "${ANDROID_HOME}/build-tools/36.0.0" "${ANDROID_HOME}/platforms/android-36" "${case_dir}/jdk17"
    export JAVA_HOME_17_X64="${case_dir}/jdk17"
    export SDKMANAGER="${work}/sdkmanager"
    export FAKE_CALLS_FILE="${case_dir}/sdkmanager_calls"
    : > "${FAKE_CALLS_FILE}"
    unset FAKE_FAIL_FIRST NDK_MAJOR NDK_FALLBACK BUILD_TOOLS_VERSION BUILD_TOOLS_FALLBACK PLATFORM_API JAVA_MAJOR IMAGE_OS_EXPECTED
    export ImageOS=ubuntu26
    export INSTALL_RETRY_DELAY=0
    export INSTALL_RETRIES=3
    export EXPECTATIONS_FILE="${script_dir}/toolchain-expectations.conf"
    out="${case_dir}/output"
    export GITHUB_OUTPUT="${out}"
    export GITHUB_ENV="${case_dir}/env"
    export GITHUB_PATH="${case_dir}/path"
    export GITHUB_STEP_SUMMARY="${case_dir}/summary"
    : > "${out}"
    : > "${GITHUB_ENV}"
    : > "${GITHUB_PATH}"
    : > "${GITHUB_STEP_SUMMARY}"
}

run_resolver() {
    "${resolver}" > "${case_dir}/log" 2>&1
    status=$?
}

calls() {
    wc -l < "${FAKE_CALLS_FILE}" | tr -d ' '
}

write_fake_sdkmanager

echo "== everything on the image"
new_case
run_resolver
check "exits 0" 0 "${status}"
check "uses the image NDK" "27.3.13750724 image" "$(output_value ndk_version) $(output_value ndk_source)"
check "uses the image build-tools 36.1.x, not 36.0.0" "36.1.0 image" "$(output_value build_tools_version) $(output_value build_tools_source)"
check "uses the image platform" "image" "$(output_value platform_source)"
check "uses the image Java" "image" "$(output_value java_source)"
check "downloads nothing" 0 "$(calls)"
check "flags no download" "false" "$(output_value toolchain_downloaded)"
check "flags no drift" "false" "$(output_value image_drift)"
check "hands the NDK to Gradle" "1" "$(grep -c '^ORG_GRADLE_PROJECT_ndkVersion=27.3.13750724$' "${GITHUB_ENV}")"
check "hands the build-tools to Gradle" "1" "$(grep -c '^ORG_GRADLE_PROJECT_buildToolsVersion=36.1.0$' "${GITHUB_ENV}")"
check "selects the image JDK" "1" "$(grep -c "^JAVA_HOME=${JAVA_HOME_17_X64}\$" "${GITHUB_ENV}")"

echo "== highest NDK of the expected major wins"
new_case
mkdir -p "${ANDROID_HOME}/ndk/27.1.12297006" "${ANDROID_HOME}/ndk/27.10.1" "${ANDROID_HOME}/ndk/28.0.1"
run_resolver
check "picks 27.10.1" "27.10.1" "$(output_value ndk_version)"

echo "== NDK major missing on the image"
new_case
rm -rf "${ANDROID_HOME}/ndk/27.3.13750724"
mkdir -p "${ANDROID_HOME}/ndk/29.0.14206865"
run_resolver
check "exits 0" 0 "${status}"
check "installs the fallback" "ndk;27.3.13750724" "$(head -n 1 "${FAKE_CALLS_FILE}")"
check "uses the fallback and says it was downloaded" "27.3.13750724 downloaded" "$(output_value ndk_version) $(output_value ndk_source)"
check "flags the download" "true" "$(output_value toolchain_downloaded)"
check "warns in the log" "1" "$(grep -c '^::warning::A toolchain was downloaded' "${case_dir}/log")"
check "writes the download to the summary" "1" "$(grep -c 'Something was downloaded' "${GITHUB_STEP_SUMMARY}")"

echo "== build-tools minor missing on the image"
new_case
rm -rf "${ANDROID_HOME}/build-tools/36.1.0"
run_resolver
check "installs 36.1.0 and does not accept 36.0.0" "build-tools;36.1.0" "$(head -n 1 "${FAKE_CALLS_FILE}")"
check "reports build-tools downloaded" "36.1.0 downloaded" "$(output_value build_tools_version) $(output_value build_tools_source)"

echo "== platform missing on the image"
new_case
rm -rf "${ANDROID_HOME}/platforms/android-36"
run_resolver
check "installs the platform" "platforms;android-36" "$(head -n 1 "${FAKE_CALLS_FILE}")"

echo "== install fails twice, then succeeds"
new_case
rm -rf "${ANDROID_HOME}/ndk/27.3.13750724"
export FAKE_FAIL_FIRST=2
run_resolver
check "exits 0" 0 "${status}"
check "tries three times" 3 "$(calls)"
check "removes the partial download" "no" "$([[ -e "${ANDROID_HOME}/ndk/27.3.13750724/partial" ]] && echo yes || echo no)"
check "ends up downloaded" "downloaded" "$(output_value ndk_source)"

echo "== install always fails"
new_case
rm -rf "${ANDROID_HOME}/ndk/27.3.13750724"
export FAKE_FAIL_FIRST=99
run_resolver
check "fails the job" 1 "${status}"
check "tries every attempt" 3 "$(calls)"
check "says why" "1" "$(grep -c 'could not install ndk;27.3.13750724 after 3 attempts' "${case_dir}/log")"

echo "== no JDK of the expected major"
new_case
unset JAVA_HOME_17_X64
run_resolver
check "asks for setup-java" "downloaded" "$(output_value java_source)"
check "names the Java major to install" "17" "$(output_value java_major)"
check "flags the download" "true" "$(output_value toolchain_downloaded)"

echo "== Java major comes from the expectations"
new_case
export JAVA_MAJOR=21
run_resolver
check "asks for setup-java for the expected major, not 17" "downloaded 21" "$(output_value java_source) $(output_value java_major)"

echo "== different runner image"
new_case
export ImageOS=ubuntu99
run_resolver
check "does not fail" 0 "${status}"
check "flags the drift" "true $(printf 'ubuntu99')" "$(output_value image_drift) $(output_value image_os)"
check "warns in the log" "1" "$(grep -c '^::warning::Runner image is ubuntu99, expected ubuntu26' "${case_dir}/log")"
check "does not count as a download" "false" "$(output_value toolchain_downloaded)"

echo "== environment overrides the expectations file"
new_case
export NDK_MAJOR=99
export NDK_FALLBACK=27.1.12297006
run_resolver
check "installs the overridden fallback" "ndk;27.1.12297006" "$(head -n 1 "${FAKE_CALLS_FILE}")"

echo "== missing expectation"
new_case
grep -v '^NDK_MAJOR=' "${EXPECTATIONS_FILE}" > "${case_dir}/expectations.env"
export EXPECTATIONS_FILE="${case_dir}/expectations.env"
run_resolver
check "fails the job" 1 "${status}"

echo
echo "${checks} checks, ${failures} failed"
[[ "${failures}" -eq 0 ]]
