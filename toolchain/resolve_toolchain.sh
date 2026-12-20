#!/usr/bin/env bash
#
# Resolve the Android toolchain on a CI runner.
#
# Prefer what the runner image already ships: any NDK <NDK_MAJOR>.x, any build-tools
# <BUILD_TOOLS_VERSION>.x, platform android-<PLATFORM_API> and JAVA_HOME_<JAVA_MAJOR>_X64. Only when the
# image lacks one of them is the fallback installed (sdkmanager, with retries), and that is flagged in the
# job summary, a warning annotation and the step outputs so someone can review the expected versions.
# A runner image that is not IMAGE_OS_EXPECTED is flagged the same way. Neither case fails the build.
#
# Environment:
#   EXPECTATIONS_FILE    expectations file, default .github/toolchain-expectations.conf; values already
#                        set in the environment win over the file
#   ANDROID_HOME         Android SDK root (ANDROID_SDK_ROOT is the fallback)
#   SDKMANAGER           sdkmanager to install with, default $ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager
#   INSTALL_RETRIES      install attempts per component, default 3
#   INSTALL_RETRY_DELAY  seconds between attempts, default 5
#   GITHUB_ENV, GITHUB_OUTPUT, GITHUB_PATH, GITHUB_STEP_SUMMARY  written when set

set -euo pipefail

EXPECTATIONS_FILE="${EXPECTATIONS_FILE:-.github/toolchain-expectations.conf}"
INSTALL_RETRIES="${INSTALL_RETRIES:-3}"
INSTALL_RETRY_DELAY="${INSTALL_RETRY_DELAY:-5}"

REQUIRED_KEYS="IMAGE_OS_EXPECTED JAVA_MAJOR NDK_MAJOR NDK_FALLBACK BUILD_TOOLS_VERSION BUILD_TOOLS_FALLBACK PLATFORM_API"

summary_rows=""
downloaded=false

fail() {
    echo "::error::resolve_toolchain: $*" >&2
    exit 1
}

load_expectations() {
    local line key value required

    [[ -f "${EXPECTATIONS_FILE}" ]] || fail "expectations file ${EXPECTATIONS_FILE} not found"

    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%%#*}"
        line="${line//[[:space:]]/}"
        [[ -n "${line}" ]] || continue
        key="${line%%=*}"
        value="${line#*=}"
        [[ "${key}" =~ ^[A-Z0-9_]+$ ]] || continue
        # The environment wins, so a run can override one expectation.
        if [[ -z "${!key+x}" ]]; then
            export "${key}=${value}"
        fi
    done < "${EXPECTATIONS_FILE}"

    for required in ${REQUIRED_KEYS}; do
        [[ -n "${!required:-}" ]] || fail "${required} is not set in ${EXPECTATIONS_FILE}"
    done
}

emit_output() {
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        echo "$1=$2" >> "${GITHUB_OUTPUT}"
    fi
}

emit_env() {
    if [[ -n "${GITHUB_ENV:-}" ]]; then
        echo "$1=$2" >> "${GITHUB_ENV}"
    fi
}

add_row() {
    # toolchain, expected, used, source
    summary_rows="${summary_rows}| $1 | $2 | $3 | $4 |"$'\n'
}

# The highest directory under $1 whose name starts with "$2.", empty when there is none.
find_installed() {
    local dir="$1" prefix="$2" best="" candidate name

    [[ -d "${dir}" ]] || return 0
    for candidate in "${dir}/${prefix}".*/; do
        [[ -d "${candidate}" ]] || continue
        name="$(basename "${candidate}")"
        if [[ -z "${best}" ]] || [[ "$(printf '%s\n%s\n' "${best}" "${name}" | sort -V | tail -n 1)" == "${name}" ]]; then
            best="${name}"
        fi
    done
    printf '%s' "${best}"
}

# Install an SDK package with retries. $1 is the sdkmanager package, $2 the directory it installs to
# (checked after each attempt and removed, with sdkmanager's temp files, before the next one).
install_component() {
    local package="$1" target="$2" attempt

    for ((attempt = 1; attempt <= INSTALL_RETRIES; attempt++)); do
        echo "::group::sdkmanager install ${package} (attempt ${attempt}/${INSTALL_RETRIES})"
        if "${SDKMANAGER}" --sdk_root="${ANDROID_HOME}" --install "${package}" < /dev/null && [[ -d "${target}" ]]; then
            echo "::endgroup::"
            return 0
        fi
        echo "::endgroup::"
        echo "Install of ${package} failed on attempt ${attempt}" >&2
        if [[ -n "${target}" && "${target}" == "${ANDROID_HOME}"/* ]]; then
            rm -rf "${target}"
        fi
        rm -rf "${ANDROID_HOME}/.temp"
        if ((attempt < INSTALL_RETRIES)); then
            sleep "${INSTALL_RETRY_DELAY}"
        fi
    done
    fail "could not install ${package} after ${INSTALL_RETRIES} attempts"
}

resolve_ndk() {
    local found

    found="$(find_installed "${ANDROID_HOME}/ndk" "${NDK_MAJOR}")"
    if [[ -n "${found}" ]]; then
        ndk_version="${found}"
        ndk_source="image"
    else
        install_component "ndk;${NDK_FALLBACK}" "${ANDROID_HOME}/ndk/${NDK_FALLBACK}"
        ndk_version="${NDK_FALLBACK}"
        ndk_source="downloaded"
        downloaded=true
    fi
    emit_env ORG_GRADLE_PROJECT_ndkVersion "${ndk_version}"
    emit_output ndk_version "${ndk_version}"
    emit_output ndk_source "${ndk_source}"
    add_row "NDK" "${NDK_MAJOR}.x" "${ndk_version}" "${ndk_source}"
}

resolve_build_tools() {
    local found

    # shellcheck disable=SC2153 # BUILD_TOOLS_VERSION is exported by load_expectations
    found="$(find_installed "${ANDROID_HOME}/build-tools" "${BUILD_TOOLS_VERSION}")"
    if [[ -n "${found}" ]]; then
        build_tools_version="${found}"
        build_tools_source="image"
    else
        install_component "build-tools;${BUILD_TOOLS_FALLBACK}" "${ANDROID_HOME}/build-tools/${BUILD_TOOLS_FALLBACK}"
        build_tools_version="${BUILD_TOOLS_FALLBACK}"
        build_tools_source="downloaded"
        downloaded=true
    fi
    emit_env ORG_GRADLE_PROJECT_buildToolsVersion "${build_tools_version}"
    emit_output build_tools_version "${build_tools_version}"
    emit_output build_tools_source "${build_tools_source}"
    add_row "Build-tools" "${BUILD_TOOLS_VERSION}.x" "${build_tools_version}" "${build_tools_source}"
}

resolve_platform() {
    local platform_dir="${ANDROID_HOME}/platforms/android-${PLATFORM_API}"

    if [[ -d "${platform_dir}" ]]; then
        platform_source="image"
    else
        install_component "platforms;android-${PLATFORM_API}" "${platform_dir}"
        platform_source="downloaded"
        downloaded=true
    fi
    emit_output platform_source "${platform_source}"
    add_row "Platform" "android-${PLATFORM_API}" "android-${PLATFORM_API}" "${platform_source}"
}

# Java cannot be installed from here: when the image has no JDK of the expected major, the caller falls
# back to actions/setup-java on java_source != image.
resolve_java() {
    local java_var="JAVA_HOME_${JAVA_MAJOR}_X64" java_home

    java_home="${!java_var:-}"
    if [[ -n "${java_home}" && -d "${java_home}" ]]; then
        java_source="image"
        emit_env JAVA_HOME "${java_home}"
        if [[ -n "${GITHUB_PATH:-}" ]]; then
            echo "${java_home}/bin" >> "${GITHUB_PATH}"
        fi
        add_row "Java" "${JAVA_MAJOR}" "${java_home##*/}" "image"
    else
        java_source="downloaded"
        downloaded=true
        add_row "Java" "${JAVA_MAJOR}" "none on the image, setup-java installs it" "downloaded"
    fi
    emit_output java_source "${java_source}"
    emit_output java_major "${JAVA_MAJOR}"
}

detect_image_os() {
    local os_id os_version

    if [[ -n "${ImageOS:-}" ]]; then
        printf '%s' "${ImageOS}"
    elif [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091 # os-release is a plain KEY=value file
        os_id="$(. /etc/os-release && printf '%s' "${ID:-unknown}")"
        # shellcheck disable=SC1091 # os-release is a plain KEY=value file
        os_version="$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")"
        printf '%s%s' "${os_id}" "${os_version%%.*}"
    else
        printf 'unknown'
    fi
}

write_summary() {
    local image_os="$1" drift="$2"

    [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || return 0
    {
        echo "### Android toolchain"
        echo
        echo "Runner image: \`${image_os}\` ${ImageVersion:+(version \`${ImageVersion}\`)}, expected \`${IMAGE_OS_EXPECTED}\`"
        echo
        echo "| Toolchain | Expected | Used | Source |"
        echo "|---|---|---|---|"
        printf '%s' "${summary_rows}"
        echo
        if [[ "${drift}" == "true" ]]; then
            echo "> **Runner image changed** from \`${IMAGE_OS_EXPECTED}\` to \`${image_os}\`. Review the expected toolchain versions and test."
        fi
        if [[ "${downloaded}" == "true" ]]; then
            echo "> **Something was downloaded** because the image does not ship the expected version. Review whether the expected version should be bumped, and test accordingly."
        fi
    } >> "${GITHUB_STEP_SUMMARY}"
}

main() {
    local image_os drift=false

    load_expectations

    ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
    [[ -n "${ANDROID_HOME}" && -d "${ANDROID_HOME}" ]] || fail "ANDROID_HOME is not set to an existing directory"
    SDKMANAGER="${SDKMANAGER:-${ANDROID_HOME}/cmdline-tools/latest/bin/sdkmanager}"

    resolve_ndk
    resolve_build_tools
    resolve_platform
    resolve_java

    image_os="$(detect_image_os)"
    if [[ "${image_os}" != "${IMAGE_OS_EXPECTED}" ]]; then
        drift=true
        echo "::warning::Runner image is ${image_os}, expected ${IMAGE_OS_EXPECTED}. Review the expected toolchain versions and test."
    fi
    if [[ "${downloaded}" == "true" ]]; then
        echo "::warning::A toolchain was downloaded because the runner image does not ship the expected version. Review whether to bump the expected version, and test accordingly."
    fi

    emit_output image_os "${image_os}"
    emit_output image_drift "${drift}"
    emit_output toolchain_downloaded "${downloaded}"
    write_summary "${image_os}" "${drift}"

    echo "Toolchain: NDK ${ndk_version} (${ndk_source}), build-tools ${build_tools_version} (${build_tools_source}), platform ${platform_source}, Java ${java_source}, image ${image_os}"
}

main "$@"
