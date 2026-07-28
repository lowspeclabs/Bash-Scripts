#!/usr/bin/env bash
set -Eeuo pipefail

PROGRAM_NAME="$(basename "$0")"
OFFICIAL_INSTALL_URL="https://opencode.ai/install"

AGENT_USER="ai-user"
AGENT_HOME=""
INSTALL_ROOT="/opt/opencode"
LOGIN_USER=""
VERSION=""
SOURCE_BINARY=""
NON_INTERACTIVE=false
ASSUME_YES=false
LAUNCHER_PATH="/usr/local/sbin/start-opencode-agent"
WRAPPER_PATH="/usr/local/bin/opencode"
SUDOERS_PATH="/etc/sudoers.d/opencode-agent"

TEMP_DIRS=()
BACKUPS=()

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
pass() { printf '\033[1;32m[PASS]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
    local path
    for path in "${TEMP_DIRS[@]:-}"; do
        if [[ -n "$path" ]]; then
            rm -rf -- "$path"
        fi
    done
    return 0
}
trap cleanup EXIT
trap 'die "Unexpected error on line $LINENO."' ERR

usage() {
    cat <<EOF
Usage: sudo $PROGRAM_NAME [options]

Interactive setup for a restricted OpenCode installation.

Options:
  --agent-user USER       Restricted account name (default: ai-user)
  --home PATH             Restricted account home/workspace
  --install-dir PATH      Protected OpenCode installation root
  --login-user USER       Existing normal user allowed to run the wrapper
  --version VERSION       Install a specific OpenCode version
  --source-binary PATH    Use a local OpenCode-compatible binary instead of downloading
  --launcher-path PATH    Advanced: launcher destination
  --wrapper-path PATH     Advanced: public wrapper destination
  --sudoers-path PATH     Advanced: sudoers fragment destination
  --non-interactive       Do not prompt; require needed values/options
  --yes                   Accept destructive/overwrite confirmations
  -h, --help              Show this help

Examples:
  sudo ./$PROGRAM_NAME

  sudo ./$PROGRAM_NAME \\
    --agent-user ai-user \\
    --home /home/ai-user \\
    --install-dir /opt/opencode \\
    --login-user stephen \\
    --non-interactive --yes
EOF
}

if ((EUID != 0)); then
    command -v sudo >/dev/null 2>&1 || {
        printf 'Run this script as root; sudo is not installed.\n' >&2
        exit 1
    }
    exec sudo -E bash "$0" "$@"
fi

while (($#)); do
    case "$1" in
        --agent-user)     AGENT_USER=${2:?Missing value for --agent-user}; shift 2 ;;
        --home)           AGENT_HOME=${2:?Missing value for --home}; shift 2 ;;
        --install-dir)    INSTALL_ROOT=${2:?Missing value for --install-dir}; shift 2 ;;
        --login-user)     LOGIN_USER=${2:?Missing value for --login-user}; shift 2 ;;
        --version)        VERSION=${2:?Missing value for --version}; shift 2 ;;
        --source-binary)  SOURCE_BINARY=${2:?Missing value for --source-binary}; shift 2 ;;
        --launcher-path)  LAUNCHER_PATH=${2:?Missing value for --launcher-path}; shift 2 ;;
        --wrapper-path)   WRAPPER_PATH=${2:?Missing value for --wrapper-path}; shift 2 ;;
        --sudoers-path)   SUDOERS_PATH=${2:?Missing value for --sudoers-path}; shift 2 ;;
        --non-interactive) NON_INTERACTIVE=true; shift ;;
        --yes)             ASSUME_YES=true; shift ;;
        -h|--help)         usage; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done


prompt_value() {
    local label=$1 default=$2 value
    if $NON_INTERACTIVE; then
        printf '%s' "$default"
        return
    fi
    read -r -p "$label [$default]: " value
    printf '%s' "${value:-$default}"
}

confirm() {
    local question=$1 default=${2:-N} answer
    if $ASSUME_YES; then
        return 0
    fi
    if $NON_INTERACTIVE; then
        [[ "$default" =~ ^[Yy]$ ]]
        return
    fi
    read -r -p "$question [$default]: " answer
    answer=${answer:-$default}
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

validate_username() {
    [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
        die "Invalid username '$1'. Use lowercase letters, digits, underscore, and hyphen."
}

validate_path() {
    local label=$1 path=$2
    [[ "$path" == /* ]] || die "$label must be an absolute path: $path"
    [[ "$path" =~ ^/[A-Za-z0-9._/+:-]+$ ]] ||
        die "$label contains unsupported characters. Avoid spaces, quotes, and shell metacharacters: $path"
    [[ "$path" != "/" ]] || die "$label cannot be /."
}

require_commands() {
    local missing=() cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    ((${#missing[@]} == 0)) || die "Missing required commands: ${missing[*]}"
}

backup_existing() {
    local path=$1 stamp backup
    [[ -e "$path" || -L "$path" ]] || return 0
    stamp=$(date +%Y%m%d-%H%M%S)
    backup="${path}.backup.${stamp}"
    warn "Existing path detected: $path"
    confirm "Move it to $backup?" Y || die "Refusing to overwrite $path."
    mv -- "$path" "$backup"
    BACKUPS+=("$backup")
    log "Backed up $path to $backup"
}

find_nologin() {
    local shell
    for shell in /usr/sbin/nologin /sbin/nologin /bin/false; do
        [[ -x "$shell" ]] && { printf '%s' "$shell"; return; }
    done
    die "Could not find nologin or false shell."
}

DEFAULT_LOGIN_USER=${SUDO_USER:-}
if [[ -z "$DEFAULT_LOGIN_USER" || "$DEFAULT_LOGIN_USER" == root ]]; then
    DEFAULT_LOGIN_USER=$(logname 2>/dev/null || true)
fi
if [[ "$DEFAULT_LOGIN_USER" == root ]]; then
    DEFAULT_LOGIN_USER=""
fi

AGENT_USER=$(prompt_value "Restricted OpenCode account" "$AGENT_USER")
AGENT_HOME=${AGENT_HOME:-/home/$AGENT_USER}
AGENT_HOME=$(prompt_value "OpenCode home and workspace" "$AGENT_HOME")
INSTALL_ROOT=$(prompt_value "Protected OpenCode install directory" "$INSTALL_ROOT")

if [[ -z "$LOGIN_USER" ]]; then
    if $NON_INTERACTIVE; then
        die "--login-user is required in non-interactive mode."
    fi
    while [[ -z "$LOGIN_USER" ]]; do
        LOGIN_USER=$(prompt_value "Normal login user allowed to start OpenCode" "$DEFAULT_LOGIN_USER")
    done
fi

validate_username "$AGENT_USER"
validate_username "$LOGIN_USER"
validate_path "OpenCode home" "$AGENT_HOME"
validate_path "Install directory" "$INSTALL_ROOT"
validate_path "Launcher path" "$LAUNCHER_PATH"
validate_path "Wrapper path" "$WRAPPER_PATH"
validate_path "Sudoers path" "$SUDOERS_PATH"

[[ "$AGENT_USER" != "$LOGIN_USER" ]] || die "Restricted user and login user must be different."
getent passwd "$LOGIN_USER" >/dev/null || die "Login user '$LOGIN_USER' does not exist."
[[ "$LOGIN_USER" != root ]] || die "Choose a non-root login user."

require_commands bash install getent groupadd useradd usermod passwd id chown chmod find runuser env sudo visudo readlink stat mktemp date
if [[ -z "$SOURCE_BINARY" ]]; then
    require_commands curl tar
else
    [[ -f "$SOURCE_BINARY" ]] || die "Local source binary not found: $SOURCE_BINARY"
fi

NOLOGIN_SHELL=$(find_nologin)
AGENT_BINARY="$INSTALL_ROOT/bin/opencode"
AGENT_GROUP="$AGENT_USER"

cat <<EOF

Restricted OpenCode configuration
---------------------------------
Agent account : $AGENT_USER
Agent home    : $AGENT_HOME
Install root  : $INSTALL_ROOT
Binary        : $AGENT_BINARY
Login user    : $LOGIN_USER
Launcher      : $LAUNCHER_PATH
Wrapper       : $WRAPPER_PATH
Sudoers file  : $SUDOERS_PATH
Install source: ${SOURCE_BINARY:-official OpenCode installer}
Version       : ${VERSION:-latest}
EOF

confirm "Apply this configuration?" Y || die "Cancelled."

log "Creating or normalizing the restricted account"
if ! getent group "$AGENT_GROUP" >/dev/null; then
    groupadd --system "$AGENT_GROUP"
fi

if getent passwd "$AGENT_USER" >/dev/null; then
    current_home=$(getent passwd "$AGENT_USER" | cut -d: -f6)
    if [[ "$current_home" != "$AGENT_HOME" ]]; then
        warn "$AGENT_USER currently uses home $current_home"
        confirm "Move/update its home to $AGENT_HOME?" Y || die "Account home does not match."
        if [[ -e "$AGENT_HOME" ]]; then
            usermod --home "$AGENT_HOME" "$AGENT_USER"
        else
            usermod --home "$AGENT_HOME" --move-home "$AGENT_USER"
        fi
    fi
    usermod --shell "$NOLOGIN_SHELL" "$AGENT_USER"
else
    useradd \
        --system \
        --gid "$AGENT_GROUP" \
        --create-home \
        --home-dir "$AGENT_HOME" \
        --shell "$NOLOGIN_SHELL" \
        "$AGENT_USER"
fi
passwd --lock "$AGENT_USER" >/dev/null 2>&1 || true
AGENT_GROUP=$(id -gn "$AGENT_USER")

if id -nG "$LOGIN_USER" | tr ' ' '\n' | grep -Fxq "$AGENT_GROUP"; then
    die "Login user '$LOGIN_USER' belongs to restricted group '$AGENT_GROUP'. Remove that membership first."
fi

log "Preparing the home/workspace and OpenCode state directories"
install -d -o "$AGENT_USER" -g "$AGENT_GROUP" -m 0700 "$AGENT_HOME"
if find "$AGENT_HOME" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then
    confirm "Recursively assign $AGENT_HOME to $AGENT_USER:$AGENT_GROUP?" Y || die "Home ownership was not updated."
fi
chown -R "$AGENT_USER:$AGENT_GROUP" "$AGENT_HOME"
chmod 0700 "$AGENT_HOME"
install -d -o "$AGENT_USER" -g "$AGENT_GROUP" -m 0700 \
    "$AGENT_HOME/.config/opencode" \
    "$AGENT_HOME/.local/share/opencode" \
    "$AGENT_HOME/.cache"

log "Installing OpenCode into a temporary staging home"
STAGING=$(mktemp -d /tmp/opencode-stage.XXXXXX)
TEMP_DIRS+=("$STAGING")
install -d -m 0700 "$STAGING/home"

if [[ -n "$SOURCE_BINARY" ]]; then
    STAGED_BINARY="$SOURCE_BINARY"
else
    curl -fsSL "$OFFICIAL_INSTALL_URL" -o "$STAGING/install-opencode.sh"
    chmod 0700 "$STAGING/install-opencode.sh"
    install -d -m 0700 "$STAGING/tools"
    cat > "$STAGING/tools/opencode" <<'FAKE_EXISTING'
#!/bin/sh
printf '%s\n' 'not-installed-in-staging'
FAKE_EXISTING
    chmod 0700 "$STAGING/tools/opencode"
    install_args=(--no-modify-path)
    [[ -n "$VERSION" ]] && install_args+=(--version "$VERSION")
    HOME="$STAGING/home" SHELL=/bin/bash PATH="$STAGING/tools:$PATH" \
        bash "$STAGING/install-opencode.sh" "${install_args[@]}"
    STAGED_BINARY="$STAGING/home/.opencode/bin/opencode"
fi

[[ -f "$STAGED_BINARY" ]] || die "The staged OpenCode binary was not created: $STAGED_BINARY"

log "Protecting the OpenCode installation"
install -d -o root -g "$AGENT_GROUP" -m 0750 "$INSTALL_ROOT" "$INSTALL_ROOT/bin"
install -o root -g "$AGENT_GROUP" -m 0750 "$STAGED_BINARY" "$AGENT_BINARY"
chown root:"$AGENT_GROUP" "$INSTALL_ROOT" "$INSTALL_ROOT/bin" "$AGENT_BINARY"
chmod 0750 "$INSTALL_ROOT" "$INSTALL_ROOT/bin" "$AGENT_BINARY"

backup_existing "$LAUNCHER_PATH"
install -d -o root -g root -m 0755 "$(dirname "$LAUNCHER_PATH")"
cat > "$LAUNCHER_PATH" <<EOF
#!/usr/bin/env bash
set -euo pipefail
umask 077

WORKSPACE='$AGENT_HOME'
OPENCODE_BINARY='$AGENT_BINARY'
MODE="\${1:-run}"

case "\$MODE" in
    run|"") ;;
    --self-test) ;;
    *)
        echo "Usage: \$0 [--self-test]" >&2
        exit 2
        ;;
esac

[[ -d "\$WORKSPACE" ]] || {
    echo "Denied: workspace does not exist: \$WORKSPACE" >&2
    exit 1
}

[[ -x "\$OPENCODE_BINARY" ]] || {
    echo "Denied: OpenCode binary is not executable: \$OPENCODE_BINARY" >&2
    exit 1
}

cd -- "\$WORKSPACE"

COMMON_ENV=(
    HOME='$AGENT_HOME'
    USER='$AGENT_USER'
    LOGNAME='$AGENT_USER'
    SHELL=/bin/bash
    PATH='$INSTALL_ROOT/bin:/usr/local/bin:/usr/bin:/bin'
    TERM="\${TERM:-xterm-256color}"
    LANG="\${LANG:-C.UTF-8}"
    PWD='$AGENT_HOME'
    XDG_CONFIG_HOME='$AGENT_HOME/.config'
    XDG_DATA_HOME='$AGENT_HOME/.local/share'
    XDG_CACHE_HOME='$AGENT_HOME/.cache'
)

if [[ "\$MODE" == --self-test ]]; then
    exec /usr/sbin/runuser \
        -u '$AGENT_USER' \
        -g '$AGENT_GROUP' \
        -- \
        /usr/bin/env -i "\${COMMON_ENV[@]}" AGENT_BINARY="\$OPENCODE_BINARY" \
        /bin/sh -c '
            printf "user=%s\\n" "\$(id -un)"
            printf "uid=%s\\n" "\$(id -u)"
            printf "home=%s\\n" "\$HOME"
            printf "pwd=%s\\n" "\$PWD"
            printf "binary="
            exec "$AGENT_BINARY" --version
        '
fi

exec /usr/sbin/runuser \
    -u '$AGENT_USER' \
    -g '$AGENT_GROUP' \
    -- \
    /usr/bin/env -i "\${COMMON_ENV[@]}" \
    "\$OPENCODE_BINARY"
EOF
chown root:root "$LAUNCHER_PATH"
chmod 0755 "$LAUNCHER_PATH"

backup_existing "$WRAPPER_PATH"
install -d -o root -g root -m 0755 "$(dirname "$WRAPPER_PATH")"
cat > "$WRAPPER_PATH" <<EOF
#!/bin/sh
set -eu

case "\${1:-}" in
    "")
        exec sudo '$LAUNCHER_PATH'
        ;;
    --self-test)
        [ "\$#" -eq 1 ] || {
            echo "Usage: opencode [--self-test]" >&2
            exit 2
        }
        exec sudo '$LAUNCHER_PATH' --self-test
        ;;
    *)
        echo "This restricted wrapper accepts no OpenCode arguments." >&2
        echo "Run 'opencode' to start in $AGENT_HOME." >&2
        exit 2
        ;;
esac
EOF
chown root:root "$WRAPPER_PATH"
chmod 0755 "$WRAPPER_PATH"

backup_existing "$SUDOERS_PATH"
install -d -o root -g root -m 0755 "$(dirname "$SUDOERS_PATH")"
printf '%s ALL=(root) NOPASSWD: %s\n' "$LOGIN_USER" "$LAUNCHER_PATH" > "$SUDOERS_PATH"
chown root:root "$SUDOERS_PATH"
chmod 0440 "$SUDOERS_PATH"
visudo -cf "$SUDOERS_PATH" >/dev/null

log "Running access and identity tests"
TEST_FAILURES=0

run_test() {
    local description=$1
    shift
    if "$@"; then
        pass "$description"
    else
        warn "$description"
        TEST_FAILURES=$((TEST_FAILURES + 1))
    fi
}

run_test "Restricted account has a non-login shell" \
    bash -c '[[ "$(getent passwd "$1" | cut -d: -f7)" == "$2" ]]' _ "$AGENT_USER" "$NOLOGIN_SHELL"

run_test "OpenCode installation is root-owned" \
    bash -c '[[ "$(stat -c %U:%G "$1")" == "root:$2" ]]' _ "$AGENT_BINARY" "$AGENT_GROUP"

run_test "OpenCode binary mode is 0750" \
    bash -c '[[ "$(stat -c %a "$1")" == 750 ]]' _ "$AGENT_BINARY"

run_test "Restricted account can execute OpenCode" \
    runuser -u "$AGENT_USER" -g "$AGENT_GROUP" -- \
        env -i HOME="$AGENT_HOME" PATH="$INSTALL_ROOT/bin:/usr/bin:/bin" \
        "$AGENT_BINARY" --version

if runuser -u "$LOGIN_USER" -- "$AGENT_BINARY" --version >/dev/null 2>&1; then
    warn "Normal login user can execute the protected OpenCode binary"
    TEST_FAILURES=$((TEST_FAILURES + 1))
else
    pass "Normal login user cannot execute the protected OpenCode binary"
fi

run_test "Restricted account can write inside its home/workspace" \
    runuser -u "$AGENT_USER" -g "$AGENT_GROUP" -- \
        /bin/sh -c 'f="$1/.opencode-write-test"; : > "$f" && rm -f "$f"' _ "$AGENT_HOME"

DENY_FILE=$(mktemp /root/opencode-deny-test.XXXXXX)
chmod 0600 "$DENY_FILE"
printf 'restricted\n' > "$DENY_FILE"
if runuser -u "$AGENT_USER" -g "$AGENT_GROUP" -- test -r "$DENY_FILE"; then
    warn "Restricted account could read a root-only test file"
    TEST_FAILURES=$((TEST_FAILURES + 1))
else
    pass "Restricted account cannot read a root-only test file"
fi
rm -f "$DENY_FILE"

run_test "Root-owned launcher starts OpenCode as $AGENT_USER" \
    "$LAUNCHER_PATH" --self-test

run_test "Normal login user can use the approved wrapper" \
    runuser -u "$LOGIN_USER" -- env PATH="$(dirname "$WRAPPER_PATH"):/usr/local/bin:/usr/bin:/bin" \
        "$WRAPPER_PATH" --self-test

LOGIN_HOME=$(getent passwd "$LOGIN_USER" | cut -d: -f6)
if [[ -n "$LOGIN_HOME" && -d "$LOGIN_HOME" ]]; then
    mapfile -t competing < <(find "$LOGIN_HOME" -xdev -maxdepth 5 -type f -name opencode -perm /111 2>/dev/null || true)
    if ((${#competing[@]})); then
        warn "Competing executable(s) named opencode were found under $LOGIN_HOME:"
        printf '  %s\n' "${competing[@]}" >&2
        warn "Quarantine or remove these separately if you need strict command-path enforcement."
    else
        pass "No competing executable named opencode found under the login user's home"
    fi
fi

printf '\nInstallation summary\n--------------------\n'
printf 'Start OpenCode: %s\n' "$WRAPPER_PATH"
printf 'Workspace:      %s\n' "$AGENT_HOME"
printf 'Protected bin:  %s\n' "$AGENT_BINARY"
printf 'Launcher:       %s\n' "$LAUNCHER_PATH"
printf 'Sudoers:        %s\n' "$SUDOERS_PATH"
printf 'Backups:        %s\n' "${BACKUPS[*]:-none}"

if ((TEST_FAILURES)); then
    die "$TEST_FAILURES validation test(s) failed. Review the warnings above."
fi

pass "All validation tests passed. Run '$WRAPPER_PATH' as $LOGIN_USER to start OpenCode."
