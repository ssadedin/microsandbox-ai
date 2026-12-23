# Microsandbox Wrappers for AI Tools

This repository provides some wrappers that launch AI tools inside sandboxes to increase their safety,
including:

- Claude Code
- [Pi](https://pi.dev)

These tools are best run within sandboxes, however doing so can be
inconvenient and introduces many limitations and challenges. For example:

- the AI tools need secrets but if you put the secret in the sandbox it defeats the 
  purpose of the sandbox
- the sandbox needs to be able to see the content it is working on, and any related files,
  such as git repositories etc, while obscuring sensitive data.
- host-based functionality such as screenshots don't work inside the sandbox

These scripts facilitate some niceties including:

- auto-creation of sandbox with a simple model:
  - whatever folder you run it in becomes the only folder it can see (plus any you choose to
    mount, see "Mounting other directories"), staged into the VM
    under `/workspace`
  - smart setup to stage in Git repository config and files so 
    the AI model can see git and commit locally but not push commits anywhere
- setup of secrets / auth for Claude, OpenRouter, Bedrock / Anthropic (both short-lived)
  automatically with placeholders passed through to the AI models and 
  transparent substitution via TLS interception
- restricted network with auto-whitelist of common networking requirements so that
  sandboxes can install tools, language SDKs and other
  resources
- addition of live capture screenshot MCP tool to enable
  models to request and receive screenshots of a specified host
  window (fully controlled from host-side)
- GitLab access without credentials in the sandbox: the agent gets MCP
  tools bound to one issue and the current branch, and a host process
  does the work (see below)

These scripts utilise [Microsandbox](https://github.com/superradcompany/microsandbox) - a cross platform sandboxing tool 
that makes it convenient to manage sandboxes based on micro-VMs.  Because they use a full VM,
the contained agent has full admin / sudo access and can install and run tools such as docker and 
other platform / infrastructure requirements. The sandboxes are also persistent - so once an agent does 
do significant setup work, the sandbox can be saved and snapshotted so that it can start again without
redoing all that work.


## Install / setup

- Install Microsandbox from https://github.com/superradcompany/microsandbox
  - you may need to ensure you have sufficent Node version, see https://github.com/nvm-sh/nvm
- Clone the repository of [microsandbox-ai](https://github.com/ssadedin/microsandbox-ai) to an
  appropriate place on your computer
- Authenticate at least once directly on own computer using the method you intend to use within the sandbox, eg: run `claude` and then do `/login`.
  - Note: the launcher scripts piggyback from on your outside auth to bootstrap a token to use in the sandbox
- You can then run the tools using the launcher scripts in the `scripts` folder:

    ```
    bash /path/to/install/scripts/claude-msb.sh
    ```

## Architecture

![Architecture](architecture.png)

Source: [architecture.puml](architecture.puml).

- **Trust boundary.** The sandbox is untrusted: anything the agent can write
  (the checkout, `.git`, the request files) is treated as hostile by the host
  helpers, which validate requests, never follow symlinks out of the request
  directory, and run git with hooks and the checkout's config disabled.
- **Credentials stay on the host.** Keys and tokens are resolved on the host and
  given to `msb` as secrets. The VM only holds placeholders, which `msb`'s TLS
  interception replaces on requests to the one allowed host.
- **No network path to the host helpers.** The agent talks to `gitlab_bridge.py`
  and `capture_screenshots.py` only through request files in the mounted
  workspace; each request names an operation, never a target.
- **Restricted network.** Outbound traffic is limited to an allowlist (see
  `msb-agent-lib.sh`, extended per repo in `.msb-agent/allowed-hosts`).

## Pi credentials

`pi-msb` resolves model credentials on the host, so the sandbox only ever holds
placeholders:

- **OpenRouter, OpenAI, Anthropic:** read from a host `pi` install if there is
  one (`pi auth print-api-key`). Without host pi these are skipped.
- **Amazon Bedrock:** a short-lived Bedrock API key is minted (the same
  mechanism `claude-msb` can use, see below) from a dedicated
  AWS profile named `pi-msb` in `~/.aws/credentials` or `~/.aws/config` (or the
  profile named by `PI_MSB_AWS_PROFILE`; `PI_MSB_AWS_REGION` defaults to
  `ap-southeast-2`). It needs `uv` on the host to sign the token. A dedicated,
  narrowly scoped profile is deliberate: the key carries that identity's
  permissions, so your admin profile is never used implicitly.

If neither works the launcher says why ("Bedrock: skipped: ..." before the
sandbox starts) and pi will ask you to log in inside the sandbox instead.

### Pi skills, extensions and prompts

Nothing from `~/.pi` is copied into the sandbox, because the agent directory
holds your credentials (`auth.json`, MCP tokens) and sessions. To make user
level resources available, mount them read-only (opt-in):

```
PI_MSB_MOUNT="skills extensions prompts" pi-msb
```

Only `skills`, `extensions`, `prompts` (prompt templates) and `themes` can be
named, taken from `~/.pi/agent` (or `PI_CODING_AGENT_DIR`). Edit them on the
host and run `/reload` in pi. Extensions run inside the sandbox with the
agent's privileges, so ones that rely on host-only tools or paths will not
work there. The mount rules and caveats (read-only enforcement, symlinks,
recreating the sandbox) are the same as for Claude, see "Editing skills on the
host" below.

## Claude credentials

`claude-msb` authenticates with your Claude subscription, using a long-lived
token from `claude setup-token`. The token stays on the host and is handed to
`msb` as a secret for `api.anthropic.com`, so the sandbox only ever sees a
placeholder that `msb` substitutes on requests to that host.

- **First launch:** with no stored token the launcher offers to run
  `claude setup-token` (needs `claude` on the host; it opens a browser) and
  asks you to paste the token it prints (`sk-ant-...`, input hidden). Without
  host `claude`, create one on any machine with `claude setup-token`.
- **Where it is kept:** the macOS Keychain (service `claude-msb`), or on other
  systems `~/.config/claude-msb/oauth-token` (mode 600). To replace it, delete
  that entry and launch again:
  `security delete-generic-password -s claude-msb` (macOS) or remove the file.
- **Overrides:** `CLAUDE_MSB_OAUTH_TOKEN` uses a token for one run without
  storing it. `CLAUDE_MSB_SECRET_OPTS` changes the `msb` secret options (see
  `msb_agent_add_secret`).
- **Not supported:** API keys and Console accounts. Claude uses either the
  subscription token or Bedrock (below).

### Claude on Amazon Bedrock

Set `CLAUDE_MSB_BEDROCK=1` to use Bedrock instead of a subscription. It works
like `pi-msb`: a short-lived Bedrock API key is minted on the host from a
dedicated AWS profile (`uv` on the host signs it) and handed to `msb` as a
secret, so the sandbox only holds a placeholder. No subscription token is
asked for.

```
CLAUDE_MSB_BEDROCK=1 claude-msb
```

- **Profile and region:** `CLAUDE_MSB_AWS_PROFILE` (default: `PI_MSB_AWS_PROFILE`,
  else `pi-msb`, so an existing `pi-msb` profile works as is) and
  `CLAUDE_MSB_AWS_REGION` (default `ap-southeast-2`). The key expires after
  `CLAUDE_MSB_BEDROCK_TOKEN_EXPIRY` seconds (default 43200, the maximum).
- **Models:** Claude's built-in model IDs are for other regions, so the
  launcher sets `ANTHROPIC_MODEL` to `CLAUDE_MSB_BEDROCK_MODEL` (default
  `au.anthropic.claude-opus-5-5`; set it to an empty string to leave Claude's
  default). Background tasks use the main model unless
  `CLAUDE_MSB_BEDROCK_SMALL_MODEL` is set. `ANTHROPIC_DEFAULT_OPUS_MODEL`,
  `ANTHROPIC_DEFAULT_SONNET_MODEL`, `ANTHROPIC_DEFAULT_HAIKU_MODEL` and
  `ANTHROPIC_BEDROCK_REGION_PREFIX` are passed through from your environment,
  which you need for `/model` choices other than the main model.
- **Separate sandbox:** Bedrock mode uses its own sandbox (`claude-bedrock-<project>`)
  so subscription and Bedrock secrets never mix; installed packages are not
  shared between the two.
- **Network:** the key is substituted only on requests to
  `bedrock-runtime.<region>.amazonaws.com` and `bedrock.<region>.amazonaws.com`
  (Claude uses the latter for model checks), and both hosts are allowed.

Other behavior worth knowing: permission prompts are skipped
(`--dangerously-skip-permissions`; set `CLAUDE_MSB_SKIP_PERMISSIONS=0` to keep
them), telemetry and error reporting are disabled, and on each launch your
`~/.claude` `CLAUDE.md`, `settings.json`, `skills`, `agents`, `commands` and
`output-styles` are copied into the sandbox (`CLAUDE_MSB_SYNC` changes the
list). From `settings.json`, entries that run host commands (`hooks`,
`statusLine`, `apiKeyHelper`, ...) are dropped, and the file is not copied at
all if `jq` is missing on the host. Credentials, history and plugins are
never copied. The copy is redone on every launch, so host edits apply from the
next launch, files you delete on the host stay in the sandbox, and files that
exist on the host overwrite the sandbox's copy.

### Editing skills on the host: read-only mounts

To see host edits immediately, mount those directories read-only instead of
copying them (opt-in):

```
CLAUDE_MSB_MOUNT="skills agents commands" claude-msb
```

Only `skills`, `agents`, `commands` and `output-styles` can be named; they are
mounted from `~/.claude` and are no longer copied. Pi has the same option, see
"Pi skills, extensions and prompts" above.

- **Read-only is enforced by `msb` on the host**, so even root in the sandbox
  cannot change your files, and the agent cannot plant a skill that later runs
  or steers a session on your host. The agent can read what is in those
  directories (as it can with the copy), so keep secrets out of them.
- **Symlinks that leave the directory do not work.** `msb` blocks symlinks that
  point outside a mounted directory, so a skill that is a symlink to a shared
  skills repo is dangling in the sandbox. The launcher warns about these;
  keep that entry on the copy (the copy follows symlinks) or mount the real
  location.
- **Mounts are fixed when the sandbox is created.** Changing
  `CLAUDE_MSB_MOUNT` (or `PI_MSB_MOUNT`) for an existing sandbox is refused
  with a `msb rm <sandbox>` hint, in either direction. A real `~/.claude/skills`
  directory already inside the sandbox is left alone, with a warning.
- A running session may only pick up edits when it rescans, so start a new
  session after changing skills.

## Mounting other directories

To give the agent large reference data without copying it, or other
repositories to change alongside the project, list them in your project's
section of `~/.config/msb-agent/mounts` on the host:

```
# [main checkout of the project]  (~ is expanded)
[~/src/app]
# read-only at /workspace/reference-genomes
~/data/reference-genomes
# read-write at /workspace/shared-lib
../shared-lib:rw
# read-write at a chosen path, and read-only outside /workspace
../tools:/workspace/vendor/tools:rw
/Volumes/scratch/runs:/data/runs
```

Each line is `SRC[:TARGET][:ro|rw]` (`#` starts a comment line). The target
defaults to `/workspace/<name of SRC>` and the mode to `ro`, so writing is
always opted in. A relative `SRC` is relative to the section's checkout. A
linked worktree uses its main checkout's section. `MSB_AGENT_MOUNTS`
(whitespace separated, same syntax) adds entries for one launch. A section
can also be for a sub-directory of the checkout; see
[Working on part of a repository](#working-on-part-of-a-repository).

- **The list lives on the host only.** The file is never mounted, so nothing
  in the sandbox can read or change it. Entries that are or contain your home
  directory, credential directories (`~/.ssh`, `~/.aws`, `~/.config`,
  `~/.claude`, ...) or the project itself are refused.
- **Read-only is enforced by `msb` on the host**, as for skills above.
  Read-write entries can be changed by the agent, including a repository's
  `.git/hooks`, which then run on your host when you use git there. Treat them
  like the project checkout.
- **Targets inside the checkout** get an empty mount point directory in it on
  the host, which is also added to the repository's `.git/info/exclude`, so
  the agent does not commit the other tree into this one. A default target
  that the project already uses is refused; give a target instead.
- **Git works in a mounted repository**, including a linked worktree (its main
  repository's git data is also mounted at its host path). A submodule keeps
  its git data in its superproject, so git does not work in a mounted one;
  mount the superproject instead.
- **Mounts are fixed when the sandbox is created.** Changing the list for an
  existing sandbox is refused with a `msb rm <sandbox>` hint.
- Each worktree gets its own sandbox, and a read-write entry is shared by all
  of them, so agents in two worktrees can edit the same tree at once.
  `--gitlab-issue` only covers the project and its submodules, not mounted
  repositories.

## Extra groups

The sandbox user has your uid and your primary group (`id -g`) only. Files
that only a project group can read, which is common on shared HPC storage,
stay unreadable when mounted files show that group. This can be the real
group on a network drive, or the primary group from when the sandbox was
created. List the groups the agent needs in your project's section of
`~/.config/msb-agent/groups` on the host (same layout as the mounts file):

```
[~/src/app]
projectgroup
35841
```

Each line is a group name or GID that you are a member of on the host; others
are refused. Only the listed groups are added, not all of yours, so the
agent gets no more access than the project needs. `MSB_AGENT_GROUPS`
(whitespace separated) adds groups for one launch. Membership is updated on
every launch, so changing the list does not need a new sandbox; groups removed
from the list are removed from the sandbox user too.

## Working on part of a repository

The agent starts in the directory you launched from: launched in
`~/src/app/analysis`, it starts in `/workspace/analysis`, with the whole
repository still mounted at `/workspace`, and is told that is likely the part
you are working on.

To make a directory a sub-path the agent treats as its project, give it a
section of its own in `~/.config/msb-agent/mounts` or
`~/.config/msb-agent/groups` (an empty section will do):

```
[~/src/app]
~/data/reference-genomes

[~/src/app/analysis]
# read-only at /workspace/analysis/cohort
~/data/cohort
# read-write at /workspace/analysis/results, relative to the sub-path
../../results:rw
```

Launched in a sub-path, or anywhere below it:

- **The sub-path gets a sandbox of its own** (`<sandbox>--analysis`), so its
  mounts are fixed separately from the rest of the repository. Launching
  anywhere else in the repository uses the repository's sandbox as before.
- **Relative sources and default targets in a sub-path's section are relative
  to the sub-path**, and so are `MSB_AGENT_MOUNTS` entries. The repository's
  section applies too (its targets stay in `/workspace`), as do the sections
  of any sub-paths above it; groups from all of them are added.
- **The agent is told to treat the sub-path as its project**: its own
  `AGENTS.md`, `CLAUDE.md` and docs come first. It is a frame for the work, not
  a boundary: the whole repository is mounted, git and commits work as usual,
  and the agent may change files elsewhere when the task needs it.
- With `--worktree`, the agent starts in the same directory of the new
  worktree, and the worktree's sub-paths get their own sandboxes too
  (`<sandbox>-wt-<name>--analysis`); `--worktree-remove` offers to remove them.
- Setup scripts are the repository's, run from its top.

## Setup scripts

A sandbox starts from a stock image, and anything installed in it is lost
when it is recreated. To redo that setup automatically, commit a bash script
as `.msb-agent/setup.sh` in the project, and optionally keep a personal one
for every project in `~/.config/msb-agent/setup.sh` on the host:

```bash
set -euo pipefail
sudo apt-get update && sudo apt-get install -y openjdk-17-jdk-headless
curl -LsSf https://astral.sh/uv/install.sh | sh
```

- Both run before the agent starts, the personal one first, as the agent's
  user (with passwordless sudo, so use `sudo` for system packages) in the
  project directory, with a login shell.
- Each runs once per sandbox and again whenever its content changes, so make
  it safe to rerun.
- A failing script stops the launch and is retried on the next one.
- The scripts only run inside the VM, with the same access as the agent, so
  the project's script needs no approval even though the agent could change
  it in a commit. The agent is asked to suggest additions to it when it
  installs something a new sandbox would also need.
- In a linked worktree (see "Worktrees"), `.msb-agent/worktree-init.sh`
  from the worktree then runs the same way, but once per worktree: use it
  for what each new checkout needs (installing dependencies, generated
  files, local config). Files that are not committed can't be copied from
  the main checkout, which the sandbox can't see.

## Behind a TLS-intercepting network

If your network re-signs HTTPS with a company root (Zscaler and similar),
install that root on the host the normal way (device management, so it is in
the OS trust store). Then:

- **Inside the sandbox** this is already handled: sandboxes are created with
  `--trust-host-cas`, and the sandbox's proxy checks upstream certificates
  against the host's root store.
- **The base image pull** is done by `msb` on the host and needs the root in
  msb's own config: set `registries.ca_certs` in `~/.microsandbox/config.json`
  (see the microsandbox docs, "Configure company networking"). A cached image
  is not affected.
- **`uv` on the host** (screenshots, pi's Bedrock login) does not use the OS
  store by default; export `UV_NATIVE_TLS=1` or `SSL_CERT_FILE=<bundle>`.
- **The GitLab bridge** keeps `GIT_SSL_CAINFO`, `SSL_CERT_FILE`,
  `SSL_CERT_DIR` and the usual proxy variables (`HTTPS_PROXY`, `NO_PROXY`, ...)
  from your environment for its git calls, and your global git config is not
  read. For an intercepted GitLab host set `ca_file` on the instance (or export
  `SSL_CERT_FILE`) to a bundle containing the company root *and* the public
  roots: `ca_file` replaces the default trust, it does not add to it. On macOS:

  ```
  security find-certificate -a -p \
      /Library/Keychains/System.keychain \
      /System/Library/Keychains/SystemRootCertificates.keychain \
      > ~/.config/msb-agent/ca-bundle.pem
  ```

  An internal GitLab that the proxy does not inspect needs none of this.

## Launching inside a submodule

Running a wrapper from inside a submodule scopes the agent to that source
tree. A submodule's `.git` is a pointer into the superproject, so the sandbox
mounts just two things, keeping their positions below their nearest common
parent directory so every relative pointer (including nested submodules')
still resolves:

```
<superproject>/libs/a                -> /workspace/libs/a                  (working directory)
<superproject>/.git/modules/libs/a   -> /workspace/.git/modules/libs/a
```

The rest of the superproject is not visible. This also covers a superproject
that is a linked worktree. The layout is fixed when the sandbox is created
(recorded in the `msb-agent-layout` label), so a sandbox made for another
layout is refused with a hint to `msb rm` it.

## Worktrees

```
claude-msb --worktree feat-do-something --gitlab-issue 231
claude-msb --worktree-remove feat-do-something
```

`--worktree NAME` runs the agent in `<checkout>/.worktrees/NAME`, a git
worktree on branch `NAME` (or `--branch`), creating it first if needed,
so several agents can work on one project at once. Inside the sandbox it
is an ordinary checkout at `/workspace` with all its submodules.

- **It is what `git worktree add` would make.** A new branch starts at the
  current `HEAD` (or `--worktree-from REV`); an existing branch is checked
  out. Nothing is fetched. Run it from the main checkout or one of its
  worktrees, not from a submodule.
- **Submodules are worktrees too.** Each submodule initialised in the main
  checkout gets a worktree at its place in the new one, detached at the
  commit the superproject records (as `git submodule update` would), and
  so on for nested ones. They share the main checkout's objects, so only
  the files are copied. With `--gitlab-issue`, the `working_set` ones are
  then branched from their local default branch (git only lets one
  worktree have a branch checked out, so the default branch itself is
  never checked out there). A submodule whose recorded commit is missing
  locally, or whose git config has settings that run commands, is left
  empty with a warning.
- **Submodules can be read-only or left out** with a committed
  `.msb-agent/submodules`, read from the worktree, one `PATH MODE` per line
  (`PATH` may be a glob, `#` starts a comment; the first match wins):

  ```
  CXP/cxp.wiki   exclude
  camelpack      readonly
  ```

  `exclude` leaves the submodule uninitialised (an empty directory).
  `readonly` mounts it read-only from the main checkout as it is there,
  which is not necessarily the commit the worktree records, including its
  untracked and ignored files. Git in the sandbox can't work inside it
  (its git data stays out of the sandbox), so it is marked `skip-worktree`
  in the worktree's index and git elsewhere ignores it; `git submodule`
  commands fail for it. Builds that write into it fail too, so use
  `readonly` for submodules that are only read, such as documentation. A
  submodule that is already a worktree stays one, and the read-only set is
  fixed when the sandbox is created: after changing it, `msb rm` the
  worktree's sandbox.
- **The worktrees are locked** (`git worktree list` shows `locked`). The
  sandbox sees the worktree at `/workspace`, not at its host path, so git
  there would otherwise treat it as deleted and `git worktree prune` (or
  `gc`) would remove its metadata from the main repository.
- **`.worktrees/` is added to `.git/info/exclude`**, but tools that don't
  read git's ignore files will see the worktrees inside the checkout, and
  so does an agent in the main checkout's sandbox.
- **Each worktree has its own sandbox**, `<prefix><project>-wt-<NAME>`,
  created from scratch: mounts can only be set when a sandbox is created,
  and copying the main checkout's sandbox is slow and copies its whole
  disk. Put what it needs in the setup scripts (see "Setup scripts").
- **`--worktree-remove NAME`** removes the worktree and its submodule
  worktrees if none has changes or untracked files (`git worktree remove`
  refuses worktrees containing submodules), keeps the branches, and offers
  to remove the sandbox. Nothing is launched.
- Git hooks don't run while the worktrees are created: the `.git`
  directories are writable from sandboxes.

## GitLab integration

```
claude-msb --gitlab-issue 32          # or group/project#32, or an issue URL
pi-msb --gitlab-issue 32 --branch 32-reset-cache-dump
```

then prompt "Work on issue 32". The agent gets MCP tools (server
`msb-gitlab`) to read the issue, comment on it, see where its work stands,
submit merge requests, and read and comment on them. None takes a ticket,
project or branch argument, so the agent can only act on the issue you named
and one branch name; a repo is chosen only from the list built at startup. A
host process does the work, so the sandbox holds no GitLab credentials.

Images uploaded to the issue (screenshots in its description or comments)
are listed by `gitlab_get_issue` and fetched by number with
`gitlab_get_attachment`, which returns the image and saves a copy under
`.<tool>/gitlab-requests/attachments/`; `gitlab_get_merge_request` lists and
fetches a merge request's images the same way. On each request the bridge
rereads the issue (or merge request) and fetches only an upload its text
references, from its own project, through the uploads API (GitLab 17.4 or later). Links to other
projects' uploads or to other sites are listed but never fetched, and only
PNG, JPEG, GIF and WebP files up to 5 MB are returned.

### Submodules

The work can span the checkout and its (nested) submodules, all on the same
branch name, which is `--branch`, else the branch the checkout is already on,
else `<issue>-<title slug>` (`32-reset-cache-dump`). Before the sandbox
starts, the launcher creates that branch in each repo and, when the agent
ends, removes the ones that were never used and puts everything back as it
was. Only repos that end up with commits get a remote branch and a merge
request, and `gitlab_submit_merge_requests` handles all of them in one call.
Merge requests link to the issue ("Related to"), to each other, and, where
the agent reports a real functional dependency, "Requires <MR>: <reason>".

Commits that change a submodule pointer are refused: pointers are updated
after merge, not in merge requests.

How each repo is prepared at launch:

| State of the repo | What happens |
|---|---|
| on its default branch | branch from there |
| already on the session branch | continue |
| detached on the commit its parent records, project in `working_set` | fetch, check out and fast-forward the default branch, branch from it (in a linked worktree: branch from the local default branch, without fetching, see "Worktrees") |
| detached on the commit its parent records, not in `working_set` | skipped silently |
| anything else (other branch, detached elsewhere, uncommitted changes, local default branch ahead of origin, odd git config) | you are asked: check out and pull, skip, skip and don't ask again, or abort |

Without a terminal the launcher aborts on that last case; add
`--gitlab-skip-unprepared` to skip those repos instead. The fetch uses the
group token over HTTPS, never your SSH keys or the repo's own remote
configuration.

### Configuration

Instance, token and project mapping live on the host in
`~/.config/msb-agent/gitlab.json`, which the sandbox cannot see:

```json
{
  "instances": {
    "git.example.com": {
      "url": "https://git.example.com",
      "token_file": "~/.config/msb-agent/example.token",
      "ca_file": "/path/to/ca-bundle.pem",
      "gitlab_username": "jdoe"
    }
  },
  "repos": {
    "/path/to/checkout": {
      "instance": "git.example.com",
      "project": "group/app",
      "issue_project": "group/tracker",
      "working_set": ["group/ui-*", "group/api"],
      "submodules": {"libs/odd": "group/odd-name"}
    }
  }
}
```

- `token_file` (mode 600), `token_env` or `token_keychain` (macOS) supply the
  token. It needs the `api` and `write_repository` scopes and must reach every
  project involved, so use a group access token (Developer role) or a personal
  token. `url` defaults to `https://<instance name>`; `ca_file` is a
  complete CA bundle for internal or intercepted hosts (see above). Everything is assumed to live on one instance.
- `gitlab_username` is the GitLab user the sessions are with. Every comment
  and merge request description the agent posts ends with a footer naming them
  as a profile link (no @mention, so nobody is notified). Without it the
  token's own user is named, unless GitLab marks it a bot (group, project and
  service account tokens); then your git `user.name` is used, without a link.
  Set it whenever the token is not your own, for example a token of an agent
  account. `--gitlab-username` overrides it for one launch.
- `repos` is optional. An entry is keyed either by **project path** (or a glob)
  or by **checkout path**:
  - A project key such as `group/app` or `group/*` matches the project the
    checkout's `origin` remote points at, so the same config works on every
    machine and is the right choice for a file you share. An exact key beats a
    glob.
  - A key that starts with `/`, `~` or `.`, or contains `$VAR`, is a checkout
    path (`~` and variables are expanded). It matches that checkout or, for a
    linked worktree, its primary checkout, and wins over a project key.

  Without an entry the project comes from the `origin` remote (whose host must
  be a configured instance, which is also how the instance is chosen) and
  issues are looked up in the same project. `instance` and `project` inside an
  entry are only needed to override that. Submodule projects are worked out
  from their URLs (relative ones such as `../x.git` resolve against the
  parent's remote); `submodules` overrides that per path.
- `working_set` lists the projects or submodule paths (globs allowed, such
  as `group/ui-*` or `libs/*`) that are checked out to
  their default branch automatically when a submodule is detached, as after a
  fresh clone or in a new worktree. Without it, detached submodules are
  skipped. "Skip and don't ask again" answers are remembered in
  `~/.local/state/msb-agent/gitlab/`.

A submodule that cannot be prepared never blocks the session: if its GitLab
project cannot be found (for example a `.wiki` submodule or a stale URL), or
anything else goes wrong with it, the launcher prints a warning, leaves the repo
as it was and skips it. A clean submodule detached on its recorded commit that is
outside the `working_set` is skipped without asking GitLab anything, so it does
not need a valid project at all. Only a failure in the checkout itself is fatal.

Only submodules that are initialised at launch take part. Pushes never target
a default or protected branch, and are not forced unless the agent submits with
`rewrite` (for example after you ask it to restructure its commits). That
force-pushes with a lease on the commit the same session last pushed, so it can
only replace the agent's own push from this session and fails if anyone else
has pushed since. A branch pushed in an earlier session or by someone else is
never forced; force push it yourself if needed.

Example working configuration for VCGS repositories / projects. It uses no
machine-specific paths, so it can be shared as is (each person sets
`GITLAB_TOKEN`). Both `giphub` and `webservices` (launched on its own, as a
submodule) match the one `VCGS/CBU/*` entry:

```json
{
  "instances": {
    "git.vcgs.org.au": {
      "url": "https://git.vcgs.org.au",
      "token_env": "GITLAB_TOKEN"
    }
  },
  "repos": {
    "VCGS/CBU/*": {
      "issue_project": "VCGS/CBU/clinicalbioinformatics",
      "working_set" : [ "webservices", "gip", "webservices/ghm" ]
    }
  }
}
```
