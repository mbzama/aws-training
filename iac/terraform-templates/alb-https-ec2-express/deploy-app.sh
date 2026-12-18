#!/usr/bin/env bash
#
# Push the current apps/alb-https-ec2-express source to the running instance
# and restart the service, without replacing the instance.
#
# Code is delivered over SSM Run Command (no SSH key, no inbound port), the new
# source is syntax-checked before the service is touched, and the deploy rolls
# back to the previous version if the app fails to serve after restart.
#
# Terraform ignores user_data changes (see main.tf), so this is the way to ship
# app edits. `terraform apply` only re-bakes the code onto a brand new instance.
#
# Usage: ./deploy-app.sh [options]
#       --no-wait     Skip waiting for the ALB target to return to healthy
#   -h, --help        Show this help
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

APP_SRC_DIR="${SCRIPT_DIR}/../../../apps/alb-https-ec2-express"

# These must match what user_data.sh.tftpl provisions on the instance.
REMOTE_APP_DIR=/opt/express-api
REMOTE_APP_USER=expressapi
SERVICE_NAME=express-api

SSM_TIMEOUT=300 # seconds to wait for the remote command
HEALTH_TIMEOUT=180
POLL_INTERVAL=5

WAIT_FOR_HEALTH=true

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

die() {
  echo "error: $*" >&2
  exit 1
}

step() {
  echo
  echo "==> $*"
}

usage() {
  sed -n '3,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

# base64 with no line wrapping, portable between macOS and GNU coreutils.
b64() {
  base64 <"$1" | tr -d '\n'
}

TMP_DIR=""
cleanup() {
  if [[ -n $TMP_DIR && -d $TMP_DIR ]]; then
    rm -rf "$TMP_DIR"
  fi
  # Must return 0: in bash 3.2 a failing last command in an EXIT trap becomes
  # the script's exit status.
  return 0
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-wait)
      WAIT_FOR_HEALTH=false
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      echo >&2
      usage >&2
      exit 1
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

step "Checking prerequisites"

require_cmd terraform
require_cmd aws
require_cmd curl
require_cmd base64

[[ -f "${APP_SRC_DIR}/server.js" ]] || die "app source not found at ${APP_SRC_DIR}/server.js"
[[ -f "${APP_SRC_DIR}/package.json" ]] || die "app source not found at ${APP_SRC_DIR}/package.json"

# Catch a local syntax error before shipping it, if node is available here.
if command -v node >/dev/null 2>&1; then
  node --check "${APP_SRC_DIR}/server.js" || die "server.js has a syntax error; not deploying"
  echo "    server.js passes local syntax check"
fi

if ! INSTANCE_ID=$(terraform output -raw ec2_instance_id 2>/dev/null) || [[ -z $INSTANCE_ID ]]; then
  die "no Terraform state here. Run ./setup-infra.sh first."
fi
REGION=$(terraform output -raw aws_region)
APP_PORT=$(terraform output -raw app_port)
API_URL=$(terraform output -raw api_base_url)
TG_ARN=$(terraform output -raw target_group_arn)

echo "    instance ${INSTANCE_ID} in ${REGION}"

step "Checking the instance is reachable over SSM"

PING=$(aws ssm describe-instance-information \
  --region "$REGION" \
  --filters "Key=InstanceIds,Values=${INSTANCE_ID}" \
  --query 'InstanceInformationList[0].PingStatus' \
  --output text 2>/dev/null || echo "None")

if [[ $PING != "Online" ]]; then
  echo "SSM ping status for ${INSTANCE_ID} is '${PING}', expected 'Online'." >&2
  echo "The SSM agent can take a minute or two after boot. If it never comes" >&2
  echo "online, confirm the instance has the AmazonSSMManagedInstanceCore role" >&2
  echo "and outbound internet access." >&2
  exit 1
fi
echo "    SSM ping status: Online"

# ---------------------------------------------------------------------------
# Build the remote deploy script
#
# The whole script is base64'd into a single SSM command, which sidesteps every
# layer of shell and JSON quoting between here and the instance.
# ---------------------------------------------------------------------------

step "Packaging app source"

TMP_DIR=$(mktemp -d)
REMOTE_SCRIPT="${TMP_DIR}/remote-deploy.sh"
PARAMS_FILE="${TMP_DIR}/ssm-params.json"

PKG_B64=$(b64 "${APP_SRC_DIR}/package.json")
SRV_B64=$(b64 "${APP_SRC_DIR}/server.js")

echo "    server.js    $(wc -c <"${APP_SRC_DIR}/server.js" | tr -d ' ') bytes"
echo "    package.json $(wc -c <"${APP_SRC_DIR}/package.json" | tr -d ' ') bytes"

{
  # Header: quoted heredoc, nothing expands locally.
  cat <<'REMOTE_HEAD'
#!/bin/bash
set -Eeuo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "this script must run as root" >&2
  exit 1
fi
REMOTE_HEAD

  # Values injected from the local side.
  printf 'APP_DIR=%s\n' "$REMOTE_APP_DIR"
  printf 'APP_USER=%s\n' "$REMOTE_APP_USER"
  printf 'SERVICE=%s\n' "$SERVICE_NAME"
  printf 'APP_PORT=%s\n' "$APP_PORT"
  printf "PKG_B64='%s'\n" "$PKG_B64"
  printf "SRV_B64='%s'\n" "$SRV_B64"

  # Body: quoted heredoc again, so these are the instance's own variables.
  cat <<'REMOTE_BODY'

BACKUP=$(mktemp -d)
cp -a "$APP_DIR/server.js" "$BACKUP/server.js"
cp -a "$APP_DIR/package.json" "$BACKUP/package.json"
echo "backed up current version to $BACKUP"

rollback() {
  echo "--- deploy failed; rolling back to the previous version ---" >&2
  cp -a "$BACKUP/server.js" "$APP_DIR/server.js" || true
  cp -a "$BACKUP/package.json" "$APP_DIR/package.json" || true
  chown -R "$APP_USER:$APP_USER" "$APP_DIR" || true
  systemctl restart "$SERVICE" || true
  exit 1
}
trap rollback ERR

printf '%s' "$PKG_B64" | base64 -d > "$APP_DIR/package.json"
printf '%s' "$SRV_B64" | base64 -d > "$APP_DIR/server.js"

# Reject unparseable code before the running service is touched.
node --check "$APP_DIR/server.js"

cd "$APP_DIR"
npm install --omit=dev --no-audit --no-fund
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

systemctl restart "$SERVICE"

# Prove it is serving locally before calling this a success. systemd's
# Restart=always means "active" alone does not mean the app came up.
for _ in $(seq 1 20); do
  if curl -ksf --max-time 3 "https://127.0.0.1:$APP_PORT/health" > /dev/null; then
    trap - ERR
    rm -rf "$BACKUP"
    echo "--- deploy OK ---"
    curl -ks "https://127.0.0.1:$APP_PORT/health"
    echo
    node --version
    exit 0
  fi
  sleep 1
done

echo "service did not pass its local health check after restart" >&2
journalctl -u "$SERVICE" -n 40 --no-pager >&2 || true
rollback
REMOTE_BODY
} >"$REMOTE_SCRIPT"

bash -n "$REMOTE_SCRIPT" || die "generated remote script is not valid bash (this is a bug in deploy-app.sh)"

REMOTE_B64=$(b64 "$REMOTE_SCRIPT")

# base64 output is JSON-safe (A-Za-z0-9+/=), so this needs no escaping.
{
  printf '{"commands":['
  printf '"set -e",'
  printf '"echo %s | base64 -d > /tmp/deploy-express-api.sh",' "$REMOTE_B64"
  printf '"trap '\''rm -f /tmp/deploy-express-api.sh'\'' EXIT",'
  printf '"sudo -n bash /tmp/deploy-express-api.sh"'
  printf ']}'
} >"$PARAMS_FILE"

# ---------------------------------------------------------------------------
# Ship it
# ---------------------------------------------------------------------------

step "Sending deploy command via SSM"

CMD_ID=$(aws ssm send-command \
  --region "$REGION" \
  --instance-ids "$INSTANCE_ID" \
  --document-name AWS-RunShellScript \
  --comment "deploy alb-https-ec2-express" \
  --parameters "file://${PARAMS_FILE}" \
  --query 'Command.CommandId' \
  --output text) || die "ssm send-command failed"

echo "    command id ${CMD_ID}"

DEADLINE=$(($(date +%s) + SSM_TIMEOUT))
STATUS="Pending"

while [[ $(date +%s) -lt $DEADLINE ]]; do
  STATUS=$(aws ssm get-command-invocation \
    --region "$REGION" \
    --command-id "$CMD_ID" \
    --instance-id "$INSTANCE_ID" \
    --query 'Status' \
    --output text 2>/dev/null || echo "Pending")

  case "$STATUS" in
    Success | Failed | Cancelled | TimedOut) break ;;
  esac

  sleep "$POLL_INTERVAL"
done

STDOUT=$(aws ssm get-command-invocation --region "$REGION" --command-id "$CMD_ID" \
  --instance-id "$INSTANCE_ID" --query 'StandardOutputContent' --output text 2>/dev/null || true)
STDERR=$(aws ssm get-command-invocation --region "$REGION" --command-id "$CMD_ID" \
  --instance-id "$INSTANCE_ID" --query 'StandardErrorContent' --output text 2>/dev/null || true)

if [[ -n ${STDOUT//[[:space:]]/} ]]; then
  echo
  echo "--- remote output ---"
  echo "$STDOUT"
fi

if [[ -n ${STDERR//[[:space:]]/} ]]; then
  echo
  echo "--- remote stderr ---" >&2
  echo "$STDERR" >&2
fi

if [[ $STATUS != "Success" ]]; then
  echo
  echo "Deploy command finished with status: ${STATUS}" >&2
  echo "The previous version was restored on the instance." >&2
  echo "Full invocation:" >&2
  echo "  aws ssm get-command-invocation --region ${REGION} --command-id ${CMD_ID} --instance-id ${INSTANCE_ID}" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Confirm through the ALB
# ---------------------------------------------------------------------------

if ! $WAIT_FOR_HEALTH; then
  step "Deployed (skipped ALB health wait)"
  exit 0
fi

step "Waiting for the ALB target to report healthy"

DEADLINE=$(($(date +%s) + HEALTH_TIMEOUT))
LAST_STATE=""
HEALTHY=false

while [[ $(date +%s) -lt $DEADLINE ]]; do
  STATE=$(aws elbv2 describe-target-health \
    --region "$REGION" \
    --target-group-arn "$TG_ARN" \
    --query 'TargetHealthDescriptions[0].TargetHealth.State' \
    --output text 2>/dev/null || echo "unknown")

  if [[ $STATE != "$LAST_STATE" ]]; then
    echo "    [$(date +%H:%M:%S)] target state: ${STATE}"
    LAST_STATE=$STATE
  fi

  if [[ $STATE == "healthy" ]]; then
    HEALTHY=true
    break
  fi

  sleep "$POLL_INTERVAL"
done

if ! $HEALTHY; then
  die "app deployed and serving locally, but the ALB target is '${LAST_STATE:-unknown}' after ${HEALTH_TIMEOUT}s"
fi

step "Verifying through the ALB"
echo "    GET ${API_URL}/health"
curl -kfsS --max-time 15 "${API_URL}/health" || die "ALB target is healthy but ${API_URL}/health did not respond"
echo

step "Deployed"
echo
echo "  curl -k ${API_URL}/api/info"
echo
