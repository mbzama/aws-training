#!/usr/bin/env bash
#
# Provision the ALB (HTTPS 443) -> EC2 (Express HTTPS 8860) stack, then wait
# until the target is actually serving traffic.
#
# `terraform apply` returns as soon as the ALB exists, but the instance still
# has to install Node and start the service, so a bare apply leaves you with a
# stack that 503s for a few minutes. This waits for the target group to report
# healthy and then smoke-tests the endpoint.
#
# Usage: ./setup-infra.sh [options]
#   -r, --region REGION          AWS region            (default: us-east-1)
#   -p, --name-prefix PREFIX     Resource name prefix  (default: express-api)
#   -t, --instance-type TYPE     EC2 instance type     (default: t3.small)
#       --restrict-to-my-ip      Allow ALB access only from this machine's IP
#   -y, --auto-approve           Skip the confirmation prompt
#       --no-wait                Apply and exit without waiting for health
#   -h, --help                   Show this help
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

HEALTH_TIMEOUT=600 # seconds to wait for the target to go healthy
POLL_INTERVAL=10

AUTO_APPROVE=false
RESTRICT_IP=false
WAIT_FOR_HEALTH=true
TF_VARS=()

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
  sed -n '3,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

# bash 3.2 (the macOS default) treats "${arr[@]}" on an empty array as an
# unbound variable under `set -u`, hence the guard.
tf_vars() {
  echo "${TF_VARS[@]+"${TF_VARS[@]}"}"
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
  case "$1" in
    -r | --region)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      TF_VARS+=("-var=aws_region=$2")
      shift 2
      ;;
    -p | --name-prefix)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      TF_VARS+=("-var=name_prefix=$2")
      shift 2
      ;;
    -t | --instance-type)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      TF_VARS+=("-var=ec2_instance_type=$2")
      shift 2
      ;;
    --restrict-to-my-ip)
      RESTRICT_IP=true
      shift
      ;;
    -y | --auto-approve)
      AUTO_APPROVE=true
      shift
      ;;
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

if ! CALLER=$(aws sts get-caller-identity --query 'join(` `, [Account, Arn])' --output text 2>/dev/null); then
  die "AWS credentials are not configured or have expired. Run 'aws configure' or refresh your SSO session."
fi
echo "    terraform $(terraform version -json 2>/dev/null | sed -n 's/.*"terraform_version": *"\([^"]*\)".*/\1/p' || echo '?')"
echo "    aws identity: ${CALLER}"

if $RESTRICT_IP; then
  MY_IP=$(curl -fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]') ||
    die "could not determine this machine's public IP"
  [[ -n $MY_IP ]] || die "could not determine this machine's public IP"
  TF_VARS+=("-var=allowed_client_cidr=${MY_IP}/32")
  echo "    restricting ALB access to ${MY_IP}/32"
fi

# ---------------------------------------------------------------------------
# Plan and apply
# ---------------------------------------------------------------------------

step "terraform init"
terraform init -input=false

step "terraform plan"
# shellcheck disable=SC2046 # deliberate word splitting of the -var list
terraform plan -input=false -out=tfplan $(tf_vars)

if ! $AUTO_APPROVE; then
  if [[ ! -t 0 ]]; then
    rm -f tfplan
    die "not running interactively; re-run with --auto-approve to apply without a prompt"
  fi
  echo
  read -r -p "Apply this plan? [y/N] " REPLY
  if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    rm -f tfplan
    echo "Aborted; nothing was created."
    exit 0
  fi
fi

step "terraform apply"
# Keep the plan file on failure so it can be inspected; remove it on success.
terraform apply -input=false tfplan
rm -f tfplan

# ---------------------------------------------------------------------------
# Wait for the target to come into service
# ---------------------------------------------------------------------------

REGION=$(terraform output -raw aws_region)
TG_ARN=$(terraform output -raw target_group_arn)
API_URL=$(terraform output -raw api_base_url)
INSTANCE_ID=$(terraform output -raw ec2_instance_id)

if ! $WAIT_FOR_HEALTH; then
  step "Skipping health wait (--no-wait)"
  echo "    ${API_URL} will return 503 until the target is healthy."
  exit 0
fi

step "Waiting for the target to pass health checks"
echo "    The instance is installing Node and starting the service; this"
echo "    usually takes 3-5 minutes on first boot."
echo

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
  echo
  echo "Target did not become healthy within ${HEALTH_TIMEOUT}s (last state: ${LAST_STATE:-unknown})." >&2
  echo "The infrastructure exists; the app may still be starting. To investigate:" >&2
  echo "  aws ssm start-session --target ${INSTANCE_ID} --region ${REGION}" >&2
  echo "  sudo tail -100 /var/log/cloud-init-output.log" >&2
  echo "  sudo journalctl -u express-api -n 100 --no-pager" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Smoke test
# ---------------------------------------------------------------------------

step "Smoke test"
# -k because the ALB certificate is self-signed; see README.
echo "    GET ${API_URL}/health"
if ! curl -kfsS --max-time 15 "${API_URL}/health"; then
  echo >&2
  die "target reports healthy but ${API_URL}/health did not respond"
fi
echo

step "Ready"
cat <<EOF

  API base URL   ${API_URL}
  Instance       ${INSTANCE_ID}
  Region         ${REGION}

  The ALB certificate is self-signed, so pass -k:

    curl -k ${API_URL}/health
    curl -k ${API_URL}/api/info

  Deploy app changes without replacing the instance:

    ./deploy-app.sh

  Tear everything down:

    terraform destroy

EOF
