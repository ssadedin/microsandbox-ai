# ----------------------------------------------------------------
# Shared machinery for running a coding agent inside a microsandbox.
#
# Sourced by the per-agent entry scripts (pi-msb.sh, claude-msb.sh).
# Each entry script defines three hooks and then calls
#
#     msb_agent_run AGENT "$@"
#
# Hooks (AGENT is e.g. "pi" or "claude"):
#
#   AGENT_msb_credentials
#       Resolve credentials on the host. Register each one with
#       msb_agent_add_secret (the real value never enters the
#       sandbox) and append any non-secret env to agent_env_args.
#
#   AGENT_msb_install
#       Install / update the agent in the sandbox. May use $name,
#       $guest_user and $guest_home.
#
#   AGENT_msb_args ARGS...
#       Set agent_cmd (the guest command) and agent_args from the
#       user's passthrough ARGS. If $extra_system_prompt is non-empty
#       it must be appended to the agent's system prompt.
#
#   AGENT_msb_mcp_config   (optional; needed for --gitlab-issue)
#       Set mcp_file (the agent's user-level MCP config, relative to
#       the guest home) and mcp_extra (JSON merged into each server
#       entry, "{}" if none).
#
#   AGENT_msb_mounts       (optional)
#       Request read-only mounts of host config directories (skills,
#       extensions, ...) with msb_agent_add_ro_mount. Returns 1 on a
#       bad request.
#
# Hooks communicate with the core via these (dynamically scoped)
# variables of msb_agent_run: secret_args, secret_specs,
# agent_env_args, agent_cmd, agent_args, extra_system_prompt,
# name, dir, guest_dir, guest_workdir, guest_user, guest_home, mcp_file,
# mcp_extra.
#
# Entry scripts may set sandbox_prefix before calling msb_agent_run.
# Sandboxes are named "<sandbox_prefix><project>", so agents with
# different prefixes get separate sandboxes (and separate secrets).
# ----------------------------------------------------------------

# Directory containing this library (used to locate capture_screenshots.py).
_MSB_AGENT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# Always appended to the agent's system prompt. Read with read -d ''
# rather than $(cat <<EOF): bash 3.2 (macOS /bin/bash) scans a heredoc
# inside $(...) for quotes and parens, so an apostrophe breaks parsing.
IFS= read -r -d '' _MSB_AGENT_ENV_PROMPT <<'EOF_PROMPT' || true
You are running inside a microsandbox VM (Debian, passwordless sudo). The project is mounted at /workspace. API credentials are placeholders that are replaced with real values by a proxy on the host; they are not usable secrets.

You have full administrator rights here: sudo needs no password, and the VM is disposable, so nothing you install can affect the user's machine. If building, running or testing needs a tool, runtime, database or library that is missing, install it instead of working around it (do not mock or stub it out, skip tests, or rewrite code to avoid a dependency). Use `sudo apt-get update && sudo apt-get install -y <package>` for system packages and toolchains (the Debian mirrors are reachable), and the normal package managers for language dependencies (npm, pnpm, yarn, pip, uv, cargo, go, Maven, Gradle, gem, composer, NuGet and similar), whose upstream registries are reachable too. JDK and toolchain managers (SDKMAN, Adoptium, rustup) and Playwright browser downloads work as well. Installs persist in this sandbox across sessions of this project, but a new sandbox starts without them: when you install something a fresh sandbox would also need, suggest adding it to .msb-agent/setup.sh in the project (a bash script run as your user, with sudo, in every new sandbox and again whenever it changes; it should be safe to rerun). It may be read-only here; if so, give the user the lines to add. Also mention anything the project's own setup docs should cover. If something you need is blocked, see the note on network access.

Outbound HTTPS is intercepted by that proxy (TLS interception), so servers present certificates signed by the microsandbox CA at /.msb/tls/ca.pem. It is already in the system bundle /etc/ssl/certs/ca-certificates.crt, and SSL_CERT_FILE, REQUESTS_CA_BUNDLE, CURL_CA_BUNDLE and NODE_EXTRA_CA_CERTS point at it, so curl, git, Python, Node and Go work as usual. If a tool fails with a certificate error (PKIX path building failed, unable to get local issuer certificate, self-signed certificate in chain), make that tool trust the CA rather than giving up:
- Java (Gradle, Maven, sbt, etc.): run `msb-trust-java`, which adds the CA to every JDK it finds. It runs automatically after apt installs; run it yourself after installing a JDK any other way (SDKMAN, tarballs, Gradle toolchains), then stop any running Gradle daemons (`./gradlew --stop`) and retry.
- Other tools with their own CA list: point them at /etc/ssl/certs/ca-certificates.crt (e.g. `pip config set global.cert`, `npm config set cafile`, `DENO_CERT`, `GIT_SSL_CAINFO`, `AWS_CA_BUNDLE`) or add /.msb/tls/ca.pem to their trust store.
Never disable certificate verification. If you still cannot get a tool to connect, stop and report the exact error and command instead of skipping the step.

Known quirk: an allowed host can briefly refuse connections ("Connection refused" mid-download, e.g. during apt-get install) because the sandbox's allowlist expires short DNS TTLs strictly. Rerun the same command once; it is not blocked HTTP, a bad mirror or a proxy problem, so don't change sources or settings for it.

Docker: run `msb-docker` to install (if needed) and start it. There is no init system and the root filesystem is an overlay Docker cannot store images on, so do not install or start Docker any other way; the helper puts its storage on a loop-mounted disk image. Rerun it after a sandbox restart. Containers do not trust the proxy CA: for `docker run`, mount /etc/ssl/certs/ca-certificates.crt read-only at the same path and set SSL_CERT_FILE and CURL_CA_BUNDLE to it (images may set their own bundle path); for `docker build`, pass it with `--secret id=ca,src=/etc/ssl/certs/ca-certificates.crt` and use `RUN --mount=type=secret,id=ca` with those variables pointed at /run/secrets/ca. Do not mount it over the image's own bundle path during a build, as installing ca-certificates then fails.
EOF_PROMPT
_MSB_AGENT_ENV_PROMPT="${_MSB_AGENT_ENV_PROMPT%$'\n'}"

# Hosts the sandbox may reach when MSB_AGENT_NET=allowlist (the
# default). Each secret's host is added automatically, agents add their
# own with msb_agent_allow_host, and MSB_AGENT_NET_ALLOW adds more.
#
# msb can't change the policy of an existing sandbox, so this errs on
# the side of covering routine package, toolchain and image downloads.
# "*.example.com" matches example.com and all of its subdomains; it is
# preferred so new download/CDN subdomains keep working.
#
# Deliberately excluded: general-purpose storage and file hosts (S3,
# storage.googleapis.com, pastebins, ...), which accept anonymous
# uploads to attacker-controlled buckets. Everything below only serves
# downloads to a sandbox without credentials.
_MSB_AGENT_NET_ALLOW_DEFAULT=(
    # OS packages (Debian for the sandbox itself; Ubuntu and Alpine for
    # common container base images). Ubuntu's mirrors are named, not
    # "*.ubuntu.com", which also covers logins and forums.
    "*.debian.org"
    archive.ubuntu.com security.ubuntu.com ports.ubuntu.com
    dl-cdn.alpinelinux.org

    # Git hosting. The sandbox has no credentials for these, so they
    # are effectively read-only (clone, fetch, API reads, downloads).
    "*.github.com" "*.githubusercontent.com" "*.github.io"
    "*.gitlab.com" bitbucket.org

    # Container registries (for docker/podman inside the sandbox; msb
    # pulls the sandbox image itself on the host).
    "*.docker.io" "*.docker.com"            # Docker Hub (incl. its blob CDN), download.docker.com
    ghcr.io                                 # GitHub (blobs: *.githubusercontent.com)
    "*.quay.io"                             # Quay (blobs: cdn*.quay.io)
    "*.mcr.microsoft.com"                   # Microsoft (blobs: *.data.mcr.microsoft.com)
    public.ecr.aws                          # AWS public gallery
    gcr.io "*.gcr.io" "*.pkg.dev"           # Google / Artifact Registry
    "*.k8s.io"                              # registry.k8s.io, dl.k8s.io

    # Node / JavaScript
    nodejs.org "*.npmjs.org" "*.npmjs.com" "*.yarnpkg.com"
    get.pnpm.io bun.sh "*.jsr.io" deno.land dl.deno.land

    # Python
    pypi.org "*.python.org" "*.pythonhosted.org" bootstrap.pypa.io "*.astral.sh"    # uv: installer, releases.astral.sh
    "*.anaconda.org" "*.anaconda.com"

    # Java / JVM
    "*.gradle.org"                          # services, downloads, plugins, plugins-artifacts
    "*.maven.org" "*.apache.org"            # repo1.maven.org, repo.maven.apache.org, archive/downloads
    maven.google.com dl.google.com          # Android / Google Maven, Go downloads
    "*.adoptium.net" api.foojay.io          # Temurin JDKs, Gradle toolchain resolution
    cdn.azul.com corretto.aws "*.sdkman.io"
    repo.scala-sbt.org

    # Go
    go.dev "*.golang.org"                   # proxy / sum / index

    # Rust
    "*.rust-lang.org" "*.rustup.rs" "*.crates.io"

    # Ruby, PHP, .NET
    "*.rubygems.org"
    getcomposer.org "*.packagist.org"
    "*.nuget.org" dot.net builds.dotnet.microsoft.com

    # Other routine tooling
    cdn.playwright.dev playwright.download.prss.microsoft.com
    releases.hashicorp.com registry.terraform.io get.helm.sh
)

# ----------------------------------------------------------------
# Allow the sandbox to reach HOST... (see _MSB_AGENT_NET_ALLOW_DEFAULT).
# ----------------------------------------------------------------
msb_agent_allow_host() {
    net_allow+=( "$@" )
}

_MSB_AGENT_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/msb-agent"

# ----------------------------------------------------------------
# Print the hosts listed in FILE (or, with -s, in the string STRING),
# one per line, sorted and de-duplicated. Entries are separated by
# whitespace or commas; "#" starts a comment. Each entry must be a
# hostname or "*.suffix" with at least two labels, so a file can't
# inject other msb rule syntax (groups such as "any", IPs, ports).
# Invalid entries are reported on stderr and skipped.
# ----------------------------------------------------------------
_msb_agent_parse_hosts() {
    local source text entry
    local re='^(\*\.)?[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'

    if [[ "$1" == -s ]]; then
        text="$2"
        source="MSB_AGENT_NET_ALLOW"
    else
        [[ -r "$1" ]] || return 0
        text="$(< "$1")"
        source="$1"
    fi

    printf '%s\n' "$text" \
    | sed 's/#.*//' \
    | tr ', \t' '\n\n\n' \
    | sed '/^$/d' \
    | while IFS= read -r entry; do
        # The last label must not be numeric: no IP addresses.
        if [[ "$entry" =~ $re && ! "${entry##*.}" =~ ^[0-9]+$ ]]; then
            printf '%s\n' "$entry" | tr 'A-Z' 'a-z'
        else
            echo "warning: ignoring invalid host '$entry' in $source" >&2
        fi
    done \
    | sort -u
}

_msb_agent_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | cut -d' ' -f1
    else
        shasum -a 256 | cut -d' ' -f1
    fi
}

# ----------------------------------------------------------------
# Print the hosts from the repo's .msb-agent/allowed-hosts if the user
# has approved them. The file is committed and can be changed by
# anyone who can change the repo (including the agent, via git), so
# its host list is approved on the host, direnv-style: approvals are
# stored by content hash, and any change asks again. Without a
# terminal, unapproved hosts are left out.
# ----------------------------------------------------------------
_msb_agent_repo_hosts() {
    local file="$1/.msb-agent/allowed-hosts"
    local hosts hash approved answer

    hosts="$(_msb_agent_parse_hosts "$file")"
    [[ -n "$hosts" ]] || return 0

    hash="$(printf '%s\n' "$hosts" | _msb_agent_sha256)"
    approved="$_MSB_AGENT_CONFIG_DIR/approved-hosts/$hash"

    if [[ -f "$approved" ]]; then
        printf '%s\n' "$hosts"
        return 0
    fi

    {
        echo "This repository's .msb-agent/allowed-hosts asks for network access to:"
        printf '%s\n' "$hosts" | sed 's/^/    /'
    } >&2

    if [[ ! -t 0 ]]; then
        echo "Not approved (no terminal to ask); using the default allowlist only." >&2
        return 0
    fi

    read -r -p "Allow the sandbox to reach these hosts? [y/N] " answer || answer=""

    if [[ ! "$answer" =~ ^[Yy] ]]; then
        echo "Not approved; using the default allowlist only." >&2
        return 0
    fi

    mkdir -p "$(dirname "$approved")" \
    && { echo "# approved for $1 on $(date)"; printf '%s\n' "$hosts"; } > "$approved" \
    || echo "warning: could not record approval in $approved" >&2

    printf '%s\n' "$hosts"
}

# ----------------------------------------------------------------
# Print label KEY of sandbox NAME, or DEFAULT if it has none (it was
# created before the label existed). Prints nothing if it can't be
# determined (no jq, unknown format).
#
# Usage: _msb_agent_label NAME KEY DEFAULT
# ----------------------------------------------------------------
_msb_agent_label() {
    command -v jq >/dev/null 2>&1 || return 0

    msb inspect "$1" --format json 2>/dev/null \
    | jq -r --arg key "$2" --arg default "$3" '
        ( [.. | objects | select(has($key)) | .[$key]]
          + [.. | strings | select(startswith($key + "="))
                | ltrimstr($key + "=")] )[0]
        // $default' 2>/dev/null
}

# ----------------------------------------------------------------
# .env files created by seeding (see msb_agent_run) are recorded by
# inode in a host-only state directory the sandbox can't reach, so a
# later sandbox for the same checkout can tell the agent's own .env
# from a real one. Anything else, including a .env the agent replaced
# rather than edited, counts as real (fail closed).
# ----------------------------------------------------------------
_msb_agent_env_marker() {
    printf '%s/seeded-env/%s' \
        "${XDG_STATE_HOME:-$HOME/.local/state}/msb-agent" \
        "$(printf '%s' "$1" | _msb_agent_sha256)"
}

_msb_agent_inode() {
    ls -di "$1" 2>/dev/null | awk '{print $1}'
}

# True if DIR/.env exists and was not created by seeding.
_msb_agent_has_real_env() {
    local env="$1/.env" marker

    [[ -e "$env" || -L "$env" ]] || return 1
    [[ -L "$env" ]] && return 0

    marker="$(_msb_agent_env_marker "$1")"
    [[ -f "$marker" && "$(< "$marker")" == "$(_msb_agent_inode "$env")" ]] && return 1

    return 0
}

# Create DIR/.env from the first existing SEED file and record it.
# Usage: _msb_agent_seed_env DIR SEED...
_msb_agent_seed_env() {
    local dir="$1" seed marker
    shift

    [[ -e "$dir/.env" || -L "$dir/.env" ]] && return 0

    for seed in "$@"; do
        [[ -f "$seed" ]] || continue

        ( umask 077 && cp "$seed" "$dir/.env" ) || return 1

        marker="$(_msb_agent_env_marker "$dir")"
        mkdir -p "$(dirname "$marker")" \
        && _msb_agent_inode "$dir/.env" > "$marker" \
        || return 1

        echo "Created .env from $seed"
        return 0
    done
}

# ----------------------------------------------------------------
# Register a host env var as an msb secret for HOST.
#
# The variable must be exported on the host. The guest only ever sees
# a placeholder, which msb substitutes on requests to HOST.
#
# Usage: msb_agent_add_secret VAR HOST[,HOST...] [OPTS]
#   OPTS: msb secret options, e.g. "body". Defaults to
#         "passthrough=HOST" for each host, which works around an msb
#         0.7.3 bug where any '%' in a request body drops the connection
#         when a header secret is substituted (microsandbox#1664).
#         Headers are still substituted and the body is passed through
#         unchanged, so the real secret can never be echoed back into
#         the sandbox. Pass "" for msb's default once a fixed msb is
#         released.
# ----------------------------------------------------------------
msb_agent_add_secret() {
    local var="$1" hosts="$2" opts cli_opts host
    local -a host_list

    IFS=, read -r -a host_list <<< "$hosts"

    if (( $# >= 3 )); then
        # Explicit options are used as given.
        opts="$3"
        cli_opts="$3"
    else
        # secret_specs holds one passthrough=HOST per host (compared with
        # what msb reports); msb itself wants passthrough=[H1,H2] for
        # several hosts.
        opts=""
        for host in "${host_list[@]}"; do
            opts+="${opts:+,}passthrough=$host"
        done

        if (( ${#host_list[@]} == 1 )); then
            cli_opts="passthrough=${host_list[0]}"
        else
            cli_opts="passthrough=[$hosts]"
        fi
    fi

    secret_args+=( --secret "${var}${cli_opts:+:$cli_opts}@${hosts}" )
    secret_specs+=( "$var|$opts" )
    net_allow+=( "${host_list[@]}" )
}

# ----------------------------------------------------------------
# Mint a short-term Amazon Bedrock API key on the host and register it
# as a secret, plus the non-secret settings that go with it. Shared by
# the agents that can use Bedrock.
#
# The caller must declare `local AWS_BEARER_TOKEN_BEDROCK=""` first, so
# the exported value stays out of the caller's caller (as with other
# secrets). Returns 1 (with the reason on stderr) if no key was minted.
#
# Usage: msb_agent_bedrock PROFILE REGION EXPIRY_SECONDS [control-plane]
#   control-plane  also accept the key on bedrock.<region>, which some
#                  agents use for model checks and token counting
# ----------------------------------------------------------------
msb_agent_bedrock() {
    local profile="$1" region="$2" expiry="$3" hosts credential

    credential="$(_msb_agent_bedrock_token "$profile" "$region" "$expiry")"
    [[ -n "$credential" ]] || return 1

    AWS_BEARER_TOKEN_BEDROCK="$credential"
    export AWS_BEARER_TOKEN_BEDROCK

    hosts="bedrock-runtime.${region}.amazonaws.com"
    [[ "${4:-}" == control-plane ]] && hosts+=",bedrock.${region}.amazonaws.com"
    msb_agent_add_secret AWS_BEARER_TOKEN_BEDROCK "$hosts"

    # Non-secret config only. The key is region-bound, so the guest's
    # region must match the signing region.
    agent_env_args+=(
        --env "AWS_REGION=$region"
        --env "AWS_DEFAULT_REGION=$region"
    )

    echo "Bedrock: short-term token minted from profile '$profile' ($region, ${expiry}s)"
}

# Run uv with the OS certificate store trusted, so package downloads
# work behind TLS-intercepting corporate proxies whose CA is only in the
# system keychain. UV_SYSTEM_CERTS is the current name; older uv only
# knows UV_NATIVE_TLS and rejects the --system-certs flag.
_msb_agent_uv() {
    UV_SYSTEM_CERTS="${UV_SYSTEM_CERTS:-1}" \
    UV_NATIVE_TLS="${UV_NATIVE_TLS:-1}" \
        uv "$@"
}

# ----------------------------------------------------------------
# Print a short-term Amazon Bedrock API key (bearer token) signed with
# credentials from the given AWS profile. Prints nothing on failure
# (e.g. profile missing), so Bedrock is simply not enabled.
#
# Equivalent to AWS's aws-bedrock-token-generator: a SigV4 presigned
# CallWithBearerToken URL, base64 encoded, prefixed "bedrock-api-key-".
# Lifetime is min(expiry, remaining lifetime of the signing creds).
#
# Usage: _msb_agent_bedrock_token PROFILE REGION EXPIRY_SECONDS
# ----------------------------------------------------------------
_msb_agent_bedrock_token() {
    local profile="$1" region="$2" expiry="$3"

    command -v uv >/dev/null 2>&1 || {
        echo "Bedrock: skipped: uv not found on the host (it signs the token); install it from https://docs.astral.sh/uv/" >&2
        return 0
    }

    # Run in a clean-ish env: ignore ambient AWS credentials so only the
    # dedicated profile is ever used.
    (
        unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN \
            AWS_BEARER_TOKEN_BEDROCK
        AWS_PROFILE="$profile" \
            _msb_agent_uv run --quiet --no-project --with botocore python3 - \
                "$profile" "$region" "$expiry"
    ) <<'PY'
import base64, sys
from botocore.session import Session
from botocore.exceptions import ProfileNotFound, BotoCoreError
from botocore.auth import SigV4QueryAuth
from botocore.awsrequest import AWSRequest

profile, region, expiry = sys.argv[1], sys.argv[2], int(sys.argv[3])

try:
    creds = Session(profile=profile).get_credentials()
except ProfileNotFound:
    found = ", ".join(sorted(Session().available_profiles)) or "none"
    print(f"Bedrock: skipped: AWS profile '{profile}' not found (profiles in ~/.aws: {found}).\n"
          f"         Use a dedicated profile named '{profile}', or choose another with PI_MSB_AWS_PROFILE=<name>\n"
          f"         (pi-msb) or CLAUDE_MSB_AWS_PROFILE=<name> (claude-msb).",
          file=sys.stderr)
    sys.exit(0)
except BotoCoreError as e:
    print(f"Bedrock: skipped ({e})", file=sys.stderr)
    sys.exit(0)

if creds is None:
    print(f"Bedrock: skipped (no credentials for profile '{profile}')", file=sys.stderr)
    sys.exit(0)

try:
    creds = creds.get_frozen_credentials()
except BotoCoreError as e:   # e.g. expired SSO session
    print(f"Bedrock: skipped ({e})", file=sys.stderr)
    sys.exit(0)

req = AWSRequest(
    method="POST",
    url="https://bedrock.amazonaws.com/",
    headers={"host": "bedrock.amazonaws.com"},
    params={"Action": "CallWithBearerToken"},
)
SigV4QueryAuth(creds, "bedrock", region, expires=expiry).add_auth(req)

url = req.url.replace("https://", "", 1) + "&Version=1"
print("bedrock-api-key-" + base64.b64encode(url.encode()).decode())
PY
}

# ----------------------------------------------------------------
# Prepare .env for a sandbox about to be created, per env_mode (see
# msb_agent_run): seed a writable .env, or make sure .env.agent exists
# and set env_mount_spec to mount it read-only over the real one.
# ----------------------------------------------------------------
_msb_agent_prepare_env() {
    env_mount_spec=""

    if [[ "$env_mode" == writable ]]; then
        _msb_agent_seed_env "$dir" "${env_seeds[@]}"
        return
    fi

    if [[ ! -e "$dir/.env.agent" ]]; then
        touch "$dir/.env.agent" || return 1
        echo "Created empty .env.agent"
    fi

    env_mount_spec="$dir/.env.agent:$guest_dir/.env:ro,uid=$host_uid,gid=$host_gid,host-perms=private"
}

# ----------------------------------------------------------------
# Succeed unless PATH's filesystem reports that it doesn't support
# user xattrs (common on network drives). This mirrors msb's own probe
# for stat-virt=strict mounts: writable mounts (MODE rw) need xattr
# writes, read-only ones (MODE ro) only reads. Other errors, or no way
# to probe, count as supported so msb reports them itself.
#
# Usage: _msb_agent_xattr_supported PATH MODE
# ----------------------------------------------------------------
_msb_agent_xattr_supported() {
    local path="$1" mode="$2" err

    if [[ "$(uname -s)" == Darwin ]]; then
        if [[ "$mode" == ro ]]; then
            err="$(xattr -p user.msb._probe "$path" 2>&1 >/dev/null)"
        else
            err="$(xattr -w user.msb._probe 1 "$path" 2>&1 >/dev/null)" \
                && xattr -d user.msb._probe "$path" 2>/dev/null
        fi
        [[ "$err" != *"not supported"* ]]
        return
    fi

    command -v python3 >/dev/null 2>&1 || return 0

    python3 -I - "$path" "$mode" <<'EOF'
import errno, os, sys
path, mode = sys.argv[1:]
key = "user.msb._probe"
try:
    if mode == "ro":
        os.getxattr(path, key)
    else:
        os.setxattr(path, key, b"\1")
        os.removexattr(path, key)
except OSError as e:
    sys.exit(1 if e.errno in (errno.ENOTSUP, errno.EOPNOTSUPP) else 0)
EOF
}

# ----------------------------------------------------------------
# Add stat-virt=relaxed to every --mount-dir/--mount-file in the
# caller's create_mounts whose source lacks the xattr support msb's
# default (strict) stat virtualization needs, and warn about them.
# Relaxed mounts work, but guest chown/chmod there may fail or not stick.
# ----------------------------------------------------------------
_msb_agent_relax_mounts() {
    local i spec src opts mode
    local -a relaxed=()

    for (( i = 1; i < ${#create_mounts[@]}; i += 2 )); do
        case "${create_mounts[i-1]}" in
            --mount-dir|--mount-file) ;;
            *) continue ;;
        esac
        spec="${create_mounts[i]}"
        src="${spec%%:*}"
        opts="${spec#*:*:}"
        [[ "$opts" == "$spec" ]] && opts=""
        [[ ",$opts," == *,stat-virt=* ]] && continue

        mode=rw
        [[ ",$opts," == *,ro,* ]] && mode=ro

        _msb_agent_xattr_supported "$src" "$mode" && continue

        if [[ -n "$opts" ]]; then
            create_mounts[i]="$spec,stat-virt=relaxed"
        else
            create_mounts[i]="$spec:stat-virt=relaxed"
        fi
        relaxed+=( "$src" )
    done

    if (( ${#relaxed[@]} > 0 )); then
        {
            echo "warning: these mounts are on filesystems without extended attribute"
            echo "         (xattr) support, e.g. network drives, so they use relaxed stat"
            echo "         virtualization: changing file ownership or permissions inside"
            echo "         the sandbox may fail or not stick:"
            printf '           %s\n' "${relaxed[@]}"
        } >&2
    fi
}

# ----------------------------------------------------------------
# Warn about symlinks under DIR that point outside it or are broken:
# msb blocks symlinks that leave a mounted directory, so they would not
# work in the sandbox.
# ----------------------------------------------------------------
_msb_agent_warn_escaping_symlinks() {
    local real="$1" shown="$2" link target n=0
    local -a bad=()

    command -v perl >/dev/null 2>&1 || return 0

    while IFS= read -r -d '' link; do
        target="$(perl -MCwd=abs_path -e 'print abs_path($ARGV[0])' "$link" 2>/dev/null)"
        case "$target" in
            "$real"/*) ;;
            *) bad+=( "${link#"$real"/}" ) ;;
        esac
        (( ++n >= 500 )) && break
    done < <(find "$real" -type l -print0 2>/dev/null)

    if (( ${#bad[@]} > 0 )); then
        {
            echo "warning: ${#bad[@]} symlink(s) under $shown point outside it or are broken,"
            echo "         so they will not work in the sandbox (msb blocks them):"
            printf '           %s\n' "${bad[@]:0:5}"
            (( ${#bad[@]} > 5 )) && echo "           ..."
        } >&2
    fi
}

# ----------------------------------------------------------------
# Request a read-only mount of the host directory SRC, appearing in the
# guest as ~/REL (a link to the mount at /opt/msb-mounts/NAME, since the
# guest home is not known until after the sandbox exists). msb enforces
# read-only on the host side, so even root in the guest cannot write
# through it. Returns 1 (with a warning) if SRC is not a directory.
#
# Usage: msb_agent_add_ro_mount SRC REL NAME
# ----------------------------------------------------------------
msb_agent_add_ro_mount() {
    local src="$1" rel="$2" name="$3" real

    if [[ ! -d "$src" ]]; then
        echo "warning: $src is not a directory; not mounting it" >&2
        return 1
    fi

    real="$(cd "$src" && pwd -P)" || return 1
    _msb_agent_warn_escaping_symlinks "$real" "$src"
    agent_mounts+=( "$real|$rel|$name" )
}

# ----------------------------------------------------------------
# Link each requested mount into the guest user's home. Run after the
# guest user exists (uses guest_user, guest_home and name).
# ----------------------------------------------------------------
_msb_agent_link_mounts() {
    local spec rest rel mount_name

    for spec in ${agent_mounts[@]+"${agent_mounts[@]}"}; do
        rest="${spec#*|}"
        rel="${rest%%|*}"
        mount_name="${rest#*|}"

        msb exec -q --user "$guest_user" --env "HOME=$guest_home" "$name" -- \
            bash -c '
                link="$HOME/$1"
                mkdir -p "$(dirname "$link")"

                if [ -L "$link" ] || [ ! -e "$link" ]; then
                    ln -sfn "$2" "$link"
                else
                    echo "warning: ~/$1 exists in the sandbox and is not a link;" >&2
                    echo "         remove it to use the read-only mount" >&2
                fi
            ' \
            msb-agent-link "$rel" "/opt/msb-mounts/$mount_name" \
        || return 1
    done
}

# ----------------------------------------------------------------
# Extra host directories mounted into the sandbox: data to read, or
# other repositories to work on. Each entry is SRC[:TARGET][:ro|rw]:
# TARGET defaults to /workspace/<basename of SRC> and the mode to ro.
# A relative SRC is relative to the project's main checkout.
#
# Entries come from MSB_AGENT_MOUNTS (whitespace separated) and from the
# project's section of the host-only file below, which the sandbox can
# neither see nor change:
#
#   [/path/to/main/checkout]
#   ~/data/reference
#   ../shared-lib:rw
#   ../other:/workspace/vendor/other:rw
# ----------------------------------------------------------------

_MSB_AGENT_MOUNTS_FILE="$_MSB_AGENT_CONFIG_DIR/mounts"

# Print PATH with a leading ~ expanded and, if relative, made absolute
# against BASE.
_msb_agent_expand_path() {
    local path="$1" base="$2"

    case "$path" in
        "~") path="$HOME" ;;
        "~/"*) path="$HOME/${path#"~/"}" ;;
    esac
    [[ "$path" == /* ]] || path="$base/$path"

    printf '%s' "$path"
}

# True if absolute path A is B or lies below it.
_msb_agent_path_within() {
    [[ "$1" == "$2" || "$1" == "${2%/}"/* ]]
}

# Print the entries in FILE's section for project KEY, one per line.
# Lines are trimmed; empty lines and lines starting with # are skipped.
_msb_agent_mount_file_entries() {
    local file="$1" key="$2" line header in_section=0

    [[ -r "$file" ]] || return 0

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" || "$line" == "#"* ]] && continue

        if [[ "$line" == "["*"]" ]]; then
            header="$(_msb_agent_expand_path "${line:1:${#line}-2}" "$HOME")"
            [[ -d "$header" ]] && header="$(cd "$header" && pwd -P)"
            in_section=0
            [[ "${header%/}" == "$key" ]] && in_section=1
        elif (( in_section )); then
            printf '%s\n' "$line"
        fi
    done < "$file"
}

# ----------------------------------------------------------------
# Sub-paths: a section in the mounts or groups file for a directory
# inside a checkout, rather than the checkout itself, makes that
# directory a sub-path. Launched in it (or below it), the agent gets a
# sandbox of its own, and that section's relative sources and default
# mount targets are relative to the sub-path. The sections of the
# checkout and of any sub-paths above it apply as well, each relative to
# its own directory. It frames the agent's work, it is not a boundary:
# the whole checkout is still mounted.
# ----------------------------------------------------------------

# Print the sub-paths of checkout KEY (relative, no trailing /) that
# the mounts or groups file has a section for, one per line.
_msb_agent_subpaths() {
    local key="$1" file line header

    for file in "$_MSB_AGENT_MOUNTS_FILE" "$_MSB_AGENT_GROUPS_FILE"; do
        [[ -r "$file" ]] || continue
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ "$line" == "["*"]" ]] || continue
            header="$(_msb_agent_expand_path "${line:1:${#line}-2}" "$HOME")"
            [[ -d "$header" ]] && header="$(cd "$header" && pwd -P)"
            header="${header%/}"
            [[ "$header" == "$key"/* ]] && printf '%s\n' "${header#"$key"/}"
        done < "$file"
    done | sort -u
}

# Print the deepest sub-path of checkout KEY that contains PREFIX (a
# path relative to the checkout), if any.
_msb_agent_find_subpath() {
    local key="$1" prefix="${2%/}" sub best=""

    [[ -n "$prefix" ]] || return 0
    while IFS= read -r sub; do
        if [[ "$prefix" == "$sub" || "$prefix" == "$sub"/* ]] && (( ${#sub} > ${#best} )); then
            best="$sub"
        fi
    done < <(_msb_agent_subpaths "$key")
    printf '%s' "$best"
}

# Print the sections that apply to sub-path SUB of checkout KEY, as
# "RELATIVE-DIR|KEY-OF-SECTION" lines from the checkout down: "|KEY",
# then one for each directory down to SUB.
_msb_agent_sections() {
    local key="$1" sub="$2" rel="" part
    local -a parts=()

    printf '|%s\n' "$key"
    [[ -n "$sub" ]] || return 0
    IFS=/ read -r -a parts <<< "$sub"
    for part in "${parts[@]}"; do
        rel="${rel:+$rel/}$part"
        printf '%s|%s/%s\n' "$rel" "$key" "$rel"
    done
}

# The sandbox name for sub-path SUB of the sandbox NAME. msb allows
# [A-Za-z0-9._-], at most 128 bytes.
_msb_agent_subpath_sandbox() {
    local name="$1" sub="$2" out

    sub="${sub//\//-}"
    sub="$(printf '%s' "$sub" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"
    out="$name--$sub"
    if (( ${#out} > 128 )); then
        out="${out:0:116}-$(printf '%s' "$2" | cksum | cut -d' ' -f1)"
        out="${out:0:128}"
    fi
    printf '%s' "$out"
}

# Parse one entry (from ORIGIN, for messages) and append
# "SRC|TARGET|MODE|DEFAULTED" to extra_mounts. A relative SRC is
# relative to BASE, and the default target is TARGET_DIR/<name of SRC>.
# Returns 1 on a bad entry.
# Usage: _msb_agent_add_extra_mount ENTRY BASE ORIGIN TARGET_DIR
_msb_agent_add_extra_mount() {
    local entry="$1" base="$2" origin="$3" target_dir="$4"
    local src target="" mode="" field real protected
    local -a fields

    IFS=: read -r -a fields <<< "$entry"
    src="${fields[0]:-}"

    if [[ -z "$src" ]] || (( ${#fields[@]} > 3 )); then
        echo "error: $origin: '$entry' is not SRC[:TARGET][:ro|rw]" >&2
        return 1
    fi

    for field in "${fields[@]:1}"; do
        if [[ "$field" == /* && -z "$target" ]]; then
            target="$field"
        elif [[ ( "$field" == ro || "$field" == rw ) && -z "$mode" ]]; then
            mode="$field"
        elif [[ -n "$field" ]]; then
            echo "error: $origin: '$entry': '$field' is not an absolute target or ro/rw" >&2
            return 1
        fi
    done

    src="$(_msb_agent_expand_path "$src" "$base")"
    if [[ ! -d "$src" ]]; then
        echo "error: $origin: $src is not a directory" >&2
        return 1
    fi
    real="$(cd "$src" && pwd -P)" || return 1

    # Never expose the home directory as a whole, credentials, or the
    # launcher's own config and state (which includes this mount list).
    if _msb_agent_path_within "$HOME" "$real"; then
        echo "error: $origin: $src contains your home directory; mount something narrower" >&2
        return 1
    fi
    for protected in .ssh .gnupg .aws .azure .kube .docker .netrc .config \
                     .local/state .claude .claude.json .pi Library/Keychains; do
        protected="$HOME/$protected"
        if _msb_agent_path_within "$real" "$protected" || \
           _msb_agent_path_within "$protected" "$real"; then
            echo "error: $origin: $src is or overlaps $protected, which may hold credentials" >&2
            return 1
        fi
    done
    for protected in "$_MSB_AGENT_CONFIG_DIR" \
                     "${XDG_STATE_HOME:-$HOME/.local/state}/msb-agent"; do
        if _msb_agent_path_within "$real" "$protected" || \
           _msb_agent_path_within "$protected" "$real"; then
            echo "error: $origin: $src is or overlaps the launcher's own $protected" >&2
            return 1
        fi
    done

    # Already mounted, with the real .env hidden; mounting a parent would
    # show it again.
    if _msb_agent_path_within "$dir" "$real"; then
        echo "error: $origin: $src contains the project, which is already mounted" >&2
        return 1
    fi

    if [[ -n "$target" ]]; then
        extra_mounts+=( "$real|$target|${mode:-ro}|0" )
    else
        extra_mounts+=( "$real|$target_dir/$(basename "$real")|${mode:-ro}|1" )
    fi
}

# ----------------------------------------------------------------
# Collect and check the extra mounts for this launch into extra_mounts,
# and set extra_label (recorded on the sandbox, since mounts can only
# be set when it is created). Run after the checkout layout is known.
# Returns 1 on a bad entry.
# ----------------------------------------------------------------
_msb_agent_extra_mounts() {
    local key="${primary:-$dir}" base entry spec seen target mode rel host_mp
    local other_target src git_dir_x git_common_x exclude="" section srel skey tdir
    local -a collected=() env_entries=() mount_points=()

    # The checkout's section has its default targets in /workspace, as
    # always; a sub-path's are in that sub-path.
    while IFS= read -r section; do
        srel="${section%%|*}"
        skey="${section#*|}"
        tdir=/workspace
        [[ -n "$srel" ]] && tdir="$guest_dir/$srel"
        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            _msb_agent_add_extra_mount "$entry" "$skey" "$_MSB_AGENT_MOUNTS_FILE" "$tdir" || return 1
        done < <(_msb_agent_mount_file_entries "$_MSB_AGENT_MOUNTS_FILE" "$skey")
    done < <(_msb_agent_sections "$key" "$subpath")

    # Entries for one launch are relative to the sub-path, if any (not
    # to where it started, which would change the sandbox's mounts).
    base="$key"
    tdir=/workspace
    if [[ -n "$subpath" ]]; then
        base="$key/$subpath"
        tdir="$guest_dir/$subpath"
    fi
    read -r -d '' -a env_entries <<< "${MSB_AGENT_MOUNTS:-}" || true
    for entry in ${env_entries[@]+"${env_entries[@]}"}; do
        _msb_agent_add_extra_mount "$entry" "$base" MSB_AGENT_MOUNTS "$tdir" || return 1
    done

    for spec in ${extra_mounts[@]+"${extra_mounts[@]}"}; do
        IFS='|' read -r src target mode _ <<< "$spec"

        # The same entry given twice (file and env) is fine.
        for seen in ${collected[@]+"${collected[@]}"}; do
            [[ "${seen%|*}" == "${spec%|*}" ]] && continue 2
        done

        target="${target%/}"
        case "$target/" in
            */./*|*/../*|*//*)
                echo "error: mount target $target must be a plain absolute path" >&2
                return 1
                ;;
        esac
        case "$target" in
            ""|/bin|/bin/*|/boot|/boot/*|/dev|/dev/*|/etc|/etc/*|/lib*|/proc|/proc/*| \
            /root|/root/*|/run|/run/*|/sbin|/sbin/*|/sys|/sys/*|/tmp|/usr|/usr/*| \
            /var|/var/*|/home|/.msb|/.msb/*|/opt/msb-mounts|/opt/msb-mounts/*)
                echo "error: mount target $target is a system directory" >&2
                return 1
                ;;
        esac
        if _msb_agent_path_within "$guest_dir" "$target"; then
            echo "error: mount target $target would hide the project at $guest_dir" >&2
            return 1
        fi
        for seen in ${collected[@]+"${collected[@]}"}; do
            IFS='|' read -r _ other_target _ _ <<< "$seen"
            if _msb_agent_path_within "$target" "$other_target" || \
               _msb_agent_path_within "$other_target" "$target"; then
                echo "error: mount targets $other_target and $target are the same or nested" >&2
                return 1
            fi
        done

        # A target inside the checkout needs a mount point there. It
        # stays an empty directory on the host, and is excluded from git
        # so the agent does not commit the other tree into this one.
        if _msb_agent_path_within "$target" "$guest_dir"; then
            rel="${target#"$guest_dir"/}"
            case "/$rel" in
                /.git|/.git/*|/.env|/.env.agent|/.msb-agent|/.msb-agent/*|"/.$tool"|"/.$tool"/*)
                    echo "error: mount target $target is reserved by the launcher" >&2
                    return 1
                    ;;
            esac

            host_mp="$dir/$rel"
            if [[ -e "$host_mp" && ! -d "$host_mp" ]] || [[ -L "$host_mp" ]]; then
                echo "error: mount target $target is not a directory in the project ($host_mp)" >&2
                return 1
            fi
            if [[ "${spec##*|}" == 1 && -n "$(ls -A "$host_mp" 2>/dev/null)" ]]; then
                {
                    echo "error: the project already has $rel/, so $src can't be mounted"
                    echo "       at its default $target; give a target, e.g. $src:/workspace/<name>"
                } >&2
                return 1
            fi
            mount_points+=( "$rel" )
        fi

        collected+=( "$spec" )
        echo "Extra mount: $src -> $target ($mode)"

        # A linked worktree's .git points at its main repository by
        # absolute path, so mount that there too.
        if git_dir_x="$(git -C "$src" rev-parse --path-format=absolute --git-dir 2>/dev/null)" && \
           [[ "$(git -C "$src" rev-parse --show-toplevel 2>/dev/null)" == "$src" ]]
        then
            git_common_x="$(git -C "$src" rev-parse --path-format=absolute --git-common-dir)"
            git_common_x="$(cd "$git_common_x" && pwd -P)"

            if [[ "$git_dir_x" != "$src"/* && "$(cd "$git_dir_x" && pwd -P)" != "$git_common_x" ]]; then
                if (( linked_worktree )) && [[ "$git_common_x" == "$git_common" ]]; then
                    :
                elif [[ " ${collected[*]} " == *" $git_common_x|$git_common_x|"* ]]; then
                    :
                else
                    collected+=( "$git_common_x|$git_common_x|$mode|0" )
                    echo "             with its git data at $git_common_x ($mode)"
                fi
            elif [[ "$git_dir_x" != "$src"/* ]]; then
                echo "warning: $src keeps its git data outside it (a submodule?); git will not work at $target" >&2
            fi
        fi

        if [[ "$mode" == rw ]] && _msb_agent_path_within "$_MSB_AGENT_LIB_DIR" "$src"; then
            echo "warning: $src holds this launcher, which runs on the host; the agent can change it" >&2
        fi
    done

    extra_mounts=( ${collected[@]+"${collected[@]}"} )

    if (( ${#mount_points[@]} > 0 )) && [[ -n "$git_dir" ]]; then
        exclude="$(git -C "$dir" rev-parse --path-format=absolute --git-path info/exclude 2>/dev/null)"
    fi

    for rel in ${mount_points[@]+"${mount_points[@]}"}; do
        mkdir -p "$dir/$rel" || return 1

        if [[ -n "${exclude:-}" ]] && ! grep -qxF "/$rel/" "$exclude" 2>/dev/null; then
            mkdir -p "$(dirname "$exclude")" \
            && printf '/%s/\n' "$rel" >> "$exclude" \
            && echo "Excluded /$rel/ from git (in $exclude)"
        fi
    done

    extra_label=none
    if (( ${#extra_mounts[@]} > 0 )); then
        extra_label="$(printf '%s\n' "${extra_mounts[@]%|*}" | sort | cksum | cut -d' ' -f1)"
    fi
}

# ----------------------------------------------------------------
# Host groups the sandbox user also joins, beyond the primary group
# (id -g). Mounted files can show a group other than the primary one
# (the real group on a network drive, or the primary group a sandbox
# was created with), and only members get group access to them. Only
# the listed groups are added, not all of the user's, so the agent gets
# no more access than the project needs.
#
# Entries are group names or numeric GIDs, one per line, in the
# project's section of the host-only file below (same layout as the
# mounts file), plus MSB_AGENT_GROUPS (whitespace separated):
#
#   [/path/to/main/checkout]
#   projectgroup
#   35841
# ----------------------------------------------------------------

_MSB_AGENT_GROUPS_FILE="$_MSB_AGENT_CONFIG_DIR/groups"

# Print the GID of group ENTRY (a name or GID) if the host user is a
# member, else report it (from ORIGIN) and return 1.
# Usage: _msb_agent_resolve_group ENTRY ORIGIN
_msb_agent_resolve_group() {
    local entry="$1" origin="$2" gid="" g
    local -a gids names

    read -r -a gids <<< "$(id -G)"

    if [[ "$entry" =~ ^[0-9]+$ ]]; then
        gid="$entry"
    elif command -v getent >/dev/null 2>&1; then
        gid="$(getent group "$entry" | cut -d: -f3)"
    else
        # macOS has no getent; id -Gn lists names in id -G's order.
        read -r -a names <<< "$(id -Gn)"
        if (( ${#names[@]} == ${#gids[@]} )); then
            for g in "${!names[@]}"; do
                [[ "${names[g]}" == "$entry" ]] && gid="${gids[g]}"
            done
        fi
    fi

    if [[ -z "$gid" ]]; then
        echo "error: $origin: no group '$entry' on this host" >&2
        return 1
    fi
    for g in "${gids[@]}"; do
        if [[ "$g" == "$gid" ]]; then
            printf '%s\n' "$gid"
            return 0
        fi
    done
    echo "error: $origin: you are not a member of group '$entry' ($gid) on this host" >&2
    return 1
}

# ----------------------------------------------------------------
# Collect the GIDs of the extra groups for this launch into extra_gids.
# Run after the checkout layout and sub-path are known. Returns 1 on a bad entry.
# ----------------------------------------------------------------
_msb_agent_extra_groups() {
    local key="${primary:-$dir}" entry gid section
    local -a env_entries=()

    extra_gids=()

    # The checkout's section, and those of the sub-path and the ones
    # above it.
    while IFS= read -r section; do
        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            gid="$(_msb_agent_resolve_group "$entry" "$_MSB_AGENT_GROUPS_FILE")" || return 1
            extra_gids+=( "$gid" )
        done < <(_msb_agent_mount_file_entries "$_MSB_AGENT_GROUPS_FILE" "${section#*|}")
    done < <(_msb_agent_sections "$key" "$subpath")

    read -r -d '' -a env_entries <<< "${MSB_AGENT_GROUPS:-}" || true
    for entry in ${env_entries[@]+"${env_entries[@]}"}; do
        gid="$(_msb_agent_resolve_group "$entry" MSB_AGENT_GROUPS)" || return 1
        extra_gids+=( "$gid" )
    done

    # The primary group needs no entry; drop it and duplicates.
    if (( ${#extra_gids[@]} > 0 )); then
        read -r -a extra_gids <<< "$(
            printf '%s\n' "${extra_gids[@]}" | sort -nu | { grep -vxF "$host_gid" || true; } | paste -sd' ' -
        )"
    fi
    if (( ${#extra_gids[@]} > 0 )); then
        echo "Extra groups: ${extra_gids[*]}"
    fi
}

# ----------------------------------------------------------------
# Run the user's setup scripts in the sandbox: the personal one on the
# host, then the project's (committed, so a fresh clone gets it too):
#
#   ~/.config/msb-agent/setup.sh      every project
#   <checkout>/.msb-agent/setup.sh    this project
#
# Each runs as the guest user (with passwordless sudo) in the checkout,
# once per sandbox and again when its content changes; a hash of what
# last succeeded is kept in the guest. They only ever run inside the VM,
# with no more access than the agent has, so they need no approval.
# A failure stops the launch, and the next launch retries.
#
# In a linked worktree, <checkout>/.msb-agent/worktree-init.sh then
# runs the same way, but once per worktree rather than per content.
# ----------------------------------------------------------------
_msb_agent_run_setup() {
    local kind file hash

    for kind in personal project worktree; do
        case "$kind" in
            personal) file="$_MSB_AGENT_CONFIG_DIR/setup.sh" ;;
            project) file="$dir/.msb-agent/setup.sh" ;;
            worktree)
                (( linked_worktree )) || continue
                file="$dir/.msb-agent/worktree-init.sh"
                ;;
        esac
        [[ -f "$file" ]] || continue

        if [[ "$kind" == worktree ]]; then
            hash="$(printf '%s:%s' "$git_dir" "$(_msb_agent_inode "$git_dir")" | _msb_agent_sha256)"
        else
            hash="$(_msb_agent_sha256 < "$file")"
        fi

        msb exec -q --user "$guest_user" \
            --env "HOME=$guest_home" --env "USER=$guest_user" \
            --workdir "$guest_dir" "$name" -- \
            bash -c '
                state=/var/lib/msb-agent/setup
                [ "$(cat "$state/$1.sha256" 2>/dev/null)" = "$2" ] && exit 0

                echo "Running $4 setup script ($3)..."
                sudo mkdir -p "$state" || exit 1
                printf "%s" "$5" | sudo tee "$state/$1.sh" >/dev/null || exit 1

                bash -l "$state/$1.sh" || exit $?

                printf "%s\n" "$2" | sudo tee "$state/$1.sha256" >/dev/null
            ' \
            msb-agent-setup "$kind" "$hash" "$file" "$kind" "$(< "$file")" \
        || {
            echo "error: $file failed in sandbox $name; fix it and relaunch to retry" >&2
            return 1
        }
    done
}

# ----------------------------------------------------------------
# Print the host's IANA time zone name (e.g. Australia/Melbourne), from
# TZ or the /etc/localtime link (macOS and most Linux), else nothing.
# ----------------------------------------------------------------
_msb_agent_host_timezone() {
    local zone="${TZ#:}"

    if [[ -z "$zone" ]]; then
        zone="$(readlink /etc/localtime 2>/dev/null)"
        if [[ "$zone" == *zoneinfo/* ]]; then
            zone="${zone##*zoneinfo/}"
        elif [[ -r /etc/timezone ]]; then
            zone="$(< /etc/timezone)"
        else
            zone=""
        fi
    fi

    [[ "$zone" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] && printf '%s' "$zone"
}

# ----------------------------------------------------------------
# Worktrees (--worktree NAME). A worktree of the checkout is made at
# <checkout>/.worktrees/NAME as `git worktree add` would, and each
# submodule initialised in the checkout gets a worktree of its own at
# the same place inside it, detached at the commit the superproject
# records (as `git submodule update` would), sharing the checkout's
# objects. Nested submodules follow. The GitLab preparation then
# branches the working_set ones as usual.
#
# Every worktree is locked: in the sandbox git sees it at /workspace,
# not at its host path, and would otherwise prune its metadata (git
# worktree prune, or gc) as if it had been deleted.
#
# The .git directories here are writable by agents in other
# sandboxes, so git runs with hooks and fsmonitor disabled, and a
# repo whose own config has settings that run commands is refused.
# ----------------------------------------------------------------

_msb_agent_wt_git() {
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"
}

# Print repo-local settings of REPO that would run commands when git
# checks out or inspects it (cf. audit_config in gitlab_common.py).
_msb_agent_wt_audit() {
    local repo="$1" git_dir git_common f

    git_dir="$(git -C "$repo" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || return 0
    git_common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 0

    for f in "$git_common/config" "$git_dir/config" "$git_dir/config.worktree"; do
        [[ -f "$f" ]] || continue
        git config --file "$f" --list --name-only 2>/dev/null
    done | tr 'A-Z' 'a-z' | grep -E \
        '^(filter\..*\.(clean|smudge|process)|core\.(sshcommand|gitproxy|editor|pager|askpass|alternaterefscommand)|diff\..*\.(command|textconv)|merge\..*\.(driver|recursive)|credential\..*|include\.path|includeif\..*|sequence\.editor|pager\..*|gpg\..*program)$' \
    | sort -u
}

# Fail (with a message) if REPO's config has such settings.
_msb_agent_wt_check_config() {
    local bad
    bad="$(_msb_agent_wt_audit "$1")"
    [[ -z "$bad" ]] && return 0
    echo "error: $1 has git config settings that run commands ($(echo $bad)); check them" >&2
    return 1
}

# Print the main checkout of the repository in the current directory
# (also when run from one of its linked worktrees).
_msb_agent_wt_primary() {
    local top primary

    top="$(git rev-parse --show-toplevel 2>/dev/null)" || {
        echo "error: --worktree needs to be run in a git checkout" >&2
        return 1
    }
    if [[ -n "$(git -C "$top" rev-parse --show-superproject-working-tree 2>/dev/null)" ]]; then
        echo "error: run --worktree from the top-level checkout, not a submodule" >&2
        return 1
    fi

    primary="$(git -C "$top" worktree list --porcelain | sed -n 's/^worktree //p' | head -1)"
    [[ -n "$primary" && -d "$primary" ]] || {
        echo "error: cannot find the main checkout of $top" >&2
        return 1
    }
    (cd "$primary" && pwd -P)
}

_msb_agent_wt_valid_name() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "$1" != *.lock ]] || {
        echo "error: worktree name '$1' must be letters, digits, '.', '_' or '-'" >&2
        return 1
    }
}

# True if WORKTREE is a checkout of the same repository as REPO.
_msb_agent_wt_same_repo() {
    local a b
    a="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
    b="$(git -C "$2" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
    [[ "$(cd "$a" && pwd -P)" == "$(cd "$b" && pwd -P)" ]]
}

# Create (or reuse) the worktree of TOP named NAME on BRANCH, from FROM
# (default HEAD) if BRANCH is new. Its submodules are set up on every
# launch, by _msb_agent_wt_prepare_submodules.
# Like git worktree add, FROM is resolved in the current directory.
_msb_agent_wt_create() {
    local top="$1" wt_name="$2" branch="$3" from="$4"
    local wt="$top/.worktrees/$wt_name" exclude

    git check-ref-format --branch "$branch" >/dev/null 2>&1 || {
        echo "error: '$branch' is not a valid branch name" >&2
        return 1
    }

    _msb_agent_wt_check_config "$top" || return 1

    exclude="$(git -C "$top" rev-parse --path-format=absolute --git-path info/exclude)" || return 1
    if ! grep -qxF "/.worktrees/" "$exclude" 2>/dev/null; then
        mkdir -p "$(dirname "$exclude")" \
        && printf '/.worktrees/\n' >> "$exclude" \
        && echo "Excluded /.worktrees/ from git (in $exclude)"
    fi

    if [[ -L "$wt" || -L "$top/.worktrees" ]]; then
        echo "error: $wt is a symlink" >&2
        return 1
    elif [[ -e "$wt" ]]; then
        _msb_agent_wt_same_repo "$wt" "$top" && \
            [[ "$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null)" == "$wt" ]] || {
            echo "error: $wt exists but is not a worktree of $top" >&2
            return 1
        }
        if [[ -n "$from" ]]; then
            echo "error: worktree $wt_name already exists; --worktree-from only applies when creating one" >&2
            return 1
        fi
        echo "Using existing worktree: $wt"
    elif git -C "$top" show-ref --verify --quiet "refs/heads/$branch"; then
        if [[ -n "$from" ]]; then
            echo "error: branch $branch already exists; drop --worktree-from to check it out" >&2
            return 1
        fi
        _msb_agent_wt_git worktree add --lock "$wt" "$branch" || return 1
    else
        _msb_agent_wt_git worktree add --lock -b "$branch" "$wt" "${from:-HEAD}" || return 1
    fi
}

# Print "SRC<TAB>DST" for the submodules of PARENT_WT (a worktree of
# PARENT_SRC) that are initialised in PARENT_SRC, outermost first.
_msb_agent_wt_submodule_paths() {
    local parent_src="$1" parent_wt="$2" key rel

    [[ -f "$parent_wt/.gitmodules" && ! -L "$parent_wt/.gitmodules" ]] || return 0

    while read -r key rel; do
        case "/$rel/" in
            *//*|*/./*|*/../*|*/.git/*)
                echo "warning: skipping submodule with odd path '$rel'" >&2
                continue
                ;;
        esac
        [[ "$(git -C "$parent_wt" ls-tree HEAD -- "$rel" 2>/dev/null)" == 160000\ * ]] || continue
        [[ -e "$parent_src/$rel/.git" ]] || continue    # not initialised in the checkout
        printf '%s\t%s\n' "$parent_src/$rel" "$parent_wt/$rel"
    done < <(git config --file "$parent_wt/.gitmodules" --get-regexp '^submodule\..*\.path$' 2>/dev/null)
}

# Set up the submodules of worktree WT of the checkout TOP. Each is a
# worktree unless the worktree's .msb-agent/submodules says otherwise,
# one "PATH MODE" per line (PATH may be a glob; the first match wins):
#
#   readonly  mounted read-only from the checkout ("SRC|PATH" entries
#             added to wt_overlays), and marked skip-worktree in the
#             worktree's index so git there doesn't look into it (its
#             .git points at git data the sandbox lacks)
#   exclude   left uninitialised (an empty directory), and listed in
#             wt_excluded
#
# A submodule that is already a worktree stays one.
_msb_agent_wt_prepare_submodules() {
    local top="$1" wt_root="$2" file="$2/.msb-agent/submodules"
    local pattern mode extra
    local -a wt_rules=()

    if [[ -f "$file" && ! -L "$file" ]]; then
        while read -r pattern mode extra; do
            [[ -z "$pattern" || "$pattern" == \#* ]] && continue
            case "$mode" in
                readonly|exclude) ;;
                *)
                    echo "warning: $file: ignoring '$pattern $mode${extra:+ $extra}' (want PATH readonly|exclude)" >&2
                    continue
                    ;;
            esac
            [[ -z "$extra" ]] || echo "warning: $file: ignoring '$extra' after '$pattern $mode'" >&2
            wt_rules+=( "$mode|${pattern%/}" )
        done < "$file"
    fi

    _msb_agent_wt_submodules "$top" "$wt_root" 1
}

# Print the mode for submodule PATH (in the checkout): worktree,
# readonly or exclude, from wt_rules.
_msb_agent_wt_mode() {
    local rule
    for rule in ${wt_rules[@]+"${wt_rules[@]}"}; do
        if [[ "$1" == ${rule#*|} ]]; then
            printf '%s' "${rule%%|*}"
            return
        fi
    done
    printf worktree
}

_msb_agent_wt_submodules() {
    local parent_src="$1" parent_wt="$2" depth="$3" src dst rel path recorded mode
    local -a pairs=()

    (( depth > 8 )) && return 0
    while IFS= read -r rel; do
        pairs+=( "$rel" )
    done < <(_msb_agent_wt_submodule_paths "$parent_src" "$parent_wt")

    for rel in ${pairs[@]+"${pairs[@]}"}; do
        IFS=$'\t' read -r src dst <<< "$rel"
        rel="${dst#"$parent_wt"/}"
        path="${dst#"$wt_root"/}"

        mode="$(_msb_agent_wt_mode "$path")"

        if [[ -e "$dst/.git" && "$mode" != worktree ]]; then
            echo "warning: $path is already a worktree, so it is not made $mode;" \
                 "remove the worktree and relaunch to change that" >&2
        elif [[ "$mode" == exclude ]]; then
            git -C "$parent_wt" update-index --no-skip-worktree -- "$rel" 2>/dev/null
            wt_excluded+=( "$path" )
            echo "Excluded submodule: $path"
            continue
        elif [[ "$mode" == readonly ]]; then
            if [[ -n "$(ls -A "$dst" 2>/dev/null)" || -L "$dst" ]]; then
                echo "warning: ${dst#"$top"/} is not empty; not mounting $src over it" >&2
                continue
            fi
            mkdir -p "$dst" \
            && git -C "$parent_wt" update-index --skip-worktree -- "$rel" \
            || return 1
            wt_overlays+=( "$src|$path" )
            echo "Read-only submodule: $path (from $src)"
            continue
        fi

        git -C "$parent_wt" update-index --no-skip-worktree -- "$rel" 2>/dev/null

        if [[ ! -e "$dst/.git" ]]; then
            recorded="$(git -C "$parent_wt" rev-parse -q --verify "HEAD:$rel" 2>/dev/null)" || continue

            if [[ -n "$(_msb_agent_wt_audit "$src")" ]]; then
                echo "warning: $src has git config settings that run commands; left ${dst#"$top"/} empty" >&2
                continue
            fi
            if ! git -C "$src" cat-file -e "$recorded^{commit}" 2>/dev/null; then
                {
                    echo "warning: ${dst#"$top"/}: commit ${recorded:0:10} is not in $src"
                    echo "         (fetch it there and relaunch); left empty"
                } >&2
                continue
            fi
            _msb_agent_wt_git -C "$src" worktree add -q --lock --detach "$dst" "$recorded" || {
                echo "warning: could not create submodule worktree ${dst#"$top"/}; left empty" >&2
                continue
            }
            echo "Submodule worktree: $path (detached at ${recorded:0:10})"
        elif ! _msb_agent_wt_same_repo "$dst" "$src"; then
            echo "warning: ${dst#"$top"/} is not a worktree of $src; leaving it as it is" >&2
            continue
        fi

        _msb_agent_wt_submodules "$src" "$dst" $(( depth + 1 )) || return 1
    done
}

# Print "SRC<TAB>DST" for every submodule worktree under WT (a
# worktree of TOP), outermost first.
_msb_agent_wt_list() {
    local parent_src="$1" parent_wt="$2" depth="${3:-1}" src dst line

    (( depth > 8 )) && return 0
    while IFS=$'\t' read -r src dst; do
        [[ -f "$dst/.git" ]] && _msb_agent_wt_same_repo "$dst" "$src" || continue
        printf '%s\t%s\n' "$src" "$dst"
        _msb_agent_wt_list "$src" "$dst" $(( depth + 1 ))
    done < <(_msb_agent_wt_submodule_paths "$parent_src" "$parent_wt")
}

# Remove worktree NAME of TOP and its submodule worktrees, if all are
# clean (git's own rule for git worktree remove); branches are kept.
_msb_agent_wt_remove() {
    local top="$1" wt_name="$2" sandbox="$3"
    local wt="$top/.worktrees/$wt_name" src dst i answer branch
    local -a pairs=() dirty=()

    if [[ -L "$wt" ]] || ! _msb_agent_wt_same_repo "$wt" "$top" || \
       [[ "$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null)" != "$wt" ]]; then
        echo "error: $wt is not a worktree of $top" >&2
        return 1
    fi

    while IFS= read -r src; do
        pairs+=( "$src" )
    done < <(_msb_agent_wt_list "$top" "$wt")

    for dst in "$wt" ${pairs[@]+"${pairs[@]#*$'\t'}"}; do
        _msb_agent_wt_check_config "$dst" || return 1
        [[ -z "$(_msb_agent_wt_git -C "$dst" status --porcelain --ignore-submodules=all 2>&1)" ]] \
            || dirty+=( "${dst#"$top"/}" )
    done
    if (( ${#dirty[@]} > 0 )); then
        echo "error: these have changes or untracked files; commit or clean them first:" >&2
        printf '    %s\n' "${dirty[@]}" >&2
        return 1
    fi

    # Innermost first: git won't remove a worktree with submodules in
    # it. Each leaves the empty directory of an uninitialised submodule,
    # or its parent would count it as deleted.
    for (( i = ${#pairs[@]} - 1; i >= 0; i-- )); do
        IFS=$'\t' read -r src dst <<< "${pairs[i]}"
        git -C "$src" worktree unlock "$dst" 2>/dev/null
        _msb_agent_wt_git -C "$src" worktree remove "$dst" || return 1
        mkdir -p "$dst"
    done

    branch="$(git -C "$wt" branch --show-current 2>/dev/null)"
    git -C "$top" worktree unlock "$wt" 2>/dev/null
    _msb_agent_wt_git -C "$top" worktree remove "$wt" || return 1
    echo "Removed worktree $wt${branch:+ (branch $branch is kept)}"

    command -v msb >/dev/null 2>&1 || return 0

    # The worktree's own sandbox, and those of its sub-paths.
    local sub
    local -a sandboxes=( "$sandbox" )
    while IFS= read -r sub; do
        sandboxes+=( "$(_msb_agent_subpath_sandbox "$sandbox" "$sub")" )
    done < <(_msb_agent_subpaths "$top")

    for sandbox in "${sandboxes[@]}"; do
        msb inspect "$sandbox" >/dev/null 2>&1 || continue
        answer=""
        if [[ -t 0 ]]; then
            read -r -p "Also remove its sandbox $sandbox (installed packages are lost)? [y/N] " answer \
                || answer=""
        fi
        if [[ "$answer" =~ ^[Yy] ]]; then
            msb rm "$sandbox"
        else
            echo "Sandbox $sandbox is kept; remove it with: msb rm $sandbox"
        fi
    done
}

# The sandbox name for worktree NAME of the checkout TOP.
_msb_agent_wt_sandbox() {
    printf '%s%s-wt-%s' "${sandbox_prefix:-}" "$(basename "$1")" "$2"
}

# ----------------------------------------------------------------
# Print the deepest directory that contains both absolute paths.
# ----------------------------------------------------------------
_msb_agent_common_dir() {
    local common="" i
    local -a pa pb

    IFS=/ read -ra pa <<< "$1"
    IFS=/ read -ra pb <<< "$2"

    for (( i = 1; i < ${#pa[@]} && i < ${#pb[@]}; i++ )); do
        [[ "${pa[i]}" == "${pb[i]}" ]] || break
        common+="/${pa[i]}"
    done

    printf '%s' "${common:-/}"
}

msb_agent_run() {

    local agent="$1"
    shift

    local tool="${agent}-msb"

    local dir name
    # Where the checkout appears in the sandbox, and (when it is a
    # submodule, whose git data lives in the superproject) where its git
    # directory is mounted; see "Submodule layout" below.
    local guest_dir="/workspace" guest_gitdir=""
    # Where the launch started, relative to the checkout (git's prefix),
    # the sub-path containing it (see _msb_agent_subpaths), if any, and
    # the guest directory the agent starts in.
    local launch_prefix="" subpath="" guest_workdir=""
    # Read-only host directories to mount (see msb_agent_add_ro_mount) and
    # a label describing them; mounts can only be set when a sandbox is
    # created.
    local -a agent_mounts=()
    local mounts_label=none
    # Extra host directories (see _msb_agent_extra_mounts), likewise
    # recorded in a label.
    local -a extra_mounts=() extra_mount_args=()
    # Extra host groups for the sandbox user (see _msb_agent_extra_groups).
    local -a extra_gids=()
    local extra_label=none
    # Submodules of a .worktrees worktree mounted read-only from the
    # main checkout ("SRC|PATH", see _msb_agent_wt_prepare_submodules),
    # likewise recorded in a label, and those left out.
    local -a wt_overlays=() wt_excluded=() overlay_mount_args=()
    local overlay_label=none
    local git_dir="" git_common="" primary=""
    local linked_worktree=0
    local host_uid host_gid
    local guest_user guest_home

    local -a secret_args secret_specs net_allow
    local -a agent_env_args agent_args
    local -a create_mounts
    local agent_cmd="$agent"
    local extra_system_prompt="$_MSB_AGENT_ENV_PROMPT"

    # ------------------------------------------------------------
    # Parse common options; everything else goes to the agent.
    #
    #   --with-screenshots [WINDOW]
    #       Let the agent capture a single host (macOS) window on
    #       demand with the msb-screenshot guest command.
    #       WINDOW is a window id or name substring; if omitted, the
    #       user is asked to pick from a list of open windows.
    #
    #   --gitlab-issue ISSUE
    #       Give the agent GitLab tools bound to this one issue
    #       (32, group/project#32 or an issue URL): read/comment on
    #       the issue, and submit and comment on merge requests. The
    #       work may span the checkout and its submodules, all on one
    #       branch. The host does the work (see gitlab_bridge.py), so
    #       the sandbox gets no credentials.
    #
    #   --branch NAME
    #       The branch to use in every repo (default: the checkout's
    #       feature branch if it is on one, else <issue>-<title>).
    #       It is created up front where needed and removed again if
    #       unused. Needs --gitlab-issue.
    #
    #   --gitlab-username USERNAME
    #       The GitLab user the session is with, named in the footer
    #       of everything the agent posts (default: the instance's
    #       gitlab_username, else the token's own user unless it is a
    #       bot, else git user.name). Needs --gitlab-issue.
    #
    #   --gitlab-skip-unprepared
    #       Without a terminal, skip repos that need a decision
    #       instead of aborting.
    #
    #   --worktree NAME [--worktree-from REV]
    #       Work in <checkout>/.worktrees/NAME, a worktree on branch
    #       NAME (or --branch) with its submodules as worktrees too,
    #       creating it if needed (from REV, default HEAD, if the
    #       branch is new). See "Worktrees" above.
    #
    #   --worktree-remove NAME
    #       Remove that worktree and its submodule worktrees if they
    #       are clean (branches are kept), then offer to remove its
    #       sandbox. Nothing is launched.
    # ------------------------------------------------------------

    local screenshots=0
    local screenshot_window="${MSB_AGENT_SCREENSHOT_WINDOW:-${PI_MSB_SCREENSHOT_WINDOW:-}}"
    local screenshot_min_interval="${MSB_AGENT_SCREENSHOT_MIN_INTERVAL:-1}"
    local screenshot_max_size="${MSB_AGENT_SCREENSHOT_MAX_SIZE:-${PI_MSB_SCREENSHOT_MAX_SIZE:-1600}}"
    local gitlab_issue="${MSB_AGENT_GITLAB_ISSUE:-}" gitlab_branch="" gitlab_username=""
    local gitlab_skip_unprepared="${MSB_AGENT_GITLAB_SKIP_UNPREPARED:-0}"
    local gitlab_state="" gitlab_pid=""
    local worktree_name="" worktree_from="" worktree_remove=""
    local mcp_file="" mcp_extra="{}"
    local -a passthrough_args gitlab_args

    [[ -n "$screenshot_window" ]] && screenshots=1

    while (( $# > 0 )); do
        case "$1" in
            --with-screenshots=*)
                screenshots=1
                screenshot_window="${1#*=}"
                shift
                ;;
            --with-screenshots)
                screenshots=1
                shift
                if (( $# > 0 )) && [[ "$1" != -* ]]; then
                    screenshot_window="$1"
                    shift
                fi
                ;;
            --gitlab-issue=*)
                gitlab_issue="${1#*=}"
                shift
                ;;
            --branch=*)
                gitlab_branch="${1#*=}"
                shift
                ;;
            --branch)
                if (( $# < 2 )); then
                    echo "error: --branch needs a branch name" >&2
                    return 1
                fi
                gitlab_branch="$2"
                shift 2
                ;;
            --gitlab-username=*)
                gitlab_username="${1#*=}"
                shift
                ;;
            --gitlab-username)
                if (( $# < 2 )); then
                    echo "error: --gitlab-username needs a GitLab username" >&2
                    return 1
                fi
                gitlab_username="$2"
                shift 2
                ;;
            --gitlab-skip-unprepared)
                gitlab_skip_unprepared=1
                shift
                ;;
            --worktree=*|--worktree-from=*|--worktree-remove=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                ;;
            --worktree|--worktree-from|--worktree-remove)
                if (( $# < 2 )); then
                    echo "error: $1 needs a value" >&2
                    return 1
                fi
                case "$1" in
                    --worktree) worktree_name="$2" ;;
                    --worktree-from) worktree_from="$2" ;;
                    --worktree-remove) worktree_remove="$2" ;;
                esac
                shift 2
                ;;
            --gitlab-issue)
                if (( $# < 2 )); then
                    echo "error: --gitlab-issue needs an issue (32, group/project#32 or a URL)" >&2
                    return 1
                fi
                gitlab_issue="$2"
                shift 2
                ;;
            --)
                passthrough_args+=( "$@" )
                break
                ;;
            *)
                passthrough_args+=( "$1" )
                shift
                ;;
        esac
    done

    set -- "${passthrough_args[@]}"

    # ------------------------------------------------------------
    # Worktrees: remove one and stop, or create/reuse one and run the
    # rest of the launch in it.
    # ------------------------------------------------------------

    if [[ -n "$worktree_remove" ]]; then
        local wt_top
        _msb_agent_wt_valid_name "$worktree_remove" || return 1
        wt_top="$(_msb_agent_wt_primary)" || return 1
        _msb_agent_wt_remove "$wt_top" "$worktree_remove" \
            "$(_msb_agent_wt_sandbox "$wt_top" "$worktree_remove")"
        return
    fi

    if [[ -n "$worktree_from" && -z "$worktree_name" ]]; then
        echo "error: --worktree-from requires --worktree" >&2
        return 1
    fi

    if [[ -n "$worktree_name" ]]; then
        local wt_top wt_prefix
        _msb_agent_wt_valid_name "$worktree_name" || return 1
        wt_top="$(_msb_agent_wt_primary)" || return 1
        wt_prefix="$(git rev-parse --show-prefix 2>/dev/null)" || wt_prefix=""
        _msb_agent_wt_create "$wt_top" "$worktree_name" \
            "${gitlab_branch:-$worktree_name}" "$worktree_from" || return 1
        cd "$wt_top/.worktrees/$worktree_name" || return 1

        # Start in the same directory of the new worktree, if it has it.
        if [[ -n "$wt_prefix" ]]; then
            if [[ -d "$wt_prefix" ]]; then
                cd "$wt_prefix" || return 1
            else
                echo "warning: the worktree has no $wt_prefix; starting at its top" >&2
            fi
        fi
    fi

    if (( screenshots )); then
        if [[ "$(uname -s)" != "Darwin" ]]; then
            echo "error: --with-screenshots is only supported on macOS hosts" >&2
            return 1
        fi
        command -v uv >/dev/null 2>&1 || {
            echo "error: --with-screenshots requires uv on the host" >&2
            return 1
        }
        [[ -f "$_MSB_AGENT_LIB_DIR/capture_screenshots.py" ]] || {
            echo "error: $_MSB_AGENT_LIB_DIR/capture_screenshots.py not found" >&2
            return 1
        }

        # Ask the user now, before the (slow) sandbox setup.
        if [[ -z "$screenshot_window" ]]; then
            screenshot_window="$(_msb_agent_choose_window)" || return 1
        fi
    fi

    host_uid="$(id -u)"
    host_gid="$(id -g)"

    command -v msb >/dev/null 2>&1 || {
        echo "error: msb not found" >&2
        return 1
    }

    local git_user_name=""
    local git_user_email=""

    # ------------------------------------------------------------
    # Determine project/worktree root.
    # ------------------------------------------------------------

    if dir="$(git rev-parse --show-toplevel 2>/dev/null)"; then
        dir="$(cd "$dir" && pwd -P)"
        launch_prefix="$(git rev-parse --show-prefix 2>/dev/null)" || launch_prefix=""
        launch_prefix="${launch_prefix%/}"
    else
        dir="$(pwd -P)"
    fi

    name="${sandbox_prefix:-}$(basename "$dir")"

    # Resolve the effective Git identity for this repository on the host.
    # This respects global config, repo-local overrides and includeIf rules
    # without exposing ~/.gitconfig or any credential configuration.
    git_user_name="$(
        git -C "$dir" config --get user.name 2>/dev/null
    )" || true

    git_user_email="$(
        git -C "$dir" config --get user.email 2>/dev/null
    )" || true

    # ------------------------------------------------------------
    # Resolve credentials on the host (agent specific).
    # ------------------------------------------------------------

    "${agent}_msb_credentials" || return 1

    # ------------------------------------------------------------
    # Network policy. msb can't change it on an existing sandbox, so
    # it is applied at create/restore and recorded in a label; a
    # sandbox with a different policy gets a warning instead.
    #
    #   MSB_AGENT_NET=allowlist (default)  deny all but the allowlist
    #   MSB_AGENT_NET=open                 unrestricted public network
    #
    # The allowlist is the defaults plus hosts from:
    #   ~/.config/msb-agent/allowed-hosts   personal, always trusted
    #   MSB_AGENT_NET_ALLOW="a.com,*.b.com"
    #   <repo>/.msb-agent/allowed-hosts     committed; needs approval
    # ------------------------------------------------------------

    local net_mode="${MSB_AGENT_NET:-allowlist}"
    local net_rules="" net_label net_hosts=""
    local -a net_create_args

    case "$net_mode" in
        open)
            net_label=open
            net_create_args=( --net public )
            ;;
        allowlist)
            local h repo_hosts

            repo_hosts="$(_msb_agent_repo_hosts "$dir")"

            net_hosts="$(
                {
                    printf '%s\n' "${_MSB_AGENT_NET_ALLOW_DEFAULT[@]}" "${net_allow[@]}"
                    _msb_agent_parse_hosts "$_MSB_AGENT_CONFIG_DIR/allowed-hosts"
                    _msb_agent_parse_hosts -s "${MSB_AGENT_NET_ALLOW:-}"
                    printf '%s\n' "$repo_hosts"
                } | sed '/^$/d' | sort -u
            )"

            net_rules="allow@dns"
            while IFS= read -r h; do
                net_rules+=",allow@$h"
            done <<< "$net_hosts"

            net_label="allowlist-$(printf '%s' "$net_rules" | cksum | cut -d' ' -f1)"

            # In strict mode (msb's default), hostname rules only admit
            # HTTPS that msb can intercept, so interception must be on
            # even when there are no secrets.
            net_create_args=( --net-default deny --net-rule "$net_rules" --tls-intercept )
            ;;
        *)
            echo "error: MSB_AGENT_NET must be 'allowlist' or 'open' (got '$net_mode')" >&2
            return 1
            ;;
    esac

    local net_policy_current=1

    # ------------------------------------------------------------
    # Discover Git worktree layout.
    # ------------------------------------------------------------

    if git -C "$dir" rev-parse \
        --is-inside-work-tree >/dev/null 2>&1
    then
        git_dir="$(
            git -C "$dir" rev-parse \
                --path-format=absolute \
                --git-dir
        )" || return 1

        git_common="$(
            git -C "$dir" rev-parse \
                --path-format=absolute \
                --git-common-dir
        )" || return 1

        if [[ "$git_dir" != "$git_common" ]]; then
            linked_worktree=1

            primary="$(
                git -C "$dir" worktree list --porcelain |
                    sed -n "s/^worktree //p" |
                    head -1
            )"

            if [[ -n "$primary" ]]; then
                primary="$(cd "$primary" && pwd -P)"

                # Worktrees in .worktrees are named alike in every
                # project, so their sandboxes carry the project's name.
                if [[ "$(dirname "$dir")" == "$primary/.worktrees" ]]; then
                    name="$(_msb_agent_wt_sandbox "$primary" "$(basename "$dir")")"
                    _msb_agent_wt_prepare_submodules "$primary" "$dir" || return 1
                fi
            fi
        fi

        # ------------------------------------------------------------
        # Submodule layout. A submodule's .git is a pointer file with a
        # path relative to the superproject, where the git data lives
        # (.git/modules/..., or under .git/worktrees/... for a linked
        # worktree), so mounting only the submodule at /workspace leaves
        # the pointer, and those of any nested submodules, dangling.
        # Those pointers never climb above the nearest directory
        # containing both the submodule and its git data, so mount just
        # the two, keeping their positions below that directory:
        #
        #   <ancestor>/libs/a                  -> /workspace/libs/a
        #   <ancestor>/.git/modules/libs/a     -> /workspace/.git/modules/libs/a
        #
        # and run the agent in /workspace/libs/a. Nothing else from the
        # superproject is visible.
        # ------------------------------------------------------------

        if (( ! linked_worktree )) && \
           [[ -n "$(git -C "$dir" rev-parse --show-superproject-working-tree 2>/dev/null)" ]]
        then
            local real_git_dir ancestor rel_dir rel_git
            real_git_dir="$(cd "$git_dir" && pwd -P)" || return 1

            if [[ "$real_git_dir" != "$dir"/* ]]; then
                ancestor="$(_msb_agent_common_dir "$dir" "$real_git_dir")"
                rel_dir="${dir#"$ancestor"}"
                rel_git="${real_git_dir#"$ancestor"}"

                guest_dir="/workspace${rel_dir%/}"
                guest_gitdir="/workspace${rel_git%/}"
                git_dir="$real_git_dir"

                echo "Submodule: mounting only $dir and its git data ($real_git_dir)"
                echo "           under /workspace; working in $guest_dir"
            fi
        fi
    fi

    # ------------------------------------------------------------
    # Start the agent where the launch started, and give a sub-path
    # (see _msb_agent_subpaths) its own sandbox. A linked worktree uses
    # its main checkout's sub-paths.
    # ------------------------------------------------------------

    guest_workdir="$guest_dir${launch_prefix:+/$launch_prefix}"

    subpath="$(_msb_agent_find_subpath "${primary:-$dir}" "$launch_prefix")"
    if [[ -n "$subpath" ]]; then
        name="$(_msb_agent_subpath_sandbox "$name" "$subpath")"
        echo "Sub-path: $subpath (sandbox $name)"
    fi

    # ------------------------------------------------------------
    # GitLab: before the (slow) sandbox setup, check the config, token
    # and issue, work out the repos and create the branch in each, and
    # ask about any repo that needs a decision (this needs the
    # terminal, so it runs in the foreground). However this function
    # returns, the bridge is stopped and unused branches are tidied.
    # ------------------------------------------------------------

    if [[ -n "$gitlab_branch" && -z "$gitlab_issue" && -z "$worktree_name" ]]; then
        echo "error: --branch requires --gitlab-issue or --worktree" >&2
        return 1
    fi

    if [[ -n "$gitlab_issue" ]]; then
        command -v python3 >/dev/null 2>&1 || {
            echo "error: --gitlab-issue requires python3 on the host" >&2
            return 1
        }
        [[ -f "$_MSB_AGENT_LIB_DIR/gitlab_bridge.py" ]] || {
            echo "error: $_MSB_AGENT_LIB_DIR/gitlab_bridge.py not found" >&2
            return 1
        }
        [[ -n "$git_dir" ]] || {
            echo "error: --gitlab-issue requires a git repository" >&2
            return 1
        }
        if ! declare -F "${agent}_msb_mcp_config" >/dev/null; then
            echo "error: $agent does not support --gitlab-issue" >&2
            return 1
        fi

        gitlab_state="${XDG_STATE_HOME:-$HOME/.local/state}/msb-agent/gitlab/session-$$-$RANDOM.json"
        mkdir -p "$(dirname "$gitlab_state")" || return 1

        trap '_msb_agent_gitlab_stop; trap - RETURN' RETURN

        gitlab_args=(
            --repo "$dir" --primary "$primary"
            --git-dir "$git_dir" --git-common "$git_common"
            --state "$gitlab_state"
            --session-name "$git_user_name"
        )
        [[ -n "$gitlab_username" ]] && gitlab_args+=( --gitlab-username "$gitlab_username" )
        [[ -n "$gitlab_branch" ]] && gitlab_args+=( --branch "$gitlab_branch" )
        [[ "$gitlab_skip_unprepared" == 1 ]] && gitlab_args+=( --skip-unprepared )

        # stdout is the normalised issue ("project#iid"); the prompts
        # and progress go to the terminal on stderr.
        gitlab_issue="$(
            python3 "$_MSB_AGENT_LIB_DIR/gitlab_bridge.py" prepare \
                --issue "$gitlab_issue" "${gitlab_args[@]}"
        )" || return 1
    fi

    # ------------------------------------------------------------
    # Read-only host config directories (skills etc.) the agent asked
    # for. They are mounted under /opt/msb-mounts and linked into the
    # guest home later. A label records them: mounts can only be set
    # when a sandbox is created.
    # ------------------------------------------------------------

    local -a ro_mount_args=()

    if declare -F "${agent}_msb_mounts" >/dev/null; then
        "${agent}_msb_mounts" || return 1
    fi

    if (( ${#agent_mounts[@]} > 0 )); then
        local mspec mrest mname
        local ro_opts="ro,uid=$host_uid,gid=$host_gid,host-perms=private"

        mounts_label="$(printf '%s\n' "${agent_mounts[@]}" | sort | cksum | cut -d' ' -f1)"

        for mspec in "${agent_mounts[@]}"; do
            mrest="${mspec#*|}"
            mname="${mrest#*|}"
            ro_mount_args+=( --mount-dir "${mspec%%|*}:/opt/msb-mounts/$mname:$ro_opts" )
        done
    fi

    _msb_agent_extra_mounts || return 1
    _msb_agent_extra_groups || return 1

    local xspec xsrc xtarget xmode xopts
    for xspec in ${extra_mounts[@]+"${extra_mounts[@]}"}; do
        IFS='|' read -r xsrc xtarget xmode _ <<< "$xspec"
        xopts="uid=$host_uid,gid=$host_gid,host-perms=private"
        [[ "$xmode" == ro ]] && xopts="ro,$xopts"
        extra_mount_args+=( --mount-dir "$xsrc:$xtarget:$xopts" )
    done

    for xspec in ${wt_overlays[@]+"${wt_overlays[@]}"}; do
        overlay_mount_args+=(
            --mount-dir
            "${xspec%%|*}:$guest_dir/${xspec#*|}:ro,uid=$host_uid,gid=$host_gid,host-perms=private"
        )
    done
    if (( ${#wt_overlays[@]} > 0 )); then
        overlay_label="$(printf '%s\n' "${wt_overlays[@]}" | sort | cksum | cut -d' ' -f1)"
    fi

    # ------------------------------------------------------------
    # .env handling. Decided when a sandbox is created (mounts can't
    # change later) and recorded in the msb-agent-env label:
    #
    #   writable  No real .env in the checkout (e.g. a linked worktree):
    #             .env is seeded from .env.agent (this checkout's, else
    #             the primary checkout's) and the agent may edit it.
    #   squashed  A real .env exists: .env.agent is mounted read-only
    #             over it. The real file is still inside the mounted
    #             checkout, where root in the guest can reach it.
    # ------------------------------------------------------------

    local env_mode=writable
    local -a env_seeds=( "$dir/.env.agent" )
    local env_mount_spec=""

    [[ -n "$primary" ]] && env_seeds+=( "$primary/.env.agent" )

    if _msb_agent_has_real_env "$dir"; then
        env_mode=squashed
    fi

    # ------------------------------------------------------------
    # Reuse an existing sandbox or create one from scratch. A linked
    # worktree gets a new sandbox too, set up by the setup scripts:
    # cloning the main checkout's sandbox copies its whole disk.
    #
    # The sandbox is per project and sandbox_prefix: agents that share a
    # prefix share it.
    # ------------------------------------------------------------

    if msb inspect "$name" >/dev/null 2>&1; then

        echo "Using existing sandbox: $name"

        local have_label have_layout have_mounts
        have_label="$(_msb_agent_label "$name" msb-agent-net open)"

        # Mounts can't change later, so a sandbox created for a different
        # layout (a submodule launched normally, or the reverse) is wrong
        # for this launch. Older sandboxes have no label: /workspace.
        have_layout="$(_msb_agent_label "$name" msb-agent-layout /workspace)"
        if [[ -n "$have_layout" && "$have_layout" != "$guest_dir" ]]; then
            {
                echo "error: sandbox $name was created with the checkout at $have_layout,"
                echo "       but this launch needs it at $guest_dir. msb can't change mounts"
                echo "       in place; remove the sandbox (installed packages are lost):"
                echo "           msb rm $name"
            } >&2
            return 1
        fi

        have_mounts="$(_msb_agent_label "$name" msb-agent-mounts none)"
        if [[ -n "$have_mounts" && "$have_mounts" != "$mounts_label" ]]; then
            {
                echo "error: sandbox $name was created with different read-only mounts"
                echo "       of host config directories than this launch asks for. msb can't"
                echo "       change mounts in place; remove the sandbox (installed packages"
                echo "       are lost) or change the mount setting back:"
                echo "           msb rm $name"
            } >&2
            return 1
        fi

        have_mounts="$(_msb_agent_label "$name" msb-agent-overlays none)"
        if [[ -n "$have_mounts" && "$have_mounts" != "$overlay_label" ]]; then
            {
                echo "error: sandbox $name was created with a different set of read-only"
                echo "       submodules (the working_set changed?). msb can't change mounts"
                echo "       in place; remove the sandbox (installed packages are lost):"
                echo "           msb rm $name"
            } >&2
            return 1
        fi

        have_mounts="$(_msb_agent_label "$name" msb-agent-extra-mounts none)"
        if [[ -n "$have_mounts" && "$have_mounts" != "$extra_label" ]]; then
            {
                echo "error: sandbox $name was created with different extra mounts than"
                echo "       this launch asks for ($_MSB_AGENT_MOUNTS_FILE, MSB_AGENT_MOUNTS)."
                echo "       msb can't change mounts in place; remove the sandbox (installed"
                echo "       packages are lost) or change the mounts back:"
                echo "           msb rm $name"
            } >&2
            return 1
        fi

        # Sandboxes from before the label always squashed .env.
        env_mode="$(_msb_agent_label "$name" msb-agent-env squashed)"
        env_mode="${env_mode:-squashed}"

        if [[ "$env_mode" == squashed && ! -e "$dir/.env.agent" ]]; then
            touch "$dir/.env.agent" || return 1
            echo "Created empty .env.agent"
        fi

        if [[ -n "$have_label" && "$have_label" != "$net_label" ]]; then
            net_policy_current=0
            {
                echo "warning: sandbox $name has a different network policy ($have_label)"
                echo "         than requested ($net_label). msb can't change it in place;"
                echo "         to apply it, remove the sandbox (installed packages are lost):"
                echo "             msb rm $name"
                echo "         or set MSB_AGENT_NET=open to use an unrestricted network."
            } >&2
        fi

    else

        echo "Creating new sandbox: $name"

        create_mounts=(
            --mount-dir
            "$dir:$guest_dir:uid=$host_uid,gid=$host_gid,host-perms=private"
        )

        if [[ -n "$guest_gitdir" ]]; then
            create_mounts+=(
                --mount-dir
                "$git_dir:$guest_gitdir:uid=$host_uid,gid=$host_gid,host-perms=private"
            )
        fi

        create_mounts+=( ${ro_mount_args[@]+"${ro_mount_args[@]}"} )

        if (( linked_worktree )); then
            echo "Git common dir: $git_common"

            create_mounts+=(
                --mount-dir
                "$git_common:$git_common:uid=$host_uid,gid=$host_gid,host-perms=private"
            )
        fi

        _msb_agent_prepare_env || return 1

        if [[ -n "$env_mount_spec" ]]; then
            create_mounts+=( --mount-file "$env_mount_spec" )
        fi

        if [[ -d "$dir/.msb-agent" ]]; then
            create_mounts+=(
                --mount-dir
                "$dir/.msb-agent:$guest_dir/.msb-agent:ro,uid=$host_uid,gid=$host_gid,host-perms=private"
            )
        fi

        create_mounts+=( ${extra_mount_args[@]+"${extra_mount_args[@]}"} )
        create_mounts+=( ${overlay_mount_args[@]+"${overlay_mount_args[@]}"} )

        _msb_agent_relax_mounts

        msb create \
            --name "$name" \
            --cpus 4 \
            --memory 8G \
            --root-disk 20G \
            --workdir "$guest_dir" \
            "${net_create_args[@]}" \
            --label "msb-agent-net=$net_label" \
            --label "msb-agent-env=$env_mode" \
            --label "msb-agent-layout=$guest_dir" \
            --label "msb-agent-mounts=$mounts_label" \
            --label "msb-agent-extra-mounts=$extra_label" \
            --label "msb-agent-overlays=$overlay_label" \
            --trust-host-cas \
            "${secret_args[@]}" \
            "${create_mounts[@]}" \
            node:22-bookworm \
        || return 1
    fi

    if _msb_agent_has_real_env "$dir"; then
        if [[ "$env_mode" == squashed ]]; then
            {
                echo "warning: $dir/.env exists. The agent sees .env.agent (read-only)"
                echo "         at $guest_dir/.env instead, but the real file is still in the"
                echo "         mounted checkout, where root in the sandbox (the agent has sudo)"
                echo "         can reach it. To keep it out of reach, run agents in a linked"
                echo "         worktree (git worktree add), which gets its own writable .env"
                echo "         seeded from .env.agent."
            } >&2
        else
            {
                echo "warning: $dir/.env was not created by this tool, and this sandbox"
                echo "         doesn't hide .env: the agent can read it. Remove it, or recreate"
                echo "         the sandbox (msb rm $name) to mount .env.agent over it."
            } >&2
        fi
    fi

    # ------------------------------------------------------------
    # Refresh/add secrets every time we run.
    # ------------------------------------------------------------

    # Changing secret options (e.g. body substitution or passthrough) is
    # reported by msb as a "live" change, but the proxy only picks it up
    # after a full restart (`msb modify --restart` is not enough). Detect
    # a mismatch now, before modifying, so we know whether to restart
    # afterwards.
    local needs_restart=0

    if (( ${#secret_specs[@]} > 0 )) && command -v jq >/dev/null 2>&1; then
        local spec var opts opt want_body sandbox_json
        local -a opt_list want_passthrough

        sandbox_json="$(msb inspect "$name" --format json 2>/dev/null)"

        for spec in "${secret_specs[@]}"; do
            var="${spec%%|*}"
            opts="${spec#*|}"

            want_body=false
            want_passthrough=()
            IFS=, read -r -a opt_list <<< "$opts"
            for opt in "${opt_list[@]}"; do
                case "$opt" in
                    body) want_body=true ;;
                    passthrough=*) want_passthrough+=( "${opt#passthrough=}" ) ;;
                esac
            done

            # Only compare fields present in the inspect output; a secret
            # that isn't there yet is added by the restart-backed modify.
            if [[ "$(
                printf '%s\n' "${want_passthrough[@]}" \
                | jq -R -s -r \
                    --arg var "$var" \
                    --argjson body "$want_body" \
                    --argjson sandbox "${sandbox_json:-null}" \
                    '(split("\n") | map(select(. != "")) | sort) as $passthrough
                     | [$sandbox | .. | objects | select(.env_var? == $var)][0] as $cur
                     | if $cur == null then "same"
                       elif ($cur.substitution.body != null
                             and $cur.substitution.body != $body) then "changed"
                       elif ($cur | has("passthrough"))
                             and (($cur.passthrough // []) | sort) != $passthrough then "changed"
                       else "same" end' \
                    2>/dev/null
            )" == changed ]]; then
                needs_restart=1
            fi
        done
    fi

    if (( ${#secret_args[@]} > 0 )); then
        msb modify \
            "$name" \
            "${secret_args[@]}" \
            --restart \
            >/dev/null \
        || return 1
    fi

    if (( needs_restart )); then
        echo "Secret options changed; restarting sandbox $name to apply"
        echo "  (this terminates any other agent sessions running in it)"
        msb restart "$name" >/dev/null || return 1
    fi

    # ------------------------------------------------------------
    # Wait for outbound networking. For a few seconds after msb creates
    # or restarts a sandbox, connections to allowlisted hosts can be
    # refused even though DNS works, which breaks the installs below.
    # ------------------------------------------------------------

    local probe_url="${MSB_AGENT_NET_PROBE:-http://deb.debian.org/}"

    msb exec -q "$name" -- \
        bash -c '
            for i in $(seq 1 30); do
                curl -fsS -o /dev/null --max-time 5 "$1" 2>/dev/null && exit 0
                sleep 1
            done
            exit 1
        ' \
        msb-agent-net-wait \
        "$probe_url" \
    || echo "warning: sandbox can't reach $probe_url after 30s; continuing anyway" >&2

    # ------------------------------------------------------------
    # Create a matching guest user if needed.
    #
    # Do NOT capture the output of useradd/groupadd: tools may emit
    # warnings which Microsandbox can merge into stdout.
    # ------------------------------------------------------------

    msb exec "$name" -- \
        bash -c '
            set -euo pipefail

            uid="$1"
            gid="$2"

            # Already have an account with this UID: nothing to do.
            if getent passwd "$uid" >/dev/null; then
                exit 0
            fi

            # Ensure the host numeric GID exists.
            if ! getent group "$gid" >/dev/null; then
                group_name="agent-host-$gid"

                if getent group "$group_name" >/dev/null; then
                    group_name="agent-host-$gid-$uid"
                fi

                groupadd \
                    --gid "$gid" \
                    "$group_name"
            fi

            user_name="agent"

            if getent passwd "$user_name" >/dev/null; then
                user_name="agent-$uid"
            fi

            # macOS UIDs such as 501 are below Debian UID_MIN=1000.
            # Override UID_MIN for this invocation so it is accepted
            # without the misleading warning.
            useradd \
                -K UID_MIN=0 \
                -K UID_MAX=4294967294 \
                --create-home \
                --uid "$uid" \
                --gid "$gid" \
                --shell /bin/bash \
                "$user_name"
        ' \
        msb-agent-create-user \
        "$host_uid" \
        "$host_gid" \
    || return 1

    # Now determine the username in a separate, clean query.
    guest_user="$(
        msb exec -q "$name" -- \
            getent passwd "$host_uid" |
            cut -d: -f1
    )" || return 1

    if [[ -z "$guest_user" ]]; then
        echo "error: failed to determine/create sandbox user" >&2
        return 1
    fi

    echo "Sandbox user: $guest_user ($host_uid:$host_gid)"

    # ------------------------------------------------------------
    # Ensure its primary numeric GID matches the host.
    # ------------------------------------------------------------

    msb exec -q "$name" -- \
        bash -c '
            set -euo pipefail

            user="$1"
            gid="$2"

            if ! getent group "$gid" >/dev/null; then
                groupadd \
                    --gid "$gid" \
                    "agent-host-$gid"
            fi

            current_gid="$(id -g "$user")"

            if [[ "$current_gid" != "$gid" ]]; then
                usermod \
                    --gid "$gid" \
                    "$user"
            fi
        ' \
        msb-agent-fix-group \
        "$guest_user" \
        "$host_gid" \
    || return 1

    # ------------------------------------------------------------
    # Add the user to the extra groups. Group membership is not fixed
    # when the sandbox is created, so this follows the list each launch.
    # The groups added are recorded in the sandbox, so ones dropped from
    # the list are removed again, but not ones the user was in already
    # (such as docker, from msb-docker).
    # ------------------------------------------------------------

    msb exec -q "$name" -- \
        bash -c '
            set -euo pipefail

            user="$1"
            shift
            state=/etc/msb-agent/groups
            want=" $* "
            keep=()

            mkdir -p "$(dirname "$state")"

            if [[ -r "$state" ]]; then
                while read -r gid; do
                    [[ -n "$gid" ]] || continue
                    if [[ "$want" == *" $gid "* ]]; then
                        keep+=( "$gid" )
                    elif group="$(getent group "$gid" | cut -d: -f1)" && [[ -n "$group" ]]; then
                        gpasswd -d "$user" "$group" >/dev/null 2>&1 || true
                    fi
                done < "$state"
            fi

            for gid in "$@"; do
                if ! getent group "$gid" >/dev/null; then
                    groupadd --gid "$gid" "agent-host-$gid"
                fi
                group="$(getent group "$gid" | cut -d: -f1)"
                if ! id -G "$user" | tr " " "\n" | grep -qxF "$gid"; then
                    usermod -aG "$group" "$user"
                    keep+=( "$gid" )
                fi
            done

            printf "%s\n" ${keep[@]+"${keep[@]}"} | sort -nu > "$state"
        ' \
        msb-agent-groups \
        "$guest_user" \
        ${extra_gids[@]+"${extra_gids[@]}"} \
    || return 1

    # ------------------------------------------------------------
    # Determine guest home.
    # ------------------------------------------------------------

    guest_home="$(
        msb exec -q "$name" -- \
            getent passwd "$guest_user" |
            cut -d: -f6
    )" || return 1

    if [[ -z "$guest_home" ]]; then
        echo "error: unable to determine guest home directory" >&2
        return 1
    fi

    # ------------------------------------------------------------
    # Install sudo and passwordless sudo, and follow the host's time
    # zone (on every launch, so it follows the host when travelling).
    # Safe to run repeatedly.
    # ------------------------------------------------------------

    msb exec -q "$name" -- \
        bash -c '
            set -euo pipefail

            guest_user="$1"

            if ! command -v sudo >/dev/null 2>&1; then
                echo "Installing sudo..."

                export DEBIAN_FRONTEND=noninteractive

                # msb only allows an IP while the DNS answer that
                # mapped it to an allowed host is live, and the Debian
                # CDN hands out TTLs of a few seconds. apt reuses its
                # lookup within a run, so a connection opened after the
                # TTL lapses is refused; a new run looks it up again.
                # --error-on=any: fail (and retry) on fetch errors,
                # which apt otherwise only warns about.
                for attempt in 1 2 3; do
                    apt-get update --error-on=any \
                        && apt-get install -y sudo \
                        && break
                    (( attempt < 3 )) || exit 1
                    sleep 3
                done
            fi

            printf "%s ALL=(ALL) NOPASSWD:ALL\n" "$guest_user" \
                > /etc/sudoers.d/pi-agent

            chmod 0440 /etc/sudoers.d/pi-agent

            zone="$2"
            if [[ -n "$zone" && -f "/usr/share/zoneinfo/$zone" ]]; then
                if [[ "$(readlink /etc/localtime)" != "/usr/share/zoneinfo/$zone" ]]; then
                    ln -sfn "/usr/share/zoneinfo/$zone" /etc/localtime
                    printf "%s\n" "$zone" > /etc/timezone
                fi
            elif [[ -n "$zone" ]]; then
                echo "warning: time zone $zone is not known in the sandbox; leaving it as is" >&2
            fi
        ' \
        msb-agent-bootstrap \
        "$guest_user" \
        "$(_msb_agent_host_timezone)" \
    || return 1

    # ------------------------------------------------------------
    # Install guest helpers:
    #
    #   msb-trust-java  Make Java trust the TLS interception CA (msb
    #                   already covers the system store, curl, Python,
    #                   Node etc.). Re-run after every apt install so
    #                   JDKs installed by the agent are covered too.
    #   msb-screenshot  Request a screenshot from the host (see
    #                   --with-screenshots).
    #   msb-gitlab-mcp  MCP server for the host's GitLab bridge (see
    #                   --gitlab-issue).
    #   msb-docker      Install and start Docker (no init system, and
    #                   its storage needs a non-overlay filesystem).
    # ------------------------------------------------------------

    msb exec -q "$name" -- \
        bash -c '
            set -euo pipefail

            printf "%s" "$1" > /usr/local/bin/msb-trust-java
            printf "%s" "$2" > /usr/local/bin/msb-screenshot
            printf "%s" "$3" > /usr/local/bin/msb-gitlab-mcp
            printf "%s" "$4" > /usr/local/bin/msb-docker
            chmod 0755 /usr/local/bin/msb-trust-java /usr/local/bin/msb-screenshot \
                /usr/local/bin/msb-gitlab-mcp /usr/local/bin/msb-docker

            printf "%s\n" \
                "DPkg::Post-Invoke { \"/usr/local/bin/msb-trust-java -q || true\"; };" \
                > /etc/apt/apt.conf.d/99msb-trust-java

            /usr/local/bin/msb-trust-java
        ' \
        msb-agent-helpers-setup \
        "$(< "$_MSB_AGENT_LIB_DIR/msb-trust-java.sh")" \
        "$(< "$_MSB_AGENT_LIB_DIR/msb-screenshot.sh")" \
        "$(< "$_MSB_AGENT_LIB_DIR/msb-gitlab-mcp.js")" \
        "$(< "$_MSB_AGENT_LIB_DIR/msb-docker.sh")" \
    || echo "warning: could not install guest helpers (Java CA trust, screenshots, GitLab, Docker)" >&2

    # ------------------------------------------------------------
    # Install the agent (agent specific).
    # ------------------------------------------------------------

    _msb_agent_link_mounts || return 1

    "${agent}_msb_install" || return 1

    # ------------------------------------------------------------
    # Verify that our normal user can actually modify the worktree.
    #
    # Deliberately do NOT chown the repository if this fails.
    # ------------------------------------------------------------

    if ! msb exec \
        -q \
        --user "$guest_user" \
        "$name" \
        -- test -w "$guest_dir"
    then
        echo "error: $guest_dir is not writable as $guest_user" >&2
        echo "       the sandbox mounts may have been created by an older $tool version" >&2
        return 1
    fi

    _msb_agent_run_setup || return 1

    # ------------------------------------------------------------
    # Screenshots: a host helper watches /workspace/.<tool>/ (via the
    # mounted workspace) for requests from msb-screenshot and answers
    # each with a fresh capture of the approved window.
    # ------------------------------------------------------------

    local screenshot_pid=""

    if (( screenshots )); then
        local shot_dir="$dir/.$tool"
        local shot_log="$shot_dir/screenshots.log"

        mkdir -p "$shot_dir" || return 1
        # Keep the capture directory out of git.
        [[ -f "$shot_dir/.gitignore" ]] || printf '*\n' > "$shot_dir/.gitignore"
        rm -rf "$shot_dir/screenshot.png" "$shot_dir/screenshot-requests"

        echo "Starting on-demand screenshot helper for window: $screenshot_window"

        _msb_agent_uv run --quiet --no-project --with pyobjc-framework-Quartz \
            python3 "$_MSB_AGENT_LIB_DIR/capture_screenshots.py" \
            --dir "$shot_dir" \
            --min-interval "$screenshot_min_interval" \
            --max-size "$screenshot_max_size" \
            --parent-pid "$$" \
            "$screenshot_window" \
            > "$shot_log" 2>&1 &
        screenshot_pid=$!

        # Wait for its test capture so failures (e.g. missing Screen
        # Recording permission) are visible now.
        local i
        for (( i = 0; i < 100; i++ )); do
            grep -q '^Ready:' "$shot_log" 2>/dev/null && break
            kill -0 "$screenshot_pid" 2>/dev/null || break
            sleep 0.2
        done

        if ! grep -q '^Ready:' "$shot_log" 2>/dev/null; then
            echo "error: screenshot helper failed to start; see $shot_log" >&2
            echo "       (if window titles are missing from the list, the terminal needs" >&2
            echo "        Screen Recording permission: System Settings -> Privacy & Security)" >&2
            sed 's/^/       /' "$shot_log" >&2
            kill "$screenshot_pid" 2>/dev/null
            return 1
        fi

        echo "Screenshot helper started (PID: $screenshot_pid, log: $shot_log)"

        agent_env_args+=( --env "MSB_SCREENSHOT_DIR=$guest_dir/.$tool" )

        extra_system_prompt+=$'\n\n'"You can see the user's application window ($screenshot_window), and only that window: run \`msb-screenshot\`, which asks the host for a fresh capture and prints the path of the PNG, then view that file with your read tool. Use it to check UI changes; after a change, allow time for the app to reload before capturing. If it reports the window is not on screen, ask the user to show it."
    fi

    # ------------------------------------------------------------
    # GitLab: a host bridge answers requests from the msb-gitlab-mcp
    # guest server, which is registered with the agent. Without
    # --gitlab-issue any registration left by a previous session is
    # removed.
    # ------------------------------------------------------------

    if declare -F "${agent}_msb_mcp_config" >/dev/null; then
        "${agent}_msb_mcp_config"
    fi

    if [[ -n "$gitlab_issue" ]]; then
        local gl_dir="$dir/.$tool"
        local gl_log="$gl_dir/gitlab.log"

        mkdir -p "$gl_dir" || return 1
        [[ -f "$gl_dir/.gitignore" ]] || printf '*\n' > "$gl_dir/.gitignore"
        rm -rf "$gl_dir/gitlab-requests"

        echo "Starting GitLab bridge for issue $gitlab_issue"

        # Keep the previous session's log: a failed start is often
        # followed by a retry that would overwrite it.
        [[ -f "$gl_log" ]] && mv -f "$gl_log" "$gl_log.1"

        local gl_started=$SECONDS
        python3 "$_MSB_AGENT_LIB_DIR/gitlab_bridge.py" serve \
            --state "$gitlab_state" \
            --dir "$gl_dir/gitlab-requests" \
            --parent-pid "$$" \
            > "$gl_log" 2>&1 &
        gitlab_pid=$!

        local i gl_ready=0
        for (( i = 0; i < 100; i++ )); do
            grep -q '^Ready:' "$gl_log" 2>/dev/null && { gl_ready=1; break; }
            kill -0 "$gitlab_pid" 2>/dev/null || break
            sleep 0.2
        done

        if (( ! gl_ready )); then
            _msb_agent_gitlab_start_failed "$gitlab_pid" "$gl_log" \
                "$(( SECONDS - gl_started ))"
            gitlab_pid=""
            [[ -n "$screenshot_pid" ]] && kill "$screenshot_pid" 2>/dev/null
            return 1
        fi

        echo "GitLab bridge started (PID: $gitlab_pid, log: $gl_log)"

        extra_system_prompt+=$'\n\n'"$(< "$gitlab_state.briefing")"
    fi

    _msb_agent_mcp_register "$gitlab_issue" || {
        [[ -n "$screenshot_pid" ]] && kill "$screenshot_pid" 2>/dev/null
        return 1
    }

    if [[ -n "$guest_gitdir" ]]; then
        extra_system_prompt+=$'\n\n'"The project you were started in is a git submodule, and you are working in $guest_dir. Only this submodule's working tree and its own git data are present under /workspace; the rest of the superproject is deliberately not available, so keep your changes within this directory."
    fi

    if [[ -n "$subpath" ]]; then
        extra_system_prompt+=$'\n\n'"You are working on one part of the repository: $guest_dir/$subpath. Treat it as your project: its own AGENTS.md, CLAUDE.md, README and other docs take precedence over those of the repository as a whole. The whole repository is still mounted at $guest_dir and git works as usual (commits belong to the repository); change files outside $subpath when the task needs it, but keep your focus there."
    elif [[ -n "$launch_prefix" ]]; then
        extra_system_prompt+=$'\n\n'"You were started in $guest_workdir, a sub-directory of the repository at $guest_dir: that is likely the part of the project the user is working on."
    fi

    if (( ${#wt_overlays[@]} > 0 )); then
        extra_system_prompt+=$'\n\n'"These submodules are read-only copies from the user's main checkout, there for reference and not to be changed: $(printf '%s\n' "${wt_overlays[@]#*|}" | paste -sd, - | sed 's/,/, /g'). You can read them but not change them, and git does not work inside them (their git data is not in the sandbox), so git submodule commands fail for them; git in the rest of the checkout ignores them."
    fi

    if (( ${#wt_excluded[@]} > 0 )); then
        extra_system_prompt+=$'\n\n'"These submodules are deliberately not checked out (their directories are empty) because the project doesn't need them here: $(printf '%s\n' "${wt_excluded[@]}" | paste -sd, - | sed 's/,/, /g'). Don't try to initialise them."
    fi

    if (( ${#extra_mounts[@]} > 0 )); then
        local xlist=""
        for xspec in "${extra_mounts[@]}"; do
            IFS='|' read -r xsrc xtarget xmode _ <<< "$xspec"
            [[ "$xsrc" == "$xtarget" ]] && continue
            if [[ "$xmode" == rw ]]; then
                xlist+="${xlist:+; }$xtarget (read-write)"
            else
                xlist+="${xlist:+; }$xtarget (read-only)"
            fi
        done
        extra_system_prompt+=$'\n\n'"The user has also mounted these host directories: $xlist. Each is a separate directory tree, not part of the project in $guest_dir (git ignores those inside it). Read-only ones are reference data: use them in place rather than copying them. Read-write ones may be other repositories you can change as part of the task; run git inside each one to see and commit its changes."
    fi

    if [[ "$env_mode" == squashed ]]; then
        extra_system_prompt+=$'\n\n'"$guest_dir/.env is a read-only stand-in for the project's real .env (the host's .env.agent). If it needs changes, tell the user what to change rather than working around it."
    else
        extra_system_prompt+=$'\n\n'"$guest_dir/.env (if present) is this sandbox's own copy, seeded from .env.agent; you may edit it. Edit it in place rather than replacing it with a new file."
    fi

    if [[ "$net_mode" == allowlist ]] && (( net_policy_current )); then
        extra_system_prompt+=$'\n\n'"Outbound network access is restricted to these hosts (\"*.x\" includes x and its subdomains): $(printf '%s\n' "$net_hosts" | paste -sd, - | sed 's/,/, /g'). Connections to anything else are refused. GitHub has no credentials here, so it is read-only (clone, fetch, downloads). If a task needs another host, do not try to work around the restriction or edit the allowlist yourself (it is read-only and changes need the user's approval): tell the user which host is needed and why, and suggest the exact line to add to .msb-agent/allowed-hosts in the repository (one host or \"*.domain\" per line). The change takes effect when the sandbox is recreated."
    fi

    # ------------------------------------------------------------
    # Launch the agent.
    # ------------------------------------------------------------

    "${agent}_msb_args" "$@" || {
        [[ -n "$screenshot_pid" ]] && kill "$screenshot_pid" 2>/dev/null
        return 1
    }

    echo "Starting $agent_cmd in sandbox $name as $guest_user ($host_uid:$host_gid)"

    local rc=0

    msb exec \
        -t \
        --user "$guest_user" \
        --env "HOME=$guest_home" \
        --env "USER=$guest_user" \
        --env "LOGNAME=$guest_user" \
        --env "GIT_AUTHOR_NAME=$git_user_name" \
        --env "GIT_AUTHOR_EMAIL=$git_user_email" \
        --env "GIT_COMMITTER_NAME=$git_user_name" \
        --env "GIT_COMMITTER_EMAIL=$git_user_email" \
        "${agent_env_args[@]}" \
        --workdir "$guest_workdir" \
        "$name" \
        -- bash -lc 'cmd="$1"; shift; exec "$cmd" "$@"' "$tool" "$agent_cmd" "${agent_args[@]}" \
    || rc=$?

    if [[ -n "$screenshot_pid" ]]; then
        kill "$screenshot_pid" 2>/dev/null
        wait "$screenshot_pid" 2>/dev/null
    fi

    return "$rc"
}

# ----------------------------------------------------------------
# Report why the GitLab bridge (PID, logging to LOG) did not become
# ready within ELAPSED seconds: whether it exited (and how) or is still
# running (and what it is doing), with its log. Stops it if running.
# ----------------------------------------------------------------
_msb_agent_gitlab_start_failed() {
    local pid="$1" log="$2" elapsed="$3" rc sig

    {
        if kill -0 "$pid" 2>/dev/null; then
            echo "error: GitLab bridge not ready after ${elapsed}s (still running); see $log"
            echo "       process state:"
            ps -o pid,ppid,stat,etime,time,rss,wchan:32,args -p "$pid" 2>&1 \
                | sed 's/^/         /'
            # Ask it for its stacks (into the log) before stopping it.
            kill -USR1 "$pid" 2>/dev/null
            sleep 0.5
            kill "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
        else
            wait "$pid" 2>/dev/null
            rc=$?
            if (( rc > 128 )); then
                sig="$(kill -l "$(( rc - 128 ))" 2>/dev/null)"
                echo "error: GitLab bridge was killed by signal ${sig:-$(( rc - 128 ))}" \
                     "after ${elapsed}s, before it was ready; see $log"
                if [[ "$sig" == KILL ]]; then
                    echo "       (SIGKILL is often the kernel's OOM killer or a login-node"
                    echo "        resource limiter: check dmesg or journalctl -k)"
                fi
            else
                echo "error: GitLab bridge exited with status $rc after ${elapsed}s," \
                     "before it was ready; see $log"
            fi
        fi

        if [[ -s "$log" ]]; then
            echo "       log:"
            sed 's/^/         /' "$log"
        else
            echo "       (the log is empty)"
        fi
    } >&2
}

# ----------------------------------------------------------------
# Stop the GitLab bridge, then let the host tidy up: remove branches the
# session created but never used, restore what was there before, and
# report anything left behind. Runs when msb_agent_run returns (it uses
# that function's gitlab_pid and gitlab_state).
# ----------------------------------------------------------------
_msb_agent_gitlab_stop() {
    if [[ -n "$gitlab_pid" ]]; then
        kill "$gitlab_pid" 2>/dev/null
        wait "$gitlab_pid" 2>/dev/null
        gitlab_pid=""
    fi

    if [[ -n "$gitlab_state" && -f "$gitlab_state" ]]; then
        python3 "$_MSB_AGENT_LIB_DIR/gitlab_bridge.py" finish --state "$gitlab_state"
    fi
}

# ----------------------------------------------------------------
# Register (ISSUE non-empty) or remove (ISSUE empty) the msb-gitlab MCP
# server in the agent's user-level MCP config in the guest. Uses
# mcp_file and mcp_extra from AGENT_msb_mcp_config; nothing to do for
# agents without it. Run as the guest user; the file is edited in
# place, keeping everything else in it.
# ----------------------------------------------------------------
_msb_agent_mcp_register() {
    local issue="$1"

    [[ -n "$mcp_file" ]] || return 0

    msb exec -q --user "$guest_user" --env "HOME=$guest_home" "$name" -- \
        node -e '
            const fs = require("fs");
            const path = require("path");
            const [file, issue, extra, dir] = process.argv.slice(1);
            const full = path.join(process.env.HOME, file);

            let cfg = {};
            try { cfg = JSON.parse(fs.readFileSync(full, "utf8")); }
            catch (e) { if (e.code !== "ENOENT") throw e; }

            const servers = cfg.mcpServers = cfg.mcpServers || {};
            if (issue) {
                servers["msb-gitlab"] = Object.assign({
                    type: "stdio",
                    command: "/usr/local/bin/msb-gitlab-mcp",
                    args: [],
                    env: { MSB_GITLAB_DIR: dir, MSB_GITLAB_ISSUE: issue },
                }, JSON.parse(extra));
            } else if (servers["msb-gitlab"]) {
                delete servers["msb-gitlab"];
            } else {
                process.exit(0);
            }

            fs.mkdirSync(path.dirname(full), { recursive: true });
            fs.writeFileSync(full, JSON.stringify(cfg, null, 2));
        ' \
        "$mcp_file" "$issue" "$mcp_extra" "$guest_dir/.$tool/gitlab-requests" \
    || {
        echo "error: could not register the GitLab MCP server in the sandbox" >&2
        return 1
    }
}

# ----------------------------------------------------------------
# Interactively choose a host window to capture. The menu goes to
# stderr; the chosen window id is printed on stdout.
# ----------------------------------------------------------------
_msb_agent_choose_window() {
    local listing choice id owner title size
    local -a ids labels

    listing="$(
        _msb_agent_uv run --quiet --no-project --with pyobjc-framework-Quartz \
            python3 "$_MSB_AGENT_LIB_DIR/capture_screenshots.py" --list
    )" || {
        echo "error: unable to list windows" >&2
        return 1
    }

    while IFS=$'\t' read -r id owner title size; do
        [[ -z "$id" ]] && continue
        ids+=( "$id" )
        labels+=( "$owner${title:+ - $title} ($size)" )
    done <<< "$listing"

    if (( ${#ids[@]} == 0 )); then
        echo "error: no capturable windows found" >&2
        echo "       (the terminal may need Screen Recording permission)" >&2
        return 1
    fi

    echo "Select a window to share with the sandbox:" >&2
    local i
    for (( i = 0; i < ${#ids[@]}; i++ )); do
        printf '  %2d) %s\n' "$(( i + 1 ))" "${labels[$i]}" >&2
    done

    while true; do
        read -r -p "Window number (q to cancel): " choice < /dev/tty >&2 || return 1
        [[ "$choice" == q ]] && return 1
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#ids[@]} )); then
            echo "Sharing: ${labels[$(( choice - 1 ))]}" >&2
            printf '%s\n' "${ids[$(( choice - 1 ))]}"
            return 0
        fi
        echo "Invalid choice" >&2
    done
}
