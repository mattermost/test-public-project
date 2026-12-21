#!/usr/bin/env bash
#
# Installs the Android emulator and the system image of an API level for an emulator lane. The runner image ships the SDK
# (platform-tools, the platforms, the command-line tools) but not the emulator or any system image, so those are restored
# from the cache or installed (with retries). platform-tools and the platform are only installed if the image lacks them.
#
# Usage: install_emulator.sh licenses | apply-cache | install
#
# Environment:
#   API_LEVEL            the Android API level, a whole number (required for apply-cache and install)
#   ANDROID_HOME         default /usr/local/lib/android/sdk
#   SDK_CACHE_DIR        where cached components are kept, default .android-sdk-cache
#   SDKMANAGER           default sdkmanager
#   INSTALL_RETRIES      install attempts, default 3
#   INSTALL_RETRY_DELAY  seconds between attempts, default 10
#   GITHUB_STEP_SUMMARY  written when set

set -euo pipefail

ANDROID_HOME="${ANDROID_HOME:-/usr/local/lib/android/sdk}"
SDK_CACHE_DIR="${SDK_CACHE_DIR:-.android-sdk-cache}"
SDKMANAGER="${SDKMANAGER:-sdkmanager}"
INSTALL_RETRIES="${INSTALL_RETRIES:-3}"
INSTALL_RETRY_DELAY="${INSTALL_RETRY_DELAY:-10}"

fail() {
    echo "::error::install_emulator: $*" >&2
    exit 1
}

check_api_level() {
    [[ "${API_LEVEL:-}" =~ ^[0-9]+$ ]] || fail "API_LEVEL must be a whole number, got '${API_LEVEL:-}'"
}

# The SDK directories (relative to ANDROID_HOME) and the sdkmanager packages they come from.
component_dirs() {
    printf '%s\n' "platform-tools" "emulator" "platforms/android-${API_LEVEL}" "system-images/android-${API_LEVEL}"
}

package_for() {
    case "$1" in
        platform-tools) echo "platform-tools" ;;
        emulator) echo "emulator" ;;
        platforms/*) echo "platforms;android-${API_LEVEL}" ;;
        system-images/*) echo "system-images;android-${API_LEVEL};google_apis;x86_64" ;;
    esac
}

# The system image counts as present only with its google_apis/x86_64 flavour, which is what the AVD is made from.
present() {
    case "$1" in
        system-images/*) [[ -d "${ANDROID_HOME}/$1/google_apis/x86_64" ]] ;;
        *) [[ -d "${ANDROID_HOME}/$1" ]] ;;
    esac
}

# Not under pipefail: `yes` exits 141 (SIGPIPE) once sdkmanager closes stdin.
accept_licenses() {
    local out
    mkdir -p "${HOME}/.android"
    out="$(mktemp)"
    { yes || true; } | "${SDKMANAGER}" --licenses > "${out}" 2>&1 || true
    if grep -q "All SDK package licenses accepted" "${out}"; then
        echo "All SDK package licenses accepted."
    else
        echo "Licenses not fully accepted:"
        cat "${out}"
        rm -f "${out}"
        exit 1
    fi
    rm -f "${out}"
}

# Restores what the image lacks from the cache; what the image has is not overwritten.
apply_cache() {
    local rel

    check_api_level
    while IFS= read -r rel; do
        if [[ -d "${SDK_CACHE_DIR}/${rel}" ]] && ! present "${rel}"; then
            rm -rf "${ANDROID_HOME:?}/${rel}"
            mkdir -p "$(dirname "${ANDROID_HOME}/${rel}")"
            cp -a "${SDK_CACHE_DIR}/${rel}" "${ANDROID_HOME}/${rel}"
            echo "Restored ${rel} from the cache"
        fi
    done < <(component_dirs)
}

install_missing() {
    local rel attempt rows="" missing=() packages=()

    check_api_level
    while IFS= read -r rel; do
        if present "${rel}"; then
            rows="${rows}| ${rel} | in the image or restored from the cache |"$'\n'
        else
            missing+=("${rel}")
            packages+=("$(package_for "${rel}")")
        fi
    done < <(component_dirs)

    if ((${#missing[@]} > 0)); then
        for ((attempt = 1; attempt <= INSTALL_RETRIES; attempt++)); do
            echo "SDK install attempt ${attempt}/${INSTALL_RETRIES}: ${packages[*]}"
            if { yes || true; } | "${SDKMANAGER}" --install "${packages[@]}"; then
                break
            fi
            if ((attempt == INSTALL_RETRIES)); then
                fail "could not install ${packages[*]} after ${INSTALL_RETRIES} attempts"
            fi
            echo "Attempt ${attempt} failed, retrying..."
            sleep "${INSTALL_RETRY_DELAY}"
        done
        for rel in "${missing[@]}"; do
            present "${rel}" || fail "${rel} is still missing after the install"
            # Kept for the cache the workflow saves.
            mkdir -p "$(dirname "${SDK_CACHE_DIR}/${rel}")"
            rm -rf "${SDK_CACHE_DIR:?}/${rel}"
            cp -a "${ANDROID_HOME}/${rel}" "${SDK_CACHE_DIR}/${rel}"
            rows="${rows}| ${rel} | installed |"$'\n'
        done
    fi

    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        {
            echo "### Emulator install (API ${API_LEVEL})"
            echo
            echo "| Component | Source |"
            echo "|---|---|"
            printf '%s' "${rows}"
        } >> "${GITHUB_STEP_SUMMARY}"
    fi
}

case "${1:-}" in
    licenses) accept_licenses ;;
    apply-cache) apply_cache ;;
    install) install_missing ;;
    *) fail "usage: install_emulator.sh licenses | apply-cache | install" ;;
esac
