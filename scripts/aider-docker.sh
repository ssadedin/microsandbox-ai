#!/bin/bash

# Default models using AWS Bedrock to access Claude
#MODEL=${MODEL:-bedrock/anthropic.claude-3-5-sonnet-20241022-v2:0}
#WEAK_MODEL=${WEAK_MODEL:-bedrock/anthropic.claude-3-haiku-20240307-v1:0}

#MODEL=${MODEL:-bedrock/au.anthropic.claude-sonnet-4-5-20250929-v1:0}
MODEL=${MODEL:-bedrock/au.anthropic.claude-opus-4-6-v1}
#MODEL=${MODEL:-bedrock/au.anthropic.claude-sonnet-4-6}

MODEL=${MODEL:-bedrock/au.anthropic.claude-opus-4-7} # temperature error
#MODEL=${MODEL:-bedrock/au.anthropic.claude-sonnet-4-6}
WEAK_MODEL=${WEAK_MODEL:-bedrock/au.anthropic.claude-haiku-4-5-20251001-v1:0}

# Because AU opus is not yet in the model catalog, we pretend it is the US version
MODEL_SETTINGS_NAME="bedrock_converse/us.anthropic.claude-opus-4-6-v1" 

export AWS_DEFAULT_REGION=ap-southeast-2

AIDER_DOCKER_BASE=$(dirname $(dirname $(realpath $0)))

if [ -f .env ];
then
    source <(grep '^AIDER_' .env)
fi

INITIAL_FILES=${AIDER_INITIAL_FILES:-"CONVENTIONS.md"}

# ── Load default files list ───────────────────────────────────────────────
DEFAULT_FILES_ARGS=""
if [ -f ".aiderz.default-files" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        # Skip empty lines and comments
        line=$(echo "$line" | sed 's/#.*//' | xargs)
        [ -z "$line" ] && continue
        if [ -f "$line" ]; then
            DEFAULT_FILES_ARGS="$DEFAULT_FILES_ARGS $line"
        else
            echo "Warning: default file not found, skipping: $line" >&2
        fi
    done < ".aiderz.default-files"
    if [ -n "$DEFAULT_FILES_ARGS" ]; then
        echo "Adding default files:$DEFAULT_FILES_ARGS"
    fi
fi

# Parse command line arguments for --with-screenshots
SCREENSHOT_WINDOW=""
ARGS=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --with-screenshots)
            SCREENSHOT_WINDOW="$2"
            shift 2
            ;;
        *)
            ARGS+=("$1")
            shift
            ;;
    esac
done
set -- "${ARGS[@]}"

# Save original AWS credentials so tests running on the host can use them
_ORIG_AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-}"
_ORIG_AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-}"
_ORIG_AWS_SESSION_TOKEN="${AWS_SESSION_TOKEN:-}"
_ORIG_AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-}"

# Needs to be unset or we can end up with a bad mix of a session token with non-session related creds
unset AWS_SESSION_TOKEN

# Function to read AWS credentials from a profile
read_aws_profile() {
    local profile="$1"
    local creds_file="$HOME/.aws/credentials"
    
    if [ ! -f "$creds_file" ]; then
        return 1
    fi 

    # Extract credentials from profile
    AWS_ACCESS_KEY_ID=$(awk -v p="[$profile]" '
        $0==p {f=1; next}
        /^\[/ {f=0}
        f && $1=="aws_access_key_id" {print $3; exit}
    ' "$creds_file")

    AWS_SECRET_ACCESS_KEY=$(awk -v p="[$profile]" '
        $0==p {f=1; next}
        /^\[/ {f=0}
        f && $1=="aws_secret_access_key" {print $3; exit}
    ' "$creds_file")

    # Return success only if both values were found
    [ -n "$AWS_ACCESS_KEY_ID" ] && [ -n "$AWS_SECRET_ACCESS_KEY" ]
}

# First try to read from aiderz profile
if ! read_aws_profile "${AIDERZ_AWS_PROFILE:-aiderz}"; then
    # If profile not found or incomplete, check environment variables
    if [ -z "$AWS_ACCESS_KEY_ID" ] || [ -z "$AWS_SECRET_ACCESS_KEY" ]; then
        echo
        echo "Could not find 'aiderz' profile in ~/.aws/credentials"
        echo "and AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY are not set in environment"
        echo
        echo "Please either:"
        echo "1. Add an 'aiderz' profile to ~/.aws/credentials, or"
        echo "2. Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY environment variables"
        echo
        exit 1
    fi
fi

##########################################
#
# Mints temporary credentials 
mint_temp_creds() {

  local profile="${AIDERZ_AWS_PROFILE:-aiderz}"
  local creds_file="$HOME/.aws/credentials"

  # Extract long-lived keys from ~/.aws/credentials
  local access_key
  access_key=$(awk -v p="[$profile]" '
    $0==p {f=1; next}
    /^\[/ {f=0}
    f && $1=="aws_access_key_id" {print $3; exit}
  ' "$creds_file")

  local secret_key
  secret_key=$(awk -v p="[$profile]" '
    $0==p {f=1; next}
    /^\[/ {f=0}
    f && $1=="aws_secret_access_key" {print $3; exit}
  ' "$creds_file")

  if [[ -z "$access_key" || -z "$secret_key" ]]; then
    echo "Could not find credentials for profile '$profile'" >&2
    return 1
  fi

  # Call STS to get temporary session credentials (default 4 hours)
  local json
  json=$(AWS_ACCESS_KEY_ID="$access_key" AWS_SECRET_ACCESS_KEY="$secret_key" \
    aws sts get-session-token --duration-seconds 28800 --output json)

  AWS_ACCESS_KEY_ID=$(echo "$json" | jq -r .Credentials.AccessKeyId)
  AWS_SECRET_ACCESS_KEY=$(echo "$json" | jq -r .Credentials.SecretAccessKey)
  AWS_SESSION_TOKEN=$(echo "$json" | jq -r .Credentials.SessionToken)

  if [ -z "$AWS_ACCESS_KEY_ID" ];
  then
      echo
      echo "Error: could not obtain a short term AWS key to use for Aider. Please check errors above"
      echo
      exit 1
  fi

# Write AWS credentials to .envaider.aws file
# This will be removed later
cat > .envaider.aws << EOF
AWS_ACCESS_KEY_ID=$AWS_ACCESS_KEY_ID
AWS_SECRET_ACCESS_KEY=$AWS_SECRET_ACCESS_KEY
AWS_DEFAULT_REGION=$AWS_DEFAULT_REGION
AWS_SESSION_TOKEN=$AWS_SESSION_TOKEN
EOF

  echo "Exported temporary AWS credentials for profile '$profile' (expire at $(echo "$json" | jq -r .Credentials.Expiration))"
}

mint_temp_creds

# Restore original AWS credentials in the host shell so that tests
# (which run on the host via test-runner.sh) can access AWS services.
# The temporary credentials are only needed inside the Docker container
# via the .envaider.aws file.
if [ -n "$_ORIG_AWS_ACCESS_KEY_ID" ]; then
    export AWS_ACCESS_KEY_ID="$_ORIG_AWS_ACCESS_KEY_ID"
    export AWS_SECRET_ACCESS_KEY="$_ORIG_AWS_SECRET_ACCESS_KEY"
    export AWS_DEFAULT_REGION="${_ORIG_AWS_DEFAULT_REGION:-$AWS_DEFAULT_REGION}"
    if [ -n "$_ORIG_AWS_SESSION_TOKEN" ]; then
        export AWS_SESSION_TOKEN="$_ORIG_AWS_SESSION_TOKEN"
    else
        unset AWS_SESSION_TOKEN 2>/dev/null || true
    fi
fi

IMAGE=${IMAGE:-ssadedin/aiderz:1.7}

# Detect git root early (needed for submodule .git file resolution)
GIT_ROOT=$(git rev-parse --show-toplevel 2>/dev/null)
CURRENT_DIR=$(pwd)

GIT_MOUNT_ARG=""
resolved_gitdir=""
# Check for .git file (submodule) in current dir or git root
_GIT_FILE=""
if [ -f .git ]; then
    _GIT_FILE=".git"
elif [ -n "$GIT_ROOT" ] && [ -f "$GIT_ROOT/.git" ]; then
    _GIT_FILE="$GIT_ROOT/.git"
fi
if [ -n "$_GIT_FILE" ]; then
    gitdir=$(sed -n 's/gitdir: //p' "$_GIT_FILE")
    if [ -n "$gitdir" ]; then
        # Resolve to absolute canonical path (handles ../ in submodule gitdirs)
        resolved_gitdir=$(cd "$(dirname "$_GIT_FILE")" && realpath "$gitdir")
        GIT_MOUNT_ARG="--volume $resolved_gitdir:$resolved_gitdir"
    fi
fi

# Resolve git identity: prefer local config, fall back to global
GIT_USER_NAME=$(git config user.name 2>/dev/null || echo "")
GIT_USER_EMAIL=$(git config user.email 2>/dev/null || echo "")

if [ -z "$GIT_USER_NAME" ] || [ -z "$GIT_USER_EMAIL" ]; then
    echo "Warning: Could not determine git user.name or user.email" >&2
    echo "  Commits may use a default identity. Set via: git config --global user.name/email" >&2
else
    echo "Git identity: $GIT_USER_NAME <$GIT_USER_EMAIL>"
fi

if [ ! -e .envaider ];
then
    touch .envaider
fi

##########################################
#
# Setup directory sandboxing
# Priority: command line arg > AIDER_BASE_DIRECTORY env var > default (pwd)
SANDBOX_DIR=""
if [ -n "$1" ]; then
    SANDBOX_DIR="$1"
elif [ -n "$AIDER_BASE_DIRECTORY" ]; then
    SANDBOX_DIR="$AIDER_BASE_DIRECTORY"
fi
SUBTREE_ONLY=""

if [ -n "$GIT_ROOT" ] && [ "$GIT_ROOT" != "$CURRENT_DIR" ]; then
    echo "Detected subdirectory: running with --subtree-only"
    SUBTREE_ONLY="--subtree-only"
fi

# Build volume mount arguments
VOLUME_MOUNTS=""
WORKING_DIR=$(pwd)

mkdir -p .aider.tags.cache.v4

if [ -n "$SANDBOX_DIR" ]; then
    # Convert to absolute path if relative
    if [[ "$SANDBOX_DIR" != /* ]]; then
        SANDBOX_DIR="$(pwd)/$SANDBOX_DIR"
    fi
    
    # Verify the directory exists
    if [ ! -d "$SANDBOX_DIR" ]; then
        echo "Error: Sandbox directory '$SANDBOX_DIR' does not exist"
        exit 1
    fi
    
    # Verify sandbox is within the git repository
    if [[ "$SANDBOX_DIR" != $(pwd)/* ]]; then
        echo "Error: Sandbox directory must be within the current git repository: $(pwd)"
        exit 1
    fi
    
    echo "Sandboxing aider to directory: $SANDBOX_DIR"
    
    # Mount .git directory (always needed)
    VOLUME_MOUNTS="--volume $(pwd)/.git:$(pwd)/.git"
    
    # Mount .gitignore if it exists (aider needs to read it)
    if [ -f "$(pwd)/.gitignore" ]; then
        VOLUME_MOUNTS="$VOLUME_MOUNTS --volume $(pwd)/.gitignore:$(pwd)/.gitignore"
    fi
    
    # Mount aider cache and history files (need write access)
    VOLUME_MOUNTS="$VOLUME_MOUNTS --volume $(pwd)/.aider.input.history:$(pwd)/.aider.input.history"
    VOLUME_MOUNTS="$VOLUME_MOUNTS --volume $(pwd)/.aider.chat.history.md:$(pwd)/.aider.chat.history.md"
    VOLUME_MOUNTS="$VOLUME_MOUNTS --volume $(pwd)/.aider.tags.cache.v4:$(pwd)/.aider.tags.cache.v4"
    
    # Mount CONVENTIONS.md if it exists (aider needs write access)
    if [ -f "$(pwd)/CONVENTIONS.md" ]; then
        VOLUME_MOUNTS="$VOLUME_MOUNTS --volume $(pwd)/CONVENTIONS.md:$(pwd)/CONVENTIONS.md"
    fi
    
    # Mount the sandbox directory (read-write)
    VOLUME_MOUNTS="$VOLUME_MOUNTS --volume $SANDBOX_DIR:$SANDBOX_DIR"
    
    # Working directory stays at $(pwd) so .git is visible
    WORKING_DIR=$(pwd)
elif [ -n "$GIT_ROOT" ] && [ "$GIT_ROOT" != "$CURRENT_DIR" ]; then
    # We're in a subdirectory - mount parent git root
    echo "Running in subdirectory - mounting git root: $GIT_ROOT"
    
    # Mount the entire git root (so .git is visible)
    VOLUME_MOUNTS="--volume $GIT_ROOT:$GIT_ROOT"
    
    # Working directory is current subdirectory
    WORKING_DIR=$(pwd)
else
    # Default: mount entire current directory
    VOLUME_MOUNTS="--volume $(pwd):$(pwd)"
    WORKING_DIR=$(pwd)
fi

# Add git mount arg if needed (for worktrees)
if [ -n "$GIT_MOUNT_ARG" ]; then
    VOLUME_MOUNTS="$VOLUME_MOUNTS $GIT_MOUNT_ARG"
fi

# For debugging container
#
if [ ! -z "$AIDERZ_TEST" ];
then
    echo "TEST"

    docker run -it \
        -e AWS_ACCESS_KEY_ID=$AWS_ACCESS_KEY_ID \
        -e AWS_SECRET_ACCESS_KEY=$AWS_SECRET_ACCESS_KEY \
        -e AWS_DEFAULT_REGION=$AWS_DEFAULT_REGION \
        -e COLUMNNS=$COLUMMNS \
        -e ROWS=$ROWS \
        -e TERM=$TERM \
        -v /var/run/docker.sock:/var/run/docker.sock \
        --user $(id -u):$(id -g) --user $(id -u):$(id -g) --group-add 0 \
        $VOLUME_MOUNTS \
        --entrypoint /bin/bash \
        -w $WORKING_DIR \
       aiderz 
else

    # Does not work :-(
    CACHE_PROMPTS="--cache-prompts --no-stream"

    # Start screenshot capture if requested
    screenshot_pid=""
    if [ -n "$SCREENSHOT_WINDOW" ]; then
        echo "Starting screenshot capture for window: $SCREENSHOT_WINDOW"
        
        # Touch the screenshot file to ensure it exists
        touch screenshot.png
        
        # Add screenshot.png to initial files if not already there
        if [[ ! "$INITIAL_FILES" =~ "screenshot.png" ]]; then
            INITIAL_FILES="$INITIAL_FILES screenshot.png"
        fi

        # Start screenshot capture in background
        uv run --with pyobjc-framework-Quartz $AIDER_DOCKER_BASE/scripts/capture_screenshots.py "$SCREENSHOT_WINDOW" > screenshots.log 2>&1 &

        screenshot_pid=$!
        
        echo "Screenshot capture started (PID: $screenshot_pid)"
        echo "Screenshot logs available in: screenshots.log"
    fi

    if [ -f test.sh ];
    then
        echo "Enabling testing support"
        TEST_ARGS='--auto-test'

        test_runner_pid=""

        bash $AIDER_DOCKER_BASE/scripts/test-runner.sh &
        test_runner_pid=$!
        
        # Ensure we clean up the background processes
        if [ -n "$screenshot_pid" ]; then
            trap 'kill $test_runner_pid $screenshot_pid 2>/dev/null' EXIT
        else
            trap 'kill $test_runner_pid 2>/dev/null' EXIT
        fi
    elif [ -n "$screenshot_pid" ]; then
        # Only screenshot capture running
        trap 'kill $screenshot_pid 2>/dev/null' EXIT
    fi

    if [ "$LOCAL_AIDER" == "true" ];
    then
        aider --no-gitignore --no-check-update \
            --weak-model $WEAK_MODEL --model $MODEL --no-auto-lint --edit-format diff \
            --no-attribute-co-authored-by --no-attribute-commit-message-committer --no-attribute-commit-message-author --no-attribute-committer \
            $SUBTREE_ONLY \
            $TEST_ARGS --test-cmd "bash /app/test-trigger.sh" \
            --watch $INITIAL_FILES $DEFAULT_FILES_ARGS

    else
        ## note: on Mac/OSX mapping `/var/run/docker.sock` actually works to map host VM docker socket
        #    -v /var/run/docker.sock:/var/run/docker.sock \
        #  however this gives broad access to Aider to run docker commands, so preferring to avoid this now
        

        # Delete the AWS credentials file after we started Aider
        (sleep 30 ; echo '# Credentials removed' > .envaider.aws) &

        #--verbose \


        # Determine the git dir path for GROUP_ID
        _GIT_DIR_FOR_GID="${resolved_gitdir:-}"
        if [ -z "$_GIT_DIR_FOR_GID" ]; then
            if [ -d .git ]; then
                _GIT_DIR_FOR_GID=".git"
            elif [ -n "$GIT_ROOT" ] && [ -d "$GIT_ROOT/.git" ]; then
                _GIT_DIR_FOR_GID="$GIT_ROOT/.git"
            else
                _GIT_DIR_FOR_GID="$(pwd)"
            fi
        fi
        GROUP_ID=$(ls -ldn "$_GIT_DIR_FOR_GID" | awk '{print $4}')

        set -x
        #--multiline \

        docker run -it --rm \
            -e COLUMNNS=$COLUMMNS \
            -e ROWS=$ROWS \
            -e PROXY_PORTS=${AIDER_PROXY_PORTS:-} \
            -e GIT_AUTHOR_NAME="$GIT_USER_NAME" \
            -e GIT_AUTHOR_EMAIL="$GIT_USER_EMAIL" \
            -e GIT_COMMITTER_NAME="$GIT_USER_NAME" \
            -e GIT_COMMITTER_EMAIL="$GIT_USER_EMAIL" \
            --user $(id -u):$(id -g) --user $(id -u):$(id -g) --group-add 0 --group-add $GROUP_ID \
            $VOLUME_MOUNTS \
            -v $(pwd)/.envaider.aws:$(pwd)/.env \
            -w $WORKING_DIR \
           $IMAGE \
            --no-gitignore --no-check-update \
            --weak-model $WEAK_MODEL --model $MODEL --no-auto-lint --edit-format diff \
            --analytics-disable \
            --no-suggest-shell-commands \
            --no-detect-urls \
            --no-attribute-co-authored-by --no-attribute-commit-message-committer --no-attribute-commit-message-author --no-attribute-committer \
            $SUBTREE_ONLY \
            $TEST_ARGS --test-cmd "bash /app/test-trigger.sh" \
            $INITIAL_FILES $DEFAULT_FILES_ARGS
    fi
fi
