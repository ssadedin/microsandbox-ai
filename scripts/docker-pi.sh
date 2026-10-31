#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${PI_IMAGE:-ssadedin/pi-tin}"

#if ! docker image inspect "$IMAGE" &>/dev/null; then
#    echo "Image '$IMAGE' not found. Building from $(dirname "$SCRIPT_DIR")..." >&2
#    docker build -t "$IMAGE" "$(dirname "$SCRIPT_DIR")"
#fi

# Squash .env inside the container: use .pi.env if present, otherwise empty.
# A temp file is needed so the mount target always exists regardless of whether
# .env exists on the host.
ENV_OVERRIDE=$(mktemp)
trap 'rm -f "$ENV_OVERRIDE"' EXIT
if [[ -f "${PWD}/.pi.env" ]]; then
    cp "${PWD}/.pi.env" "$ENV_OVERRIDE"
fi

# --- Bedrock support ---
# When --bedrock is passed, obtain temporary AWS credentials from the
# [bedrock] profile (looked up in ~/.credentials or ~/.aws/credentials)
# via STS and pass them into the container as SigV4 credentials.
BEDROCK_ENV_ARGS=()
BEDROCK_CLI_ARGS=()
USE_BEDROCK=false

PASSTHROUGH_ARGS=()
for arg in "$@"; do
    if [[ "$arg" == "--bedrock" ]]; then
        USE_BEDROCK=true
    else
        PASSTHROUGH_ARGS+=("$arg")
    fi
done

if $USE_BEDROCK; then
    # Locate the [bedrock] profile
    CREDS_FILE=""
    if [[ -f "${HOME}/.credentials" ]]; then
        if grep -q '^\[bedrock\]' "${HOME}/.credentials"; then
            CREDS_FILE="${HOME}/.credentials"
        fi
    fi
    if [[ -z "$CREDS_FILE" ]] && [[ -f "${HOME}/.aws/credentials" ]]; then
        if grep -q '^\[bedrock\]' "${HOME}/.aws/credentials"; then
            CREDS_FILE="${HOME}/.aws/credentials"
        fi
    fi
    if [[ -z "$CREDS_FILE" ]]; then
        echo "Error: No [bedrock] profile found in ~/.credentials or ~/.aws/credentials" >&2
        exit 1
    fi

    if ! command -v aws &>/dev/null; then
        echo "Error: AWS CLI (aws) not found. Install it to use --bedrock." >&2
        exit 1
    fi

    # Resolve region: env var > ~/.aws/config profile > us-east-1
    AWS_REGION="${AWS_REGION:-ap-southeast-2}"
    if [[ -f "${HOME}/.aws/config" ]]; then
        PROFILE_REGION=$(awk '
            /^\[(profile )?bedrock\]/ { in_profile=1; next }
            in_profile && /^\[/ { exit }
            in_profile && /^region[[:space:]]*=/ {
                split($0, a, "=")
                gsub(/^[ \t]+|[ \t]+$/, "", a[2])
                print a[2]
                exit
            }
        ' "${HOME}/.aws/config")
        if [[ -n "$PROFILE_REGION" ]]; then
            AWS_REGION="$PROFILE_REGION"
        fi
    fi

    echo "Obtaining temporary Bedrock credentials via STS (profile: bedrock, region: $AWS_REGION)..." >&2

    if [[ "$CREDS_FILE" == "${HOME}/.credentials" ]]; then
        # Custom file: parse credentials manually and call sts without --profile
        KEY_ID=$(awk '/^\[bedrock\]/ { in_section=1; next } /^\[/ { in_section=0 } in_section && /^aws_access_key_id/ { split($0, a, "="); gsub(/^[ \t]+|[ \t]+$/, "", a[2]); print a[2]; exit }' "$CREDS_FILE")
        SECRET=$(awk '/^\[bedrock\]/ { in_section=1; next } /^\[/ { in_section=0 } in_section && /^aws_secret_access_key/ { split($0, a, "="); gsub(/^[ \t]+|[ \t]+$/, "", a[2]); print a[2]; exit }' "$CREDS_FILE")
        if [[ -z "$KEY_ID" || -z "$SECRET" ]]; then
            echo "Error: Missing aws_access_key_id or aws_secret_access_key in [bedrock] profile in $CREDS_FILE" >&2
            exit 1
        fi
        STS_OUTPUT=$(env AWS_ACCESS_KEY_ID="$KEY_ID" AWS_SECRET_ACCESS_KEY="$SECRET" aws sts get-session-token --region "$AWS_REGION" --output json 2>&1) || {
            echo "Error: Failed to get STS session token for bedrock profile:" >&2
            echo "$STS_OUTPUT" >&2
            exit 1
        }
    else
        # Standard ~/.aws/credentials: let the AWS CLI resolve --profile natively
        STS_OUTPUT=$(aws sts get-session-token --profile bedrock --region "$AWS_REGION" --output json 2>&1) || {
            echo "Error: Failed to get STS session token for bedrock profile:" >&2
            echo "$STS_OUTPUT" >&2
            exit 1
        }
    fi

    # Parse temporary credentials from STS JSON output
    if command -v jq &>/dev/null; then
        AK=$(echo "$STS_OUTPUT" | jq -r '.Credentials.AccessKeyId')
        SK=$(echo "$STS_OUTPUT" | jq -r '.Credentials.SecretAccessKey')
        ST=$(echo "$STS_OUTPUT" | jq -r '.Credentials.SessionToken')
    elif command -v python3 &>/dev/null; then
        AK=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['Credentials']['AccessKeyId'])")
        SK=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['Credentials']['SecretAccessKey'])")
        ST=$(echo "$STS_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['Credentials']['SessionToken'])")
    else
        echo "Error: jq or python3 required to parse AWS STS output" >&2
        exit 1
    fi

    BEDROCK_ENV_ARGS=(
        -e "AWS_ACCESS_KEY_ID=$AK"
        -e "AWS_SECRET_ACCESS_KEY=$SK"
        -e "AWS_SESSION_TOKEN=$ST"
        -e "AWS_REGION=$AWS_REGION"
        -e "AWS_BEDROCK_FORCE_CACHE=1"
    )

    BEDROCK_CLI_ARGS=(--provider amazon-bedrock)
    if [[ -n "${PI_BEDROCK_MODEL:-}" ]]; then
        BEDROCK_CLI_ARGS+=(--model "$PI_BEDROCK_MODEL")
    else
        BEDROCK_CLI_ARGS+=(--model au.anthropic.claude-opus-4-6-v1)
    fi
    echo "Starting pi with Amazon Bedrock (region: $AWS_REGION)..." >&2
fi

docker run -it --rm \
    --user "$(id -u):$(id -g)" \
    -e PI_CODING_AGENT_DIR=/pi-agent \
    "${BEDROCK_ENV_ARGS[@]}" \
    -v "${HOME}/.pi/agent:/pi-agent" \
    -v "${PWD}:/workspace" \
    -v "${ENV_OVERRIDE}:/workspace/.env:ro" \
    -w /workspace \
    --entrypoint node \
    "$IMAGE" \
    /app/packages/coding-agent/dist/cli.js \
    "${BEDROCK_CLI_ARGS[@]}" \
    "${PASSTHROUGH_ARGS[@]}"
