#!/usr/bin/env bash
# The Mobile v2 Maestro workers' per-flow setup and teardown (e2e-test-stack-mobile-v2-maestro.yml), as Test System
# IO's dispatch-run pre-unit-command and post-unit-command, from the mattermost-mobile checkout (dispatch-run's
# repo-dir) of the commit under test.
#
# The per-flow steps of mobile's detox/maestro/scripts/tsio_maestro.sh `test`, which dispatch-run's hooks now run
# around its own `maestro test`, so no `maestro` wrapper sits on PATH. dispatch-run itself keeps Maestro's debug output
# with the flow and scrubs the seeded secrets (redact-env-keys) after post and before anything is reported.
#   pre      1. confirms a config restore an earlier flow on this worker left pending; while it is unconfirmed, the flow
#               does not run
#            2. resets the app: on iOS reinstalls it (reset_ios_app.sh), so the flows skip clearState's racy reinstall
#               (the iOS maestro-env sets MAESTRO_APP_RESET_BY_RUNNER=true; a flow whose reset fails does not run)
#            3. patches the server config a config-gated flow needs and waits until the client config serves it, with
#               CONFIG_CONFIRM_TIMED_OUT_WRITE=1 so a timed-out patch cannot land after the restore
#   post     restores that config, also with CONFIG_CONFIRM_TIMED_OUT_WRITE=1 so a timed-out save cannot land after the
#            next flow's patch; it runs after a failed pre and a flow killed at maestro-timeout-ms too, and the pending
#            marker stays until a restore is confirmed
#   restore  confirms a pending restore, for the worker's last step
#   owned-flows <platform> <out-file>
#            for dispatch-begin, before anything is leased: reads the queue's flows from stdin and writes to out-file
#            the config-gated ones whose setting this installation owns, with a notice for each, so begin leaves them
#            out (maestro-exclude-paths) and they are not run rather than failed. Owned means what makes
#            apply_client_config_value.sh exit 3: ExperimentalSettings.RestrictSystemAdmin, or a patched field set by
#            environment variable. It asks SITE_1_URL as ADMIN_USERNAME, signing in and out; every server of a batch
#            runs the same image and environment. When it cannot tell, it warns and leaves the flow queued, and pre
#            still refuses to run it.
# A failed pre reports the flow failed without running it, a failed post fails the flow; dispatch-run gives the reason
# and this script's output. Each worker owns its server, so a flow's config only has to be restored before that
# worker's next flow.
#
# Environment (pre and post also get dispatch-run's TSIO_UNIT_SPEC_PATH, the flow relative to maestro-dir):
#   MAESTRO_HOOK_PLATFORM   ios or android
#   MAESTRO_HOOK_DEVICE     the iOS simulator's UDID; empty on Android
#   MAESTRO_DIR             maestro-dir, relative to the checkout (default detox/maestro)
#   MAESTRO_TSIO_STATE_DIR  holds the pending-restore marker across flows (default $RUNNER_TEMP/maestro-tsio)
#   MAESTRO_TEST_ENV_FILE   the seed's env file (default <maestro-dir>/.maestro-test-env.sh)
#   MAESTRO_APP_ID          default com.mattermost.rnbeta

set -euo pipefail

MAESTRO_DIR="${MAESTRO_DIR:-detox/maestro}"
SCRIPTS="$MAESTRO_DIR/scripts"
STATE_DIR="${MAESTRO_TSIO_STATE_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/maestro-tsio}"
MARKER="$STATE_DIR/pending-restore"
ENV_FILE="${MAESTRO_TEST_ENV_FILE:-$MAESTRO_DIR/.maestro-test-env.sh}"
MAESTRO_APP_ID="${MAESTRO_APP_ID:-com.mattermost.rnbeta}"

usage() {
  echo "usage: $0 pre | post | restore | owned-flows <platform> <out-file>" >&2
  exit 2
}

# tsio_maestro.sh's config_for_flow, keyed by the flow's path under maestro-dir. Sets CFG_KEY, CFG_VALUE and CFG_PATCH
# (what the flow needs, and the client config value that proves it is in force), CFG_RESTORE_VALUE and
# CFG_RESTORE_PATCH (the baseline) and CFG_PRE_FLOW. Fails for a flow that needs no config of its own.
config_for_flow() {
  local flow=$1 platform=$2
  CFG_PRE_FLOW=""
  case "$flow" in
    flows/account/attach_logs_disabled_when_download_logs_off.yml)
      # The flow sets the same value in its own onFlowStart (fixtures/set_allow_download_logs.js); this confirms the
      # client config serves it, since an installation that owns the key answers 200 and keeps its own value.
      CFG_KEY=AllowDownloadLogs
      CFG_VALUE="false"
      CFG_PATCH='{"SupportSettings":{"AllowDownloadLogs":false}}'
      CFG_RESTORE_VALUE=true
      CFG_RESTORE_PATCH='{"SupportSettings":{"AllowDownloadLogs":true}}'
      ;;
    flows/account/report_problem_action.yml)
      # iOS only, as on the v1 lane: the default paid-tier path opens the native mail composer, which cannot open on
      # iOS simulators (no Mail accounts); the link variant opens the report URL in the browser instead.
      [[ "$platform" == ios ]] || return 1
      CFG_KEY=ReportAProblemType
      CFG_VALUE="link"
      CFG_PATCH='{"SupportSettings":{"ReportAProblemType":"link"}}'
      CFG_RESTORE_VALUE=default
      CFG_RESTORE_PATCH='{"SupportSettings":{"ReportAProblemType":"default"}}'
      ;;
    flows/account/report_problem_link_mode.yml)
      CFG_KEY=ReportAProblemType
      CFG_VALUE="link"
      CFG_PATCH='{"SupportSettings":{"ReportAProblemType":"link","ReportAProblemLink":"https://mattermost.com/pl/report_a_problem_licensed"}}'
      CFG_RESTORE_VALUE=default
      CFG_RESTORE_PATCH='{"SupportSettings":{"ReportAProblemType":"default"}}'
      ;;
    flows/account/report_problem_mail_mode.yml)
      # The server rejects ReportAProblemType=email without a valid ReportAProblemMail (model/config.go IsValid).
      CFG_KEY=ReportAProblemType
      CFG_VALUE="email"
      CFG_PATCH='{"SupportSettings":{"ReportAProblemType":"email","ReportAProblemMail":"e2e-report-a-problem@example.com"}}'
      CFG_RESTORE_VALUE=default
      CFG_RESTORE_PATCH='{"SupportSettings":{"ReportAProblemType":"default"}}'
      # A cleared Gmail opens on its first-run onboarding, which the flow expects.
      CFG_PRE_FLOW=clear_gmail
      ;;
    *) return 1 ;;
  esac
}

clear_gmail() {
  echo "==> Clearing Gmail so the flow hits its first-run onboarding"
  adb shell pm clear com.google.android.gm || true
}

load_env() {
  [[ -f "$ENV_FILE" ]] || return 1
  set -a
  # shellcheck disable=SC1090 # written by fixtures/seed.ts on this worker
  source "$ENV_FILE"
  set +a
}

# Confirms the marker's restore. Exit 3 from apply_client_config_value.sh means the installation owns the key, so
# there is nothing to restore; exit 4 means a restore timed out and no later patch completed, so its save may still
# land after the next patch.
restore_pending() {
  [[ -f "$MARKER" ]] || return 0
  local key value patch rc=0
  {
    IFS= read -r key
    IFS= read -r value
    IFS= read -r patch
  } < "$MARKER"
  CONFIG_CONFIRM_TIMED_OUT_WRITE=1 bash "$SCRIPTS/apply_client_config_value.sh" \
    "$SITE_1_URL" "$ADMIN_TOKEN" "$patch" "$key" "$value" > /dev/null || rc=$?
  case "$rc" in
    0) echo "==> Restored ${key}=${value}" ;;
    3) echo "==> ${key} is owned by this installation; nothing to restore" ;;
    4)
      echo "::error::${key}=${value} is unconfirmed: the restore timed out and its save may still land"
      return 1
      ;;
    *)
      echo "::error::${key}=${value} could not be restored"
      return 1
      ;;
  esac
  rm -f "$MARKER"
}

# What run_ci_batches.sh does before each batch: a fresh iOS install, and on Android no browser or app left running.
reset_app() {
  if [[ "$PLATFORM" == ios && -n "$DEVICE" ]]; then
    echo "==> Reinstalling $MAESTRO_APP_ID for a clean state"
    bash "$SCRIPTS/reset_ios_app.sh" "$DEVICE" "$MAESTRO_APP_ID" || return 1
  elif [[ "$PLATFORM" == android ]] && command -v adb > /dev/null 2>&1; then
    adb shell am force-stop com.android.chrome 2> /dev/null || true
    adb shell am force-stop "$MAESTRO_APP_ID" 2> /dev/null || true
    adb reverse tcp:8081 tcp:8081 2> /dev/null || true
  fi
  return 0
}

check_unit() {
  PLATFORM="${MAESTRO_HOOK_PLATFORM:-}"
  DEVICE="${MAESTRO_HOOK_DEVICE:-}"
  FLOW="${TSIO_UNIT_SPEC_PATH:-}"
  case "$PLATFORM" in
    ios | android) ;;
    *) echo "::error::MAESTRO_HOOK_PLATFORM must be ios or android; got '${PLATFORM}'"; exit 2 ;;
  esac
  if [[ -z "$FLOW" ]]; then
    echo "::error::TSIO_UNIT_SPEC_PATH is empty: run this as dispatch-run's pre-unit-command or post-unit-command"
    exit 2
  fi
  mkdir -p "$STATE_DIR"
  load_env || { echo "::error::${ENV_FILE} is missing, so the seed never ran on this worker"; exit 1; }
}

run_pre() {
  check_unit
  if ! restore_pending; then
    echo "::error::Not run: an earlier flow on this worker left its config unrestored, and the restore is still unconfirmed, so ${FLOW} would not run on the baseline"
    exit 1
  fi
  if ! reset_app; then
    echo "::error::Not run: could not reset $MAESTRO_APP_ID for ${FLOW}"
    exit 1
  fi
  config_for_flow "$FLOW" "$PLATFORM" || return 0

  # Written before the patch, so post restores a patch that failed partway or timed out.
  printf '%s\n%s\n%s\n' "$CFG_KEY" "$CFG_RESTORE_VALUE" "$CFG_RESTORE_PATCH" > "$MARKER"
  echo "==> Patching SupportSettings.${CFG_KEY}=${CFG_VALUE} on ${SITE_1_URL} for ${FLOW}"
  local rc=0
  CONFIG_CONFIRM_TIMED_OUT_WRITE=1 bash "$SCRIPTS/apply_client_config_value.sh" \
    "$SITE_1_URL" "$ADMIN_TOKEN" "$CFG_PATCH" "$CFG_KEY" "$CFG_VALUE" || rc=$?
  case "$rc" in
    0) ;;
    3) echo "::error::Not run: ${CFG_KEY}=${CFG_VALUE} is not writable on this server (set by environment variable)"; exit 1 ;;
    4) echo "::error::Not run: ${CFG_KEY}=${CFG_VALUE} is unconfirmed: the patch timed out and its save may still land"; exit 1 ;;
    *) echo "::error::Not run: ${CFG_KEY}=${CFG_VALUE} never reached the client config"; exit 1 ;;
  esac
  if [[ -n "$CFG_PRE_FLOW" ]]; then
    "$CFG_PRE_FLOW"
  fi
}

# A marker is left only by this flow's patch or by a restore an earlier flow could not confirm (then pre failed).
run_post() {
  check_unit
  if ! restore_pending; then
    echo "::error::${FLOW} left its config unrestored; the next flow on this worker confirms the restore before it runs"
    exit 1
  fi
}

run_restore() {
  [[ -f "$MARKER" ]] || { echo "==> No config restore pending"; return 0; }
  load_env || { echo "::error::a config restore is pending but ${ENV_FILE} is missing"; return 1; }
  restore_pending
}

# Whether the patch's fields are owned by this installation: RestrictSystemAdmin, given the /api/v4/config body, or
# any patched field set in the /api/v4/config/environment body.
patch_owned() {
  local patch=$1 config=$2 environment=$3
  jq -en --argjson patch "$patch" --argjson config "$config" --argjson environment "$environment" '
    ($config.ExperimentalSettings.RestrictSystemAdmin == true)
    or ([$patch | to_entries[] | .key as $section | .value | keys[] | $environment[$section][.] // false] | any)
  ' > /dev/null
}

api() {
  curl -fsS --connect-timeout 5 --max-time 30 "$@"
}

run_owned_flows() {
  local platform=${1:-} out=${2:-}
  [[ ( "$platform" == ios || "$platform" == android ) && -n "$out" ]] || usage
  : > "$out"
  local flow gated=()
  while IFS= read -r flow; do
    [[ -n "$flow" ]] || continue
    if config_for_flow "$flow" "$platform"; then
      gated+=("$flow")
    fi
  done
  if [[ ${#gated[@]} -eq 0 ]]; then
    echo "==> No config-gated flow is queued"
    return 0
  fi

  local token="" config="" environment=""
  token=$(jq -n --arg login_id "${ADMIN_USERNAME:-}" --arg password "${ADMIN_PASSWORD:-}" \
    '{login_id: $login_id, password: $password}' |
    api -D - -o /dev/null -H 'Content-Type: application/json' --data-binary @- "${SITE_1_URL:-}/api/v4/users/login" |
    tr -d '\r' | awk 'tolower($1) == "token:" { print $2 }') || token=""
  if [[ -n "$token" ]]; then
    config=$(api -H "Authorization: Bearer ${token}" "${SITE_1_URL}/api/v4/config") || config=""
    environment=$(api -H "Authorization: Bearer ${token}" "${SITE_1_URL}/api/v4/config/environment") || environment=""
    api -X POST -H "Authorization: Bearer ${token}" "${SITE_1_URL}/api/v4/users/logout" > /dev/null || true
  fi
  if ! jq -e 'type == "object"' <<< "${config:-null}" > /dev/null 2>&1 ||
    ! jq -e 'type == "object"' <<< "${environment:-null}" > /dev/null 2>&1; then
    echo "::warning::Could not read which settings this installation owns, so the ${#gated[@]} config-gated flow(s) stay queued; one whose setting is owned fails in pre-unit-command"
    return 0
  fi

  for flow in "${gated[@]}"; do
    config_for_flow "$flow" "$platform"
    if patch_owned "$CFG_PATCH" "$config" "$environment"; then
      echo "::notice title=Not run: setting owned by this installation::${flow} needs SupportSettings.${CFG_KEY}=${CFG_VALUE}, which this installation owns (RestrictSystemAdmin, or set by environment variable), so the lane leaves it out"
      echo "$flow" >> "$out"
    else
      echo "==> ${flow}: SupportSettings.${CFG_KEY} is writable"
    fi
  done
}

case "${1:-}" in
  pre) run_pre ;;
  post) run_post ;;
  restore) run_restore ;;
  owned-flows) run_owned_flows "${2:-}" "${3:-}" ;;
  *) usage ;;
esac
