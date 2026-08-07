#!/usr/bin/env bash
# linux-ad-join-tui-v8-nav-review.sh
# Join Ubuntu/Debian/RHEL/CentOS/Alma/Arch-like Linux hosts to Microsoft Active Directory.
# Primary path: realmd + SSSD. Fallback path: adcli + hand-written SSSD config.
# Supports either SID-derived IDs or AD-provided uidNumber/gidNumber values.
# Optionally configures OpenSSH for SSSD/PAM password login and Kerberos GSSAPI SSO.

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_NAME="$(basename "$0")"
LOG_FILE="/var/log/linux-ad-join.log"
BACKUP_DIR="/var/backups/linux-ad-join-$(date +%Y%m%d-%H%M%S)"

AUTO=0
DRY_RUN=0
FORCE=0
INSTALL_DEPS=1
CONFIGURE_DNS=0
CONFIGURE_NTP=0
CREATE_HOME_DIRS=1
AUTO_REBOOT=0
NO_REBOOT=0
PERMIT_ALL=1
USE_FQDN_NAMES=1
DYN_DNS=1
METHOD="realmd" # realmd|adcli|auto
ID_MAPPING_MODE="ad" # sid=derive IDs from objectSID; ad=read uidNumber/gidNumber
EXPECT_UID=""
EXPECT_GID=""
CONFIGURE_SSH=0
SSH_PASSWORD_AUTH=1
CLEANUP_STALE_STATE=0
NO_CLEANUP_PROMPT=0
NO_CONTAINER_PROMPT=0

DOMAIN=""
REALM=""
JOIN_USER=""
JOIN_PASSWORD=""
PASSWORD_ENV=""
PASSWORD_FILE=""
PASSWORD_STDIN=0
COMPUTER_OU=""
COMPUTER_NAME=""
HOSTNAME_TARGET=""
DNS_SERVERS=""
NTP_SERVERS=""
ACCESS_GROUP=""
SUDO_GROUP=""
TEST_USER=""

VIRT_TYPE=""
IS_CONTAINER=0
IS_LXC=0

OS_ID=""
OS_LIKE=""
PKG_MANAGER=""
CHRONY_SERVICE=""
SSSD_DOMAIN_SECTION=""
JOIN_METHOD_USED=""
SSSD_ID_MAPPING_CHANGED=0
REBOOT_RECOMMENDED=0
WARNINGS=0
FAILURES=0

RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; BLUE=$'\033[34m'; BOLD=$'\033[1m'; RESET=$'\033[0m'

usage() {
  cat <<USAGE
${SCRIPT_NAME} - Linux Active Directory join wizard (v8 navigation/review + POSIX-ID + Kerberos-SSH)

Interactive TUI/wizard:
  sudo ./${SCRIPT_NAME}

Auto mode example, safer password via env:
  sudo AD_JOIN_PASSWORD='SecretPassword' ./${SCRIPT_NAME} --auto \\
    --domain corp.example.com --user linux-joiner --password-env AD_JOIN_PASSWORD \\
    --computer-ou 'OU=LinuxServers,DC=corp,DC=example,DC=com' \\
    --hostname host01.corp.example.com --dns 10.0.0.10,10.0.0.11 --configure-dns \\
    --access-group 'Linux SSH Users' --auto-reboot

Auto mode options:
  --auto                         Non-interactive execution; domain/user/password required
  --domain DOMAIN                AD DNS domain, for example corp.example.com
  --realm REALM                  Kerberos realm; interactive default derives from DOMAIN; normalized uppercase internally
  --user USER                    AD join account. Alias: --join-user
  --password PASS                Join password. Avoid when possible; visible in shell history/processes
  --password-env ENVVAR          Read join password from environment variable
  --password-file FILE           Read join password from a root-readable file
  --password-stdin               Read join password from stdin
  --computer-ou DN               Target OU DN for computer object
  --computer-name NAME           AD computer object name, usually short hostname
  --hostname FQDN                Set system hostname before joining
  --dns IP[,IP]                  DNS servers, normally AD DC DNS IPs
  --configure-dns                Apply DNS changes when --dns is supplied
  --ntp SERVER[,SERVER]          Configure chrony NTP sources, normally DCs or domain DNS name
  --access-group GROUP           Restrict login to this AD group
  --permit-all                   Permit all AD users; default unless --access-group is supplied
  --sudo-group GROUP             Add AD group to sudoers.d; optional and off by default
  --id-mapping sid|ad            sid: derive IDs from objectSID; ad: use AD uidNumber/gidNumber
  --ad-posix-ids                 Alias for --id-mapping ad
  --sid-id-mapping              Alias for --id-mapping sid
  --expect-uid NUMBER            Require --test-user to resolve to this UID
  --expect-gid NUMBER            Require --test-user to resolve to this primary GID
  --use-fqdn-names               Require user@domain logins; default behavior
  --short-names                  Allow short-name logins
  --configure-ssh                Configure OpenSSH for PAM/SSSD and Kerberos GSSAPI
  --no-configure-ssh             Do not alter OpenSSH configuration; default in auto mode
  --ssh-password-auth            Enable SSH password auth for initial AD login testing
  --no-ssh-password-auth         Disable SSH password auth; GSSAPI/public-key remain available
  --no-create-home-dirs          Do not enable PAM/oddjob home-directory creation
  --no-install                   Do not install dependencies
  --method realmd|adcli|auto     Join method; default realmd. auto falls back to adcli
  --disable-dynamic-dns          Set dyndns_update = False in SSSD
  --cleanup-stale-state          Auto-clean local stale AD/Kerberos/SSSD state before join
  --no-cleanup-prompt            Do not prompt for stale-state cleanup in interactive mode
  --no-container-prompt          Do not prompt when LXC/container is detected; warn and continue
  --force                        Continue despite preflight warnings/failures where possible
  --dry-run                      Print actions without changing the system
  --auto-reboot                  Reboot automatically if this script recommends/OS requires it
  --no-reboot                    Never reboot automatically or prompt for reboot
  --test-user USER               User to test with getent/id after join
  -h, --help                     Show this help

Notes:
  * DNS must resolve _ldap._tcp.DOMAIN and _kerberos._tcp.DOMAIN SRV records.
  * Kerberos is time-sensitive; keep host time close to domain controller time.
  * With --id-mapping ad, every Linux-enabled AD user needs uidNumber and gidNumber,
    and every referenced primary/access/sudo group needs a unique gidNumber.
  * Changing ID mapping after files exist changes numeric ownership. Plan and migrate ownership first.
  * Kerberos SSH must use the host FQDN matching host/FQDN@REALM in /etc/krb5.keytab.
  * LXC/systemd containers are supported with warnings, but the join applies only to the container.
  * Passwords are never logged, but --password can still leak via shell history/process listing.
USAGE
}

log() {
  local msg="$*"
  printf '[%s] %s\n' "$(date '+%F %T')" "$msg" | tee -a "$LOG_FILE" >&2
}

info() { printf '%s[INFO]%s %s\n' "$BLUE" "$RESET" "$*" | tee -a "$LOG_FILE" >&2; }
ok() { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*" | tee -a "$LOG_FILE" >&2; }
warn() { WARNINGS=$((WARNINGS+1)); printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*" | tee -a "$LOG_FILE" >&2; }
fail() { FAILURES=$((FAILURES+1)); printf '%s[FAIL]%s %s\n' "$RED" "$RESET" "$*" | tee -a "$LOG_FILE" >&2; }
die() { printf '%s[STOP]%s %s\n' "$RED" "$RESET" "$*" | tee -a "$LOG_FILE" >&2; exit 1; }

redact_cmd() {
  printf '%q ' "$@" | sed -E 's/(--password=)[^ ]+/\1REDACTED/g; s/(--password-file=)[^ ]+/\1REDACTED/g; s/(--password-env=)[^ ]+/\1REDACTED/g'
}

run_cmd() {
  local rc
  info "Running: $(redact_cmd "$@")"
  if (( DRY_RUN )); then
    return 0
  fi
  set +e
  "$@" 2>&1 | tee -a "$LOG_FILE" >&2
  rc=${PIPESTATUS[0]}
  set -e
  if (( rc != 0 )); then
    log_file_only "[ERROR][COMMAND] Exit ${rc}: $(redact_cmd "$@")"
  fi
  return "$rc"
}

run_shell() {
  local desc="$1" rc
  shift
  info "Running: ${desc}"
  if (( DRY_RUN )); then
    printf 'DRY-RUN shell: %s\n' "$*" | tee -a "$LOG_FILE" >&2
    return 0
  fi
  set +e
  bash -c "$*" 2>&1 | tee -a "$LOG_FILE" >&2
  rc=${PIPESTATUS[0]}
  set -e
  if (( rc != 0 )); then
    log_file_only "[ERROR][SHELL] Exit ${rc}: ${desc}"
  fi
  return "$rc"
}

run_stdin_secret_cmd() {
  local secret="$1" label="$2" rc
  shift 2
  info "Running sensitive command: ${label}: $(redact_cmd "$@")"
  if (( DRY_RUN )); then
    info "Would run sensitive command: ${label}: $(redact_cmd "$@")"
    return 0
  fi
  set +e
  printf '%s\n' "$secret" | "$@" 2>&1 | tee -a "$LOG_FILE" >&2
  rc=${PIPESTATUS[1]}
  set -e
  if (( rc != 0 )); then
    log_file_only "[ERROR][${label}] Exit ${rc}: $(redact_cmd "$@")"
  fi
  return "$rc"
}

command_exists() { command -v "$1" >/dev/null 2>&1; }


log_file_only() {
  local msg="$*"
  printf '[%s] %s\n' "$(date '+%F %T')" "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

diag_section() {
  local section="$1" title="${2:-}"
  log_file_only "===== [DIAG][${section}] ${title} ====="
}

diag_line() {
  local section="$1" msg="${2:-}"
  log_file_only "[DIAG][${section}] ${msg}"
}

diag_multiline() {
  local section="$1" line
  while IFS= read -r line; do
    diag_line "$section" "$line"
  done
}

diag_cmd() {
  local section="$1" desc="$2" output rc
  shift 2
  diag_section "$section" "$desc"
  diag_line "$section" "COMMAND: $(redact_cmd "$@")"
  set +e
  output="$({ "$@"; } 2>&1)"
  rc=$?
  set -e
  if [[ -n "$output" ]]; then
    printf '%s\n' "$output" | diag_multiline "$section"
  else
    diag_line "$section" "<no output>"
  fi
  diag_line "$section" "EXIT_CODE: $rc"
  return 0
}

diag_shell() {
  local section="$1" desc="$2" script="$3" output rc
  diag_section "$section" "$desc"
  diag_line "$section" "COMMAND: bash -lc $(printf '%q' "$script")"
  set +e
  output="$(bash -lc "$script" 2>&1)"
  rc=$?
  set -e
  if [[ -n "$output" ]]; then
    printf '%s\n' "$output" | diag_multiline "$section"
  else
    diag_line "$section" "<no output>"
  fi
  diag_line "$section" "EXIT_CODE: $rc"
  return 0
}

diag_cmd_if_exists() {
  local section="$1" desc="$2" cmd="$3"
  shift 3
  if command_exists "$cmd"; then
    diag_cmd "$section" "$desc" "$cmd" "$@"
  else
    diag_section "$section" "$desc"
    diag_line "$section" "SKIP: command not found: $cmd"
  fi
}

diag_file() {
  local section="$1" file="$2"
  diag_section "$section" "File: $file"
  if [[ -r "$file" ]]; then
    sed -E 's/(password|passwd|secret|token|keytab)[[:space:]]*=.*/\1 = REDACTED/I' "$file" | diag_multiline "$section"
  else
    diag_line "$section" "SKIP: file not readable or not present: $file"
  fi
}

diag_required_commands() {
  local section="COMMANDS" c
  diag_section "$section" "Required command availability"
  for c in realm adcli sssd sssctl kinit klist kvno getent id dig host resolvectl timedatectl chronyc systemctl journalctl pam-auth-update authselect oddjobd nmcli hostname hostnamectl ip ssh sshd visudo; do
    if command_exists "$c"; then
      diag_line "$section" "FOUND: $c -> $(command -v "$c" 2>/dev/null)"
    else
      diag_line "$section" "MISSING: $c"
    fi
  done
}

diag_os_host_network() {
  diag_section "OS_HOST" "Operating system, hostname, and network baseline"
  diag_line "OS_HOST" "SCRIPT_NAME=${SCRIPT_NAME}"
  diag_line "OS_HOST" "LOG_FILE=${LOG_FILE}"
  diag_line "OS_HOST" "BACKUP_DIR=${BACKUP_DIR}"
  diag_line "OS_HOST" "OS_ID=${OS_ID:-unknown}"
  diag_line "OS_HOST" "OS_LIKE=${OS_LIKE:-unknown}"
  diag_line "OS_HOST" "PKG_MANAGER=${PKG_MANAGER:-unknown}"
  diag_line "OS_HOST" "CHRONY_SERVICE=${CHRONY_SERVICE:-unknown}"
  diag_line "OS_HOST" "DOMAIN=${DOMAIN:-unset}"
  diag_line "OS_HOST" "REALM=${REALM:-unset}"
  diag_line "OS_HOST" "JOIN_USER=${JOIN_USER:-unset}"
  diag_line "OS_HOST" "COMPUTER_NAME=${COMPUTER_NAME:-unset}"
  diag_line "OS_HOST" "HOSTNAME_TARGET=${HOSTNAME_TARGET:-unchanged}"
  diag_line "OS_HOST" "DNS_SERVERS=${DNS_SERVERS:-current-system-dns-only}"
  diag_line "OS_HOST" "CONFIGURE_DNS=${CONFIGURE_DNS} CONFIGURE_NTP=${CONFIGURE_NTP} CREATE_HOME_DIRS=${CREATE_HOME_DIRS} USE_FQDN_NAMES=${USE_FQDN_NAMES} PERMIT_ALL=${PERMIT_ALL} METHOD=${METHOD} JOIN_METHOD_USED=${JOIN_METHOD_USED:-unset}"
  diag_line "OS_HOST" "ID_MAPPING_MODE=${ID_MAPPING_MODE} EXPECT_UID=${EXPECT_UID:-unset} EXPECT_GID=${EXPECT_GID:-unset} CONFIGURE_SSH=${CONFIGURE_SSH} SSH_PASSWORD_AUTH=${SSH_PASSWORD_AUTH}"
  diag_cmd_if_exists "OS_HOST" "date -u" date -u
  diag_cmd_if_exists "OS_HOST" "uname -a" uname -a
  diag_cmd_if_exists "OS_HOST" "hostname" hostname
  diag_cmd_if_exists "OS_HOST" "hostname -f" hostname -f
  diag_cmd_if_exists "OS_HOST" "hostnamectl" hostnamectl
  diag_file "OS_HOST" "/etc/os-release"
  diag_file "OS_HOST" "/etc/hostname"
  diag_file "OS_HOST" "/etc/hosts"
  diag_cmd_if_exists "NETWORK" "IP addresses" ip addr show
  diag_cmd_if_exists "NETWORK" "IP routes" ip route show
}

diag_dns() {
  local ldap="_ldap._tcp.${DOMAIN}" krb="_kerberos._tcp.${DOMAIN}" record target
  diag_section "DNS" "Resolver configuration and AD SRV checks"
  if [[ -z "$DOMAIN" ]]; then
    diag_line "DNS" "SKIP: DOMAIN is empty."
    return 0
  fi
  diag_file "DNS" "/etc/resolv.conf"
  diag_cmd_if_exists "DNS" "resolvectl status" resolvectl status
  diag_cmd_if_exists "DNS" "resolvectl dns" resolvectl dns
  diag_cmd_if_exists "DNS" "resolvectl domain" resolvectl domain
  diag_cmd_if_exists "DNS" "NetworkManager active DNS" nmcli dev show
  diag_cmd_if_exists "DNS" "getent hosts domain" getent hosts "$DOMAIN"
  if command_exists dig; then
    diag_cmd "DNS" "dig AD domain NS" dig +nocmd "$DOMAIN" NS +noall +answer
    diag_cmd "DNS" "dig AD domain SOA" dig +nocmd "$DOMAIN" SOA +noall +answer
    diag_cmd "DNS" "dig LDAP SRV $ldap" dig +short SRV "$ldap"
    diag_cmd "DNS" "dig Kerberos SRV $krb" dig +short SRV "$krb"
    for record in "$ldap" "$krb"; do
      while IFS= read -r target; do
        [[ -n "$target" ]] || continue
        target="${target%.}"
        diag_cmd "DNS" "dig A for SRV target $target" dig +short A "$target"
        diag_cmd "DNS" "dig AAAA for SRV target $target" dig +short AAAA "$target"
      done < <(dig +short SRV "$record" 2>/dev/null | awk '{print $4}')
    done
  elif command_exists host; then
    diag_cmd "DNS" "host LDAP SRV $ldap" host -t SRV "$ldap"
    diag_cmd "DNS" "host Kerberos SRV $krb" host -t SRV "$krb"
  else
    diag_line "DNS" "SKIP: neither dig nor host is available."
  fi
}

diag_time_sync() {
  diag_section "TIME_SYNC" "Clock and NTP/chrony state"
  diag_cmd_if_exists "TIME_SYNC" "date local" date
  diag_cmd_if_exists "TIME_SYNC" "date UTC" date -u
  diag_cmd_if_exists "TIME_SYNC" "timedatectl status" timedatectl status
  diag_cmd_if_exists "TIME_SYNC" "chronyc tracking" chronyc tracking
  diag_cmd_if_exists "TIME_SYNC" "chronyc sources -v" chronyc sources -v
  diag_cmd_if_exists "TIME_SYNC" "chronyc activity" chronyc activity
  diag_cmd_if_exists "TIME_SYNC" "hwclock --show" hwclock --show
  [[ -n "$CHRONY_SERVICE" ]] && diag_cmd_if_exists "TIME_SYNC" "systemctl status $CHRONY_SERVICE" systemctl status "$CHRONY_SERVICE" --no-pager -l
}


diag_lxc_environment() {
  diag_section "LXC_ENV" "Virtualization/container, systemd, DBus, and Proxmox-LXC limitations"
  diag_line "LXC_ENV" "IS_CONTAINER=${IS_CONTAINER} IS_LXC=${IS_LXC} VIRT_TYPE=${VIRT_TYPE:-unknown}"
  diag_line "LXC_ENV" "Important: if this is LXC, this script joins the LXC guest/container only, not the Proxmox host."
  diag_line "LXC_ENV" "Important: LXC guests usually inherit the host kernel clock. NTP inactive inside the container can be normal; verify/fix time on the Proxmox host."
  diag_line "LXC_ENV" "Recommended Proxmox-side settings: pct set <CTID> --hostname <name>; pct set <CTID> --nameserver <AD_DNS_IP>; pct set <CTID> --searchdomain ${DOMAIN:-ad.example.com}"
  diag_cmd_if_exists "LXC_ENV" "systemd-detect-virt" systemd-detect-virt
  diag_cmd_if_exists "LXC_ENV" "systemd-detect-virt --container" systemd-detect-virt --container
  diag_cmd_if_exists "LXC_ENV" "systemd-detect-virt --vm" systemd-detect-virt --vm
  diag_cmd_if_exists "LXC_ENV" "PID 1 command" ps -p 1 -o pid=,comm=,args=
  diag_cmd_if_exists "LXC_ENV" "systemctl is-system-running" systemctl is-system-running
  diag_cmd_if_exists "LXC_ENV" "systemctl list failed units" systemctl --failed --no-pager -l
  diag_cmd_if_exists "LXC_ENV" "systemctl status dbus" systemctl status dbus --no-pager -l
  diag_cmd_if_exists "LXC_ENV" "systemctl status realmd" systemctl status realmd --no-pager -l
  diag_cmd_if_exists "LXC_ENV" "systemctl status sssd" systemctl status sssd --no-pager -l
  diag_shell "LXC_ENV" "/run/systemd/container" "cat /run/systemd/container 2>/dev/null || true"
  diag_shell "LXC_ENV" "/proc/1/environ container markers" "tr '\\0' '\\n' </proc/1/environ 2>/dev/null | grep -Ei 'container|lxc|proxmox' || true"
  diag_file "LXC_ENV" "/proc/1/cgroup"
  diag_file "LXC_ENV" "/proc/self/mountinfo"
}

diag_kerberos() {
  diag_section "KERBEROS" "Kerberos configuration and ticket cache"
  diag_file "KERBEROS" "/etc/krb5.conf"
  diag_cmd_if_exists "KERBEROS" "klist credential cache" klist
  diag_cmd_if_exists "KERBEROS" "klist keytab entries" klist -k /etc/krb5.keytab
  if [[ -n "$DOMAIN" ]] && command_exists adcli; then
    diag_cmd "KERBEROS" "adcli info $DOMAIN" adcli info "$DOMAIN"
  fi
}

diag_realm() {
  diag_section "REALM" "realmd/adcli discovery and joined-state"
  diag_cmd_if_exists "REALM" "realm list" realm list
  if [[ -n "$DOMAIN" ]]; then
    diag_cmd_if_exists "REALM" "realm discover $DOMAIN" realm -v discover "$DOMAIN"
    diag_cmd_if_exists "REALM" "adcli info $DOMAIN" adcli info "$DOMAIN"
  else
    diag_line "REALM" "SKIP: DOMAIN is empty."
  fi
}

diag_sssd() {
  diag_section "SSSD" "SSSD service, config, domain, and logs"
  diag_cmd_if_exists "SSSD" "systemctl is-enabled sssd" systemctl is-enabled sssd
  diag_cmd_if_exists "SSSD" "systemctl is-active sssd" systemctl is-active sssd
  diag_cmd_if_exists "SSSD" "systemctl status sssd" systemctl status sssd --no-pager -l
  diag_cmd_if_exists "SSSD" "sssctl config-check" sssctl config-check
  diag_cmd_if_exists "SSSD" "sssctl domain-list" sssctl domain-list
  if [[ -n "$DOMAIN" ]]; then
    diag_cmd_if_exists "SSSD" "sssctl domain-status $DOMAIN" sssctl domain-status "$DOMAIN"
  fi
  diag_file "SSSD" "/etc/sssd/sssd.conf"
  diag_shell "SSSD" "SSSD log files present" "ls -l /var/log/sssd 2>/dev/null || true"
  diag_shell "SSSD" "Recent SSSD log tails" "for f in /var/log/sssd/*.log; do [ -r \"\$f\" ] || continue; echo '---' \"\$f\"; tail -n 80 \"\$f\"; done"
}

diag_auth_stack() {
  diag_section "AUTH_STACK" "NSS, PAM, home-dir creation, sudoers, and identity lookup"
  diag_file "AUTH_STACK" "/etc/nsswitch.conf"
  diag_shell "AUTH_STACK" "PAM mkhomedir references" "grep -RIn 'pam_mkhomedir\|oddjob_mkhomedir' /etc/pam.d 2>/dev/null || true"
  diag_cmd_if_exists "AUTH_STACK" "systemctl status oddjobd" systemctl status oddjobd --no-pager -l
  diag_file "AUTH_STACK" "/etc/sudoers.d/ad-domain-group"
  if [[ -n "$ACCESS_GROUP" ]]; then
    diag_cmd "AUTH_STACK" "getent access group $ACCESS_GROUP" getent group "$ACCESS_GROUP"
  fi
  if [[ -n "$SUDO_GROUP" ]]; then
    diag_cmd "AUTH_STACK" "getent sudo group $SUDO_GROUP" getent group "$SUDO_GROUP"
  fi
  if [[ -n "$TEST_USER" ]]; then
    diag_cmd "AUTH_STACK" "getent passwd $TEST_USER" getent passwd "$TEST_USER"
    diag_cmd "AUTH_STACK" "id $TEST_USER" id "$TEST_USER"
    diag_cmd_if_exists "AUTH_STACK" "sssctl user-checks $TEST_USER for sshd" sssctl user-checks "$TEST_USER" -s sshd
  else
    diag_line "AUTH_STACK" "SKIP: TEST_USER is empty."
  fi
}

diag_ssh() {
  local fqdn host_principal
  fqdn="$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)"
  host_principal="host/${fqdn,,}@${REALM}"

  diag_section "SSH" "OpenSSH, PAM/GSSAPI, and Kerberos host-principal state"
  diag_line "SSH" "CONFIGURE_SSH=${CONFIGURE_SSH} SSH_PASSWORD_AUTH=${SSH_PASSWORD_AUTH}"
  diag_line "SSH" "Expected host principal: ${host_principal}"
  diag_cmd_if_exists "SSH" "sshd syntax check" sshd -t
  if command_exists sshd; then
    diag_shell "SSH" "Effective sshd AD/Kerberos settings" \
      "sshd -T 2>&1 | grep -Ei '^(usepam|passwordauthentication|kbdinteractiveauthentication|gssapiauthentication|gssapicleanupcredentials|authenticationmethods|allowusers|allowgroups|denyusers|denygroups)[[:space:]]' || true"
  fi
  diag_cmd_if_exists "SSH" "systemctl status ssh" systemctl status ssh --no-pager -l
  diag_cmd_if_exists "SSH" "systemctl status sshd" systemctl status sshd --no-pager -l
  diag_file "SSH" "/etc/ssh/sshd_config"
  diag_file "SSH" "/etc/ssh/sshd_config.d/20-ad-kerberos.conf"
  if [[ -r /etc/krb5.keytab ]]; then
    diag_cmd_if_exists "SSH" "Kerberos keytab with enctypes" klist -kte /etc/krb5.keytab
  fi
}

diag_service_journals() {
  diag_section "JOURNAL" "Recent relevant service logs"
  diag_cmd_if_exists "JOURNAL" "journalctl sssd" journalctl -u sssd --no-pager -n 120
  diag_cmd_if_exists "JOURNAL" "journalctl realmd" journalctl -u realmd --no-pager -n 120
  diag_cmd_if_exists "JOURNAL" "journalctl systemd-resolved" journalctl -u systemd-resolved --no-pager -n 80
  diag_cmd_if_exists "JOURNAL" "journalctl NetworkManager" journalctl -u NetworkManager --no-pager -n 80
}

diagnostic_dump() {
  local checkpoint="${1:-manual}"
  info "Writing labelled AD join diagnostics to ${LOG_FILE} (${checkpoint})."
  diag_section "CHECKPOINT" "${checkpoint}"
  diag_line "CHECKPOINT" "Warnings so far: ${WARNINGS}; Failures so far: ${FAILURES}; Dry run: ${DRY_RUN}; Auto mode: ${AUTO}; Force: ${FORCE}"
  diag_os_host_network
  diag_lxc_environment
  diag_required_commands
  diag_dns
  diag_time_sync
  diag_kerberos
  diag_realm
  diag_sssd
  diag_auth_stack
  diag_ssh
  diag_service_journals
  diag_section "CHECKPOINT" "${checkpoint} complete"
}

need_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Run as root: sudo ./${SCRIPT_NAME}"
  fi
}

init_log() {
  install -d -m 0700 "$(dirname "$LOG_FILE")" 2>/dev/null || true
  touch "$LOG_FILE" 2>/dev/null || LOG_FILE="./linux-ad-join.log"
  chmod 0600 "$LOG_FILE" 2>/dev/null || true
  install -d -m 0700 "$BACKUP_DIR" 2>/dev/null || true
  log "==== ${SCRIPT_NAME} started ===="
}

backup_file() {
  local f="$1"
  [[ -e "$f" ]] || return 0
  local dest="$BACKUP_DIR${f}"
  if (( DRY_RUN )); then
    info "Would backup $f to $dest"
    return 0
  fi
  install -d -m 0700 "$(dirname "$dest")"
  cp -a "$f" "$dest"
  ok "Backed up $f to $dest"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --auto) AUTO=1 ;;
      --domain) DOMAIN="${2:-}"; shift ;;
      --realm) REALM="${2:-}"; shift ;;
      --user|--join-user) JOIN_USER="${2:-}"; shift ;;
      --password) JOIN_PASSWORD="${2:-}"; shift ;;
      --password-env) PASSWORD_ENV="${2:-}"; shift ;;
      --password-file) PASSWORD_FILE="${2:-}"; shift ;;
      --password-stdin) PASSWORD_STDIN=1 ;;
      --computer-ou) COMPUTER_OU="${2:-}"; shift ;;
      --computer-name) COMPUTER_NAME="${2:-}"; shift ;;
      --hostname) HOSTNAME_TARGET="${2:-}"; shift ;;
      --dns) DNS_SERVERS="${2:-}"; shift ;;
      --configure-dns) CONFIGURE_DNS=1 ;;
      --ntp) NTP_SERVERS="${2:-}"; CONFIGURE_NTP=1; shift ;;
      --access-group) ACCESS_GROUP="${2:-}"; PERMIT_ALL=0; shift ;;
      --permit-all) PERMIT_ALL=1; ACCESS_GROUP="" ;;
      --sudo-group) SUDO_GROUP="${2:-}"; shift ;;
      --id-mapping) ID_MAPPING_MODE="${2:-}"; shift ;;
      --ad-posix-ids) ID_MAPPING_MODE="ad" ;;
      --sid-id-mapping) ID_MAPPING_MODE="sid" ;;
      --expect-uid) EXPECT_UID="${2:-}"; shift ;;
      --expect-gid) EXPECT_GID="${2:-}"; shift ;;
      --use-fqdn-names) USE_FQDN_NAMES=1 ;;
      --short-names) USE_FQDN_NAMES=0 ;;
      --configure-ssh) CONFIGURE_SSH=1 ;;
      --no-configure-ssh) CONFIGURE_SSH=0 ;;
      --ssh-password-auth) SSH_PASSWORD_AUTH=1 ;;
      --no-ssh-password-auth) SSH_PASSWORD_AUTH=0 ;;
      --no-create-home-dirs) CREATE_HOME_DIRS=0 ;;
      --create-home-dirs) CREATE_HOME_DIRS=1 ;;
      --no-install) INSTALL_DEPS=0 ;;
      --method) METHOD="${2:-}"; shift ;;
      --disable-dynamic-dns) DYN_DNS=0 ;;
      --cleanup-stale-state) CLEANUP_STALE_STATE=1 ;;
      --no-cleanup-prompt) NO_CLEANUP_PROMPT=1 ;;
      --no-container-prompt) NO_CONTAINER_PROMPT=1 ;;
      --force) FORCE=1 ;;
      --dry-run) DRY_RUN=1 ;;
      --auto-reboot|--autoreboot) AUTO_REBOOT=1 ;;
      --no-reboot) NO_REBOOT=1 ;;
      --test-user) TEST_USER="${2:-}"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1" ;;
    esac
    shift
  done

  case "$METHOD" in realmd|adcli|auto) ;; *) die "--method must be realmd, adcli, or auto" ;; esac
  ID_MAPPING_MODE="$(lower "$ID_MAPPING_MODE")"
  case "$ID_MAPPING_MODE" in sid|ad) ;; *) die "--id-mapping must be sid or ad" ;; esac
  [[ -z "$EXPECT_UID" || "$EXPECT_UID" =~ ^[0-9]+$ ]] || die "--expect-uid must be a numeric UID"
  [[ -z "$EXPECT_GID" || "$EXPECT_GID" =~ ^[0-9]+$ ]] || die "--expect-gid must be a numeric GID"
}

load_password() {
  if [[ -n "$PASSWORD_ENV" ]]; then
    JOIN_PASSWORD="${!PASSWORD_ENV:-}"
  elif [[ -n "$PASSWORD_FILE" ]]; then
    [[ -r "$PASSWORD_FILE" ]] || die "Password file is not readable: $PASSWORD_FILE"
    JOIN_PASSWORD="$(<"$PASSWORD_FILE")"
    JOIN_PASSWORD="${JOIN_PASSWORD%$'\n'}"
  elif (( PASSWORD_STDIN )); then
    IFS= read -r -s JOIN_PASSWORD || true
  fi
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

qualify_ad_name() {
  local name="$1"
  if (( USE_FQDN_NAMES )) && [[ -n "$name" && "$name" != *"@"* && "$name" != *\\* && -n "$DOMAIN" ]]; then
    printf '%s@%s' "$name" "$DOMAIN"
  else
    printf '%s' "$name"
  fi
}

normalize_inputs() {
  DOMAIN="$(lower "${DOMAIN%.}")"
  # AD DNS domains are normally lowercase, but Kerberos realm names are
  # conventionally uppercase and are case-sensitive in many Kerberos flows.
  [[ -z "$REALM" && -n "$DOMAIN" ]] && REALM="$DOMAIN"
  [[ -n "$REALM" ]] && REALM="$(upper "${REALM%.}")"
  ID_MAPPING_MODE="$(lower "$ID_MAPPING_MODE")"
  [[ -z "$COMPUTER_NAME" ]] && COMPUTER_NAME="$(hostname -s 2>/dev/null || hostname)"

  if [[ -n "$ACCESS_GROUP" ]]; then ACCESS_GROUP="$(qualify_ad_name "$ACCESS_GROUP")"; fi
  if [[ -n "$SUDO_GROUP" ]]; then SUDO_GROUP="$(qualify_ad_name "$SUDO_GROUP")"; fi
  if [[ -n "$TEST_USER" ]]; then
    TEST_USER="$(qualify_ad_name "$TEST_USER")"
  elif [[ "$ID_MAPPING_MODE" == "sid" && -n "$JOIN_USER" ]]; then
    if (( USE_FQDN_NAMES )); then
      TEST_USER="$(qualify_ad_name "${JOIN_USER##*\\}")"
    else
      TEST_USER="${JOIN_USER%%@*}"
      TEST_USER="${TEST_USER##*\\}"
    fi
  fi
}

NAV_BACK_TOKEN="__ADJOIN_NAV_BACK__"
NAV_QUIT_TOKEN="__ADJOIN_NAV_QUIT__"
WIZARD_DNS_DECIDED=0
WIZARD_SSH_DECIDED=0
WIZARD_SUDO_DECIDED=0
WIZARD_STTY_ORIG=""

wizard_navigation_enable() {
  # Ctrl+Q is normally swallowed by terminal XON/XOFF flow control. Disable IXON
  # only while this wizard is active, then restore the original terminal state.
  if [[ -t 0 ]]; then
    WIZARD_STTY_ORIG="$(stty -g 2>/dev/null || true)"
    stty -ixon 2>/dev/null || true
  fi

  # readline macros clear the current input, insert an internal navigation token,
  # and submit it immediately. `read -e` below enables readline for each prompt.
  bind '"\C-b":"\C-u__ADJOIN_NAV_BACK__\C-m"' 2>/dev/null || true
  bind '"\C-q":"\C-u__ADJOIN_NAV_QUIT__\C-m"' 2>/dev/null || true
}

wizard_navigation_restore() {
  if [[ -n "$WIZARD_STTY_ORIG" && -t 0 ]]; then
    stty "$WIZARD_STTY_ORIG" 2>/dev/null || true
    WIZARD_STTY_ORIG=""
  fi
}

wizard_nav_hint() {
  printf '%s%s%s\n' "$BOLD" "Ctrl+B: previous section   |   Ctrl+Q: quit" "$RESET"
}

ask_text_nav() {
  local prompt="$1" default="${2-}" var lower_var
  read -e -r -p "$prompt [$default]: " var || true
  lower_var="${var,,}"
  case "$var" in
    "$NAV_BACK_TOKEN") printf '%s' "$NAV_BACK_TOKEN" ;;
    "$NAV_QUIT_TOKEN") printf '%s' "$NAV_QUIT_TOKEN" ;;
    *)
      case "$lower_var" in
        b|back|:b|:back) printf '%s' "$NAV_BACK_TOKEN" ;;
        q|quit|exit|:q|:quit) printf '%s' "$NAV_QUIT_TOKEN" ;;
        '') printf '%s' "$default" ;;
        *) printf '%s' "$var" ;;
      esac
      ;;
  esac
}

ask_secret_nav() {
  local prompt="$1" var lower_var suffix=""
  [[ -n "$JOIN_PASSWORD" ]] && suffix="; Enter keeps the current password"
  read -e -r -s -p "$prompt${suffix}: " var || true
  printf '\n' >&2
  lower_var="${var,,}"
  case "$var" in
    "$NAV_BACK_TOKEN") printf '%s' "$NAV_BACK_TOKEN" ;;
    "$NAV_QUIT_TOKEN") printf '%s' "$NAV_QUIT_TOKEN" ;;
    *)
      case "$lower_var" in
        b|back|:b|:back) printf '%s' "$NAV_BACK_TOKEN" ;;
        q|quit|exit|:q|:quit) printf '%s' "$NAV_QUIT_TOKEN" ;;
        '') printf '%s' "$JOIN_PASSWORD" ;;
        *) printf '%s' "$var" ;;
      esac
      ;;
  esac
}

confirm_nav() {
  local prompt="$1" default="${2:-n}" ans suffix lower_ans
  if [[ "$default" =~ ^[Yy]$ ]]; then suffix="Y/n"; else suffix="y/N"; fi
  while true; do
    read -e -r -p "$prompt [$suffix]: " ans || true
    case "$ans" in
      "$NAV_BACK_TOKEN") printf '%s' "$NAV_BACK_TOKEN"; return 0 ;;
      "$NAV_QUIT_TOKEN") printf '%s' "$NAV_QUIT_TOKEN"; return 0 ;;
    esac
    ans="${ans:-$default}"
    lower_ans="${ans,,}"
    case "$lower_ans" in
      y|yes) printf '1'; return 0 ;;
      n|no) printf '0'; return 0 ;;
      b|back|:b|:back) printf '%s' "$NAV_BACK_TOKEN"; return 0 ;;
      q|quit|exit|:q|:quit) printf '%s' "$NAV_QUIT_TOKEN"; return 0 ;;
      *) printf 'Please answer yes or no.\n' >&2 ;;
    esac
  done
}

wizard_check_nav() {
  local value="$1"
  case "$value" in
    "$NAV_BACK_TOKEN") return 10 ;;
    "$NAV_QUIT_TOKEN") return 20 ;;
  esac
  return 0
}

yes_no_word() {
  (( ${1:-0} )) && printf 'yes' || printf 'no'
}

preview_qualified_name() {
  local name="$1"
  if (( USE_FQDN_NAMES )) && [[ -n "$name" && "$name" != *"@"* && "$name" != *\\* && -n "$DOMAIN" ]]; then
    printf '%s@%s' "$name" "$DOMAIN"
  else
    printf '%s' "$name"
  fi
}

preview_test_user() {
  local user="$TEST_USER"
  if [[ -z "$user" && "$ID_MAPPING_MODE" == "sid" && -n "$JOIN_USER" ]]; then
    user="${JOIN_USER%%@*}"
    user="${user##*\\}"
  fi
  preview_qualified_name "$user"
}

show_banner() {
  clear 2>/dev/null || true
  cat <<'BANNER'
┌──────────────────────────────────────────────────────────┐
│             Linux Active Directory Join Wizard           │
│       realmd + SSSD + POSIX IDs + Kerberos SSH           │
└──────────────────────────────────────────────────────────┘
BANNER
}

wizard_section_header() {
  local number="$1" title="$2"
  printf '\n%sSection %s/7: %s%s\n' "$BOLD" "$number" "$title" "$RESET"
  printf '%s\n' "----------------------------------------------------------"
}

wizard_section_identity() {
  local value realm_default
  wizard_section_header 1 "AD domain and join credentials"

  value="$(ask_text_nav "AD DNS domain" "${DOMAIN:-}")"
  wizard_check_nav "$value" || return $?
  DOMAIN="$(lower "${value%.}")"

  realm_default="${REALM:-$DOMAIN}"
  value="$(ask_text_nav "Kerberos realm" "$realm_default")"
  wizard_check_nav "$value" || return $?
  REALM="$(upper "${value%.}")"

  value="$(ask_text_nav "AD join account" "${JOIN_USER:-Administrator}")"
  wizard_check_nav "$value" || return $?
  JOIN_USER="$value"

  value="$(ask_secret_nav "Password for ${JOIN_USER}")"
  wizard_check_nav "$value" || return $?
  JOIN_PASSWORD="$value"
}

wizard_section_host_dns() {
  local value answer
  wizard_section_header 2 "Host identity and DNS"

  value="$(ask_text_nav "Computer OU DN; blank for AD default" "$COMPUTER_OU")"
  wizard_check_nav "$value" || return $?
  COMPUTER_OU="$value"

  value="$(ask_text_nav "Set hostname/FQDN before join; blank to keep current" "$HOSTNAME_TARGET")"
  wizard_check_nav "$value" || return $?
  HOSTNAME_TARGET="$value"

  value="$(ask_text_nav "AD computer name" "${COMPUTER_NAME:-$(hostname -s 2>/dev/null || hostname)}")"
  wizard_check_nav "$value" || return $?
  COMPUTER_NAME="$value"

  value="$(ask_text_nav "AD DNS server IPs comma-separated; blank to only check current DNS" "$DNS_SERVERS")"
  wizard_check_nav "$value" || return $?
  DNS_SERVERS="$value"

  local dns_default
  if (( WIZARD_DNS_DECIDED )); then
    dns_default="$( (( CONFIGURE_DNS )) && printf y || printf n )"
  else
    dns_default="y"
  fi
  answer="$(confirm_nav "Apply DNS configuration changes automatically?" "$dns_default")"
  wizard_check_nav "$answer" || return $?
  CONFIGURE_DNS="$answer"
  WIZARD_DNS_DECIDED=1
}

wizard_section_access() {
  local value answer restrict_default
  wizard_section_header 3 "Login access and account naming"

  if (( PERMIT_ALL )); then restrict_default="n"; else restrict_default="y"; fi
  answer="$(confirm_nav "Restrict login to one AD group?" "$restrict_default")"
  wizard_check_nav "$answer" || return $?
  if [[ "$answer" == "1" ]]; then
    PERMIT_ALL=0
    value="$(ask_text_nav "AD group allowed to log in" "$ACCESS_GROUP")"
    wizard_check_nav "$value" || return $?
    ACCESS_GROUP="$value"
    [[ -n "$ACCESS_GROUP" ]] || PERMIT_ALL=1
  else
    PERMIT_ALL=1
    ACCESS_GROUP=""
  fi

  answer="$(confirm_nav "Enable automatic home directory creation?" "$( (( CREATE_HOME_DIRS )) && printf y || printf n )")"
  wizard_check_nav "$answer" || return $?
  CREATE_HOME_DIRS="$answer"

  answer="$(confirm_nav "Use user@domain login names instead of short names?" "$( (( USE_FQDN_NAMES )) && printf y || printf n )")"
  wizard_check_nav "$answer" || return $?
  USE_FQDN_NAMES="$answer"
}

wizard_section_id_mapping() {
  local value answer mapping_default
  wizard_section_header 4 "UID/GID mapping"

  [[ "$ID_MAPPING_MODE" == "ad" ]] && mapping_default="y" || mapping_default="n"
  answer="$(confirm_nav "Use uidNumber/gidNumber stored in AD instead of SID-derived IDs?" "$mapping_default")"
  wizard_check_nav "$answer" || return $?

  if [[ "$answer" == "1" ]]; then
    ID_MAPPING_MODE="ad"
    value="$(ask_text_nav "AD user with uidNumber/gidNumber to validate after join" "$TEST_USER")"
    wizard_check_nav "$value" || return $?
    TEST_USER="$value"

    value="$(ask_text_nav "Expected UID for test user; blank to only require a numeric AD UID" "$EXPECT_UID")"
    wizard_check_nav "$value" || return $?
    EXPECT_UID="$value"

    value="$(ask_text_nav "Expected primary GID for test user; blank to only require a resolvable AD group GID" "$EXPECT_GID")"
    wizard_check_nav "$value" || return $?
    EXPECT_GID="$value"
  else
    ID_MAPPING_MODE="sid"
    EXPECT_UID=""
    EXPECT_GID=""
  fi
}

wizard_section_ssh() {
  local answer
  wizard_section_header 5 "OpenSSH and Kerberos SSO"

  local ssh_default
  if (( WIZARD_SSH_DECIDED )); then
    ssh_default="$( (( CONFIGURE_SSH )) && printf y || printf n )"
  else
    ssh_default="y"
  fi
  answer="$(confirm_nav "Configure OpenSSH for AD login and Kerberos GSSAPI SSO?" "$ssh_default")"
  wizard_check_nav "$answer" || return $?
  CONFIGURE_SSH="$answer"
  WIZARD_SSH_DECIDED=1

  if (( CONFIGURE_SSH )); then
    answer="$(confirm_nav "Enable SSH password authentication for initial AD login testing?" "$( (( SSH_PASSWORD_AUTH )) && printf y || printf n )")"
    wizard_check_nav "$answer" || return $?
    SSH_PASSWORD_AUTH="$answer"
  fi
}

wizard_section_sudo() {
  local value answer sudo_default
  wizard_section_header 6 "Sudo access"

  if (( WIZARD_SUDO_DECIDED )); then
    [[ -n "$SUDO_GROUP" ]] && sudo_default="y" || sudo_default="n"
  else
    sudo_default="y"
  fi
  answer="$(confirm_nav "Create sudoers rule for an AD group?" "$sudo_default")"
  wizard_check_nav "$answer" || return $?
  if [[ "$answer" == "1" ]]; then
    value="$(ask_text_nav "AD sudo group" "${SUDO_GROUP:-Linux-Sudo-Admins}")"
    wizard_check_nav "$value" || return $?
    SUDO_GROUP="$value"
  else
    SUDO_GROUP=""
  fi
  WIZARD_SUDO_DECIDED=1
}

wizard_section_execution() {
  local value answer
  wizard_section_header 7 "Join behavior"

  value="$(ask_text_nav "Join method: realmd, adcli, or auto" "${METHOD:-realmd}")"
  wizard_check_nav "$value" || return $?
  METHOD="$(lower "$value")"

  answer="$(confirm_nav "Install missing dependencies?" "$( (( INSTALL_DEPS )) && printf y || printf n )")"
  wizard_check_nav "$answer" || return $?
  INSTALL_DEPS="$answer"

  answer="$(confirm_nav "Prompt/perform reboot if recommended?" "$( (( NO_REBOOT )) && printf n || printf y )")"
  wizard_check_nav "$answer" || return $?
  if [[ "$answer" == "1" ]]; then NO_REBOOT=0; else NO_REBOOT=1; fi
}

run_wizard_section() {
  case "$1" in
    1) wizard_section_identity ;;
    2) wizard_section_host_dns ;;
    3) wizard_section_access ;;
    4) wizard_section_id_mapping ;;
    5) wizard_section_ssh ;;
    6) wizard_section_sudo ;;
    7) wizard_section_execution ;;
    *) return 0 ;;
  esac
}

show_configuration_review() {
  local fqdn_now fqdn_after computer_preview access_preview sudo_preview test_preview password_state mapping_text
  fqdn_now="$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)"
  fqdn_after="${HOSTNAME_TARGET:-$fqdn_now}"
  computer_preview="${COMPUTER_NAME:-$(hostname -s 2>/dev/null || hostname)}"
  access_preview="$(preview_qualified_name "$ACCESS_GROUP")"
  sudo_preview="$(preview_qualified_name "$SUDO_GROUP")"
  test_preview="$(preview_test_user)"
  [[ -n "$JOIN_PASSWORD" ]] && password_state="set (hidden)" || password_state="NOT SET"
  if [[ "$ID_MAPPING_MODE" == "ad" ]]; then
    mapping_text="AD uidNumber/gidNumber (ldap_id_mapping=False)"
  else
    mapping_text="SID-derived IDs (ldap_id_mapping=True)"
  fi

  printf '\n%sFinal configuration review%s\n' "$BOLD" "$RESET"
  printf '%s\n' "=========================================================="
  printf '%-30s %s\n' "AD DNS domain:" "${DOMAIN:-[not set]}"
  printf '%-30s %s\n' "Kerberos realm:" "${REALM:-[not set]}"
  printf '%-30s %s\n' "Join account:" "${JOIN_USER:-[not set]}"
  printf '%-30s %s\n' "Join password:" "$password_state"
  printf '%-30s %s\n' "Computer OU:" "${COMPUTER_OU:-AD default container}"
  printf '%-30s %s\n' "Current host FQDN:" "${fqdn_now:-unknown}"
  printf '%-30s %s\n' "FQDN after selection:" "${fqdn_after:-unknown}"
  printf '%-30s %s\n' "AD computer name:" "$computer_preview"
  printf '%-30s %s\n' "AD DNS servers:" "${DNS_SERVERS:-current resolver only}"
  printf '%-30s %s\n' "Apply DNS changes:" "$(yes_no_word "$CONFIGURE_DNS")"
  printf '%-30s %s\n' "NTP servers:" "${NTP_SERVERS:-not explicitly configured}"
  printf '%-30s %s\n' "Apply NTP changes:" "$(yes_no_word "$CONFIGURE_NTP")"
  printf '%-30s %s\n' "Login policy:" "$( (( PERMIT_ALL )) && printf 'permit all AD users' || printf 'restrict to one AD group' )"
  printf '%-30s %s\n' "Allowed login group:" "${access_preview:-[not configured]}"
  printf '%-30s %s\n' "Create home directories:" "$(yes_no_word "$CREATE_HOME_DIRS")"
  printf '%-30s %s\n' "Fully-qualified login names:" "$(yes_no_word "$USE_FQDN_NAMES")"
  printf '%-30s %s\n' "ID mapping:" "$mapping_text"
  printf '%-30s %s\n' "Validation user:" "${test_preview:-[not set]}"
  printf '%-30s %s\n' "Expected UID:" "${EXPECT_UID:-any numeric AD uidNumber}"
  printf '%-30s %s\n' "Expected primary GID:" "${EXPECT_GID:-any resolvable AD gidNumber}"
  printf '%-30s %s\n' "Configure OpenSSH/GSSAPI:" "$(yes_no_word "$CONFIGURE_SSH")"
  printf '%-30s %s\n' "SSH password auth:" "$( (( CONFIGURE_SSH )) && yes_no_word "$SSH_PASSWORD_AUTH" || printf 'not changed' )"
  printf '%-30s %s\n' "AD sudo group:" "${sudo_preview:-[not configured]}"
  printf '%-30s %s\n' "Join method:" "${METHOD:-realmd}"
  printf '%-30s %s\n' "Install dependencies:" "$(yes_no_word "$INSTALL_DEPS")"
  printf '%-30s %s\n' "Allow reboot prompt/action:" "$( (( NO_REBOOT )) && printf no || printf yes )"
  printf '%-30s %s\n' "Dynamic DNS updates:" "$(yes_no_word "$DYN_DNS")"
  printf '%-30s %s\n' "Dry run:" "$(yes_no_word "$DRY_RUN")"
  printf '%-30s %s\n' "Force past preflight failures:" "$(yes_no_word "$FORCE")"
  printf '%s\n' "=========================================================="
}

review_configuration_valid() {
  local problems=0
  printf '\n'
  if [[ -z "$DOMAIN" ]]; then printf '%s\n' "[REQUIRED] AD DNS domain is empty." >&2; problems=$((problems+1)); fi
  if [[ -z "$REALM" ]]; then printf '%s\n' "[REQUIRED] Kerberos realm is empty." >&2; problems=$((problems+1)); fi
  if [[ -z "$JOIN_USER" ]]; then printf '%s\n' "[REQUIRED] AD join account is empty." >&2; problems=$((problems+1)); fi
  if [[ -z "$JOIN_PASSWORD" && $DRY_RUN -eq 0 ]]; then printf '%s\n' "[REQUIRED] AD join password is empty." >&2; problems=$((problems+1)); fi
  if [[ "$ID_MAPPING_MODE" == "ad" && -z "$TEST_USER" ]]; then
    printf '%s\n' "[REQUIRED] AD POSIX-ID mode needs a validation user with uidNumber/gidNumber." >&2
    problems=$((problems+1))
  fi
  if (( PERMIT_ALL == 0 )) && [[ -z "$ACCESS_GROUP" ]]; then
    printf '%s\n' "[REQUIRED] Restricted-login mode needs an AD access group." >&2
    problems=$((problems+1))
  fi
  case "$METHOD" in
    realmd|adcli|auto) ;;
    *) printf '%s\n' "[REQUIRED] Join method must be realmd, adcli, or auto." >&2; problems=$((problems+1)) ;;
  esac
  (( problems == 0 ))
}

edit_settings_menu() {
  local choice rc
  while true; do
    cat <<'MENU'

Edit which settings section?
  1) AD domain and join credentials
  2) Host identity and DNS
  3) Login access and account naming
  4) UID/GID mapping
  5) OpenSSH and Kerberos SSO
  6) Sudo access
  7) Join behavior
  R) Return to final review
  Q) Quit
MENU
    read -e -r -p "Selection [R]: " choice || true
    case "$choice" in
      "$NAV_BACK_TOKEN") return 0 ;;
      "$NAV_QUIT_TOKEN") die "Stopped by user from final settings review." ;;
    esac
    choice="${choice:-R}"
    case "${choice,,}" in
      1|2|3|4|5|6|7)
        set +e
        run_wizard_section "$choice"
        rc=$?
        set -e
        case "$rc" in
          0|10) return 0 ;;
          20) die "Stopped by user from final settings review." ;;
          *) return "$rc" ;;
        esac
        ;;
      r|review|back|b) return 0 ;;
      q|quit|exit) die "Stopped by user from final settings review." ;;
      *) printf 'Choose 1-7, R, or Q.\n' >&2 ;;
    esac
  done
}

final_confirmation_gate() {
  local action
  while true; do
    show_configuration_review
    printf '\n%sNo AD join/package/DNS/SSSD changes have been applied by the workflow yet.%s\n' "$BOLD" "$RESET"
    read -e -r -p "Continue with these settings? [C]ontinue / [E]dit / [B]ack / [Q]uit [C]: " action || true
    case "$action" in
      "$NAV_BACK_TOKEN") return 10 ;;
      "$NAV_QUIT_TOKEN") die "Stopped by user at final configuration gate. No join was attempted." ;;
    esac
    action="${action:-C}"
    case "${action,,}" in
      c|continue|yes|y)
        if review_configuration_valid; then
          ok "Final configuration approved. Continuing to environment assessment and preflight."
          return 0
        fi
        printf '\nConfiguration has required fields missing or invalid. Choose Edit to correct them.\n' >&2
        ;;
      e|edit) edit_settings_menu ;;
      b|back) return 10 ;;
      q|quit|exit|n|no) die "Stopped by user at final configuration gate. No join was attempted." ;;
      *) printf 'Choose Continue, Edit, Back, or Quit.\n' >&2 ;;
    esac
  done
}

interactive_wizard() {
  local section=1 rc
  show_banner
  echo "This wizard will check DNS/time, install dependencies, join AD, configure SSSD/PAM/NSS, and test login lookup."
  printf '\n'
  wizard_nav_hint
  printf '\n'
  wizard_navigation_enable
  trap 'wizard_navigation_restore' EXIT

  while true; do
    while (( section <= 7 )); do
      set +e
      run_wizard_section "$section"
      rc=$?
      set -e
      case "$rc" in
        0) section=$((section+1)) ;;
        10) (( section > 1 )) && section=$((section-1)) || section=1 ;;
        20) die "Stopped by user during interactive configuration. No join was attempted." ;;
        *) die "Wizard section ${section} returned unexpected status ${rc}." ;;
      esac
    done

    set +e
    final_confirmation_gate
    rc=$?
    set -e
    case "$rc" in
      0) break ;;
      10) section=7 ;;
      *) die "Final confirmation gate returned unexpected status ${rc}." ;;
    esac
  done
}

detect_os() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_LIKE="${ID_LIKE:-}"
  fi

  if command_exists apt-get; then
    PKG_MANAGER="apt"
    CHRONY_SERVICE="chrony"
  elif command_exists dnf; then
    PKG_MANAGER="dnf"
    CHRONY_SERVICE="chronyd"
  elif command_exists yum; then
    PKG_MANAGER="yum"
    CHRONY_SERVICE="chronyd"
  elif command_exists pacman; then
    PKG_MANAGER="pacman"
    CHRONY_SERVICE="chronyd"
  else
    die "Unsupported package manager. Expected apt, dnf, yum, or pacman."
  fi
  ok "Detected OS: ${OS_ID:-unknown} ${OS_LIKE:+(like $OS_LIKE)} using ${PKG_MANAGER}"
}

pkg_install() {
  (( INSTALL_DEPS )) || { warn "Skipping dependency install by request."; return 0; }

  case "$PKG_MANAGER" in
    apt)
      local pkgs=(realmd sssd sssd-tools sssd-ad adcli krb5-user libnss-sss libpam-sss libpam-mkhomedir packagekit samba-common-bin chrony dnsutils)
      [[ -n "$SUDO_GROUP" ]] && pkgs+=(sudo)
      (( CONFIGURE_SSH )) && pkgs+=(openssh-server)
      run_cmd apt-get update
      run_cmd env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
      ;;
    dnf|yum)
      local pkgs=(realmd sssd sssd-tools adcli samba-common-tools krb5-workstation oddjob oddjob-mkhomedir chrony bind-utils)
      [[ -n "$SUDO_GROUP" ]] && pkgs+=(sudo)
      (( CONFIGURE_SSH )) && pkgs+=(openssh-server)
      run_cmd "$PKG_MANAGER" install -y "${pkgs[@]}"
      ;;
    pacman)
      local pkgs=(sssd adcli samba krb5 bind chrony openldap cyrus-sasl-gssapi)
      [[ -n "$SUDO_GROUP" ]] && pkgs+=(sudo)
      (( CONFIGURE_SSH )) && pkgs+=(openssh)
      run_cmd pacman -Sy --noconfirm --needed "${pkgs[@]}"
      if ! command_exists realm; then
        warn "realmd is usually not in Arch official repositories. Using adcli fallback unless you install realmd from AUR."
        [[ "$METHOD" == "realmd" ]] && METHOD="adcli"
      fi
      ;;
  esac
}

check_required_commands() {
  local base=(sssd sssctl adcli kinit klist getent systemctl)
  local missing=()
  for c in "${base[@]}"; do command_exists "$c" || missing+=("$c"); done
  if [[ "$METHOD" == "realmd" || "$METHOD" == "auto" ]]; then
    command_exists realm || missing+=(realm)
  fi
  if (( CONFIGURE_SSH )); then
    command_exists sshd || missing+=(sshd)
  fi
  if ((${#missing[@]})); then
    fail "Missing commands after package install: ${missing[*]}"
  else
    ok "Core commands are present."
  fi
}

validate_hostname() {
  local cur fqdn
  cur="$(hostname 2>/dev/null || true)"
  fqdn="$(hostname -f 2>/dev/null || true)"

  if [[ -n "$HOSTNAME_TARGET" ]]; then
    if [[ "$cur" != "$HOSTNAME_TARGET" && "$fqdn" != "$HOSTNAME_TARGET" ]]; then
      backup_file /etc/hostname
      run_cmd hostnamectl set-hostname "$HOSTNAME_TARGET"
      REBOOT_RECOMMENDED=1
      ok "Hostname set to $HOSTNAME_TARGET"
    fi
  fi

  fqdn="$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)"
  if [[ "$fqdn" == "localhost" || "$fqdn" == "localhost.localdomain" || "$fqdn" != *"."* ]]; then
    warn "Hostname is not an FQDN (${fqdn:-unknown}). AD joins work best with a unique FQDN in the AD DNS zone. Use --hostname host.${DOMAIN}."
  elif [[ -n "$DOMAIN" && "$(lower "$fqdn")" != *".$DOMAIN" ]]; then
    warn "Hostname FQDN '$fqdn' does not end with AD domain '$DOMAIN'. This may be valid, but verify AD DNS/SPNs."
  else
    ok "Hostname looks usable: $fqdn"
  fi
}

configure_dns() {
  [[ -n "$DNS_SERVERS" ]] || return 0
  (( CONFIGURE_DNS )) || { info "DNS servers provided but --configure-dns not set; will only validate current DNS."; return 0; }

  local dns_space dns_csv
  dns_csv="$DNS_SERVERS"
  dns_space="${DNS_SERVERS//,/ }"

  if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
    backup_file /etc/systemd/resolved.conf
    run_cmd mkdir -p /etc/systemd/resolved.conf.d
    if (( DRY_RUN )); then
      info "Would write /etc/systemd/resolved.conf.d/99-ad-domain.conf"
    else
      cat > /etc/systemd/resolved.conf.d/99-ad-domain.conf <<RESOLVED
[Resolve]
DNS=${dns_space}
Domains=${DOMAIN}
RESOLVED
    fi
    run_cmd systemctl restart systemd-resolved
    ok "Configured systemd-resolved DNS for $DOMAIN: $dns_csv"
  elif command_exists nmcli && systemctl is-active --quiet NetworkManager 2>/dev/null; then
    local con
    con="$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: 'NF>=2 && $2 != "lo" {print $1; exit}')"
    if [[ -z "$con" ]]; then
      warn "NetworkManager active but no non-loopback connection found; not changing DNS."
      return 0
    fi
    run_cmd nmcli connection modify "$con" ipv4.dns "$dns_space" ipv4.dns-search "$DOMAIN" ipv4.ignore-auto-dns yes
    run_cmd nmcli connection up "$con"
    ok "Configured NetworkManager connection '$con' DNS for $DOMAIN: $dns_csv"
  else
    backup_file /etc/resolv.conf
    if (( DRY_RUN )); then
      info "Would replace /etc/resolv.conf with AD DNS servers."
    else
      {
        printf 'search %s\n' "$DOMAIN"
        for ip in ${dns_space}; do printf 'nameserver %s\n' "$ip"; done
      } > /etc/resolv.conf
    fi
    warn "Wrote /etc/resolv.conf directly. DHCP/systemd/network tooling may overwrite it."
  fi
}

configure_ntp() {
  if [[ -n "$NTP_SERVERS" && $CONFIGURE_NTP -eq 1 ]]; then
    local confdir="/etc/chrony/conf.d" conf="/etc/chrony/chrony.conf" chrony_dropin="/etc/chrony/conf.d/99-ad-domain.conf"
    backup_file "$conf"
    if [[ -d "$confdir" || "$PKG_MANAGER" == "dnf" || "$PKG_MANAGER" == "yum" || "$PKG_MANAGER" == "pacman" ]]; then
      run_cmd mkdir -p "$confdir"
      if (( DRY_RUN )); then
        info "Would write $chrony_dropin"
      else
        : > "$chrony_dropin"
        local srv
        for srv in ${NTP_SERVERS//,/ }; do
          printf 'server %s iburst prefer\n' "$srv" >> "$chrony_dropin"
        done
      fi
    else
      if (( DRY_RUN )); then
        info "Would append AD NTP servers to $conf"
      else
        {
          printf '\n# Added by linux-ad-join on %s\n' "$(date '+%F %T')"
          local srv
          for srv in ${NTP_SERVERS//,/ }; do
            printf 'server %s iburst prefer\n' "$srv"
          done
        } >> "$conf"
      fi
    fi
  fi

  if command_exists systemctl; then
    run_cmd systemctl enable --now "$CHRONY_SERVICE" || warn "Could not enable/start $CHRONY_SERVICE; check time sync manually."
  fi
  if command_exists timedatectl; then
    timedatectl status 2>/dev/null | sed 's/^/[timedatectl] /' | tee -a "$LOG_FILE" >&2 || true
  fi
  if command_exists chronyc; then
    chronyc tracking 2>/dev/null | sed 's/^/[chronyc] /' | tee -a "$LOG_FILE" >&2 || warn "chronyc tracking failed; verify time sync."
  fi
}

check_dns_srv_record() {
  local label="$1" record="$2" output status

  if command_exists dig; then
    # Avoid `dig | tee | grep -q` here. With `set -o pipefail`, grep -q can
    # close the pipe early after the first matching line, making tee exit with
    # SIGPIPE and causing a false failure even when the SRV record exists.
    output="$(dig +short SRV "$record" 2>&1)"
    status=$?
    [[ -n "$output" ]] && printf '%s\n' "$output" | tee -a "$LOG_FILE" >&2
    if [[ $status -eq 0 && -n "${output//[[:space:]]/}" ]]; then
      ok "$label SRV record resolves: $record"
      return 0
    fi
  elif command_exists host; then
    output="$(host -t SRV "$record" 2>&1)"
    status=$?
    [[ -n "$output" ]] && printf '%s\n' "$output" | tee -a "$LOG_FILE" >&2
    if [[ $status -eq 0 && "$output" == *"SRV"* ]]; then
      ok "$label SRV record resolves: $record"
      return 0
    fi
  else
    warn "No dig/host command available for DNS SRV checks."
    return 0
  fi

  fail "$label SRV lookup failed: $record"
  return 1
}

check_dns_records() {
  local ldap="_ldap._tcp.${DOMAIN}" krb="_kerberos._tcp.${DOMAIN}"
  check_dns_srv_record "LDAP" "$ldap" || true
  check_dns_srv_record "Kerberos" "$krb" || true
}

realm_discover() {
  if command_exists realm; then
    info "Discovering realm $DOMAIN"
    if run_cmd realm -v discover "$DOMAIN"; then
      ok "realm discover succeeded for $DOMAIN"
    else
      fail "realm discover failed for $DOMAIN"
      [[ "$METHOD" == "auto" ]] && { warn "Will try adcli fallback."; METHOD="adcli"; }
    fi
  elif [[ "$METHOD" == "realmd" ]]; then
    fail "realm command missing and method is realmd."
  else
    info "Skipping realm discover; realm command unavailable or adcli method selected."
  fi
}


cleanup_log() {
  local msg="$*"
  printf '%s[CLEANUP]%s %s\n' "$YELLOW" "$RESET" "$msg" | tee -a "$LOG_FILE" >&2
  diag_line "CLEANUP" "$msg"
}

cleanup_path_has_files() {
  local path="$1"
  [[ -d "$path" ]] || return 1
  find "$path" -mindepth 1 -maxdepth 1 -type f -print -quit 2>/dev/null | grep -q .
}

cleanup_assess_stale_state() {
  local findings=0 realm_list_output="" klist_output="" sssd_domain="" sssd_cache_count="0"
  diag_section "CLEANUP" "Stale AD join state assessment"
  info "Checking for stale local AD/Kerberos/SSSD state before join."

  if command_exists realm; then
    realm_list_output="$(realm list 2>/dev/null || true)"
    if [[ -n "$realm_list_output" ]]; then
      findings=$((findings+1))
      cleanup_log "Existing realmd join/configuration detected by 'realm list'."
      printf '%s\n' "$realm_list_output" | diag_multiline "CLEANUP"
    else
      diag_line "CLEANUP" "No existing realmd joined-state found."
    fi
  else
    diag_line "CLEANUP" "realm command not available during cleanup assessment."
  fi

  if [[ -s /etc/krb5.keytab ]]; then
    findings=$((findings+1))
    cleanup_log "Existing /etc/krb5.keytab detected."
    diag_cmd_if_exists "CLEANUP" "Existing keytab entries" klist -k /etc/krb5.keytab
  else
    diag_line "CLEANUP" "No non-empty /etc/krb5.keytab detected."
  fi

  if command_exists klist; then
    klist_output="$(klist 2>/dev/null || true)"
    if [[ -n "$klist_output" && "$klist_output" != *"No credentials cache"* ]]; then
      findings=$((findings+1))
      cleanup_log "Existing Kerberos credential cache detected."
      printf '%s\n' "$klist_output" | diag_multiline "CLEANUP"
    else
      diag_line "CLEANUP" "No active Kerberos credential cache detected."
    fi
  fi

  if [[ -f /etc/sssd/sssd.conf ]]; then
    findings=$((findings+1))
    cleanup_log "Existing /etc/sssd/sssd.conf detected."
    if [[ -n "$DOMAIN" ]] && grep -qiE "(ad_domain[[:space:]]*=[[:space:]]*${DOMAIN}|\[domain/${DOMAIN}\])" /etc/sssd/sssd.conf 2>/dev/null; then
      cleanup_log "SSSD config appears to reference target domain: $DOMAIN."
    fi
    diag_file "CLEANUP" "/etc/sssd/sssd.conf"
  else
    diag_line "CLEANUP" "No /etc/sssd/sssd.conf detected."
  fi

  if [[ -d /var/lib/sss ]]; then
    sssd_cache_count="$(find /var/lib/sss -type f \( -path '/var/lib/sss/db/*' -o -path '/var/lib/sss/mc/*' -o -path '/var/lib/sss/pubconf/*' \) 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "${sssd_cache_count:-0}" != "0" ]]; then
      findings=$((findings+1))
      cleanup_log "SSSD cache/state files detected under /var/lib/sss (${sssd_cache_count} file(s))."
      diag_shell "CLEANUP" "SSSD state file inventory" "find /var/lib/sss -type f \\( -path '/var/lib/sss/db/*' -o -path '/var/lib/sss/mc/*' -o -path '/var/lib/sss/pubconf/*' \\) -printf '%p\n' 2>/dev/null | sort"
    else
      diag_line "CLEANUP" "No SSSD cache/state files detected under /var/lib/sss/db, /var/lib/sss/mc, or /var/lib/sss/pubconf."
    fi
  fi

  if [[ -d /var/lib/realmd ]]; then
    findings=$((findings+1))
    cleanup_log "realmd state directory exists: /var/lib/realmd."
    diag_shell "CLEANUP" "realmd state inventory" "find /var/lib/realmd -maxdepth 3 -type f -printf '%p\n' 2>/dev/null | sort"
  fi

  if command_exists systemctl && systemctl is-active --quiet sssd 2>/dev/null; then
    cleanup_log "SSSD is currently active; cleanup will stop it before removing stale cache/keytab state."
  fi

  diag_line "CLEANUP" "Stale-state finding count: ${findings}"
  if (( findings == 0 )); then
    ok "No obvious stale local AD join state detected."
    return 0
  fi

  warn "Detected ${findings} possible stale local AD join artifact(s)."
  cat <<CLEANUPNOTICE | tee -a "$LOG_FILE" >&2

${BOLD}Cleanup findings${RESET}
  Stale local AD join artifacts can cause repeat join failures, GSSAPI errors,
  bad keytab use, or SSSD cache confusion. Recommended cleanup removes local
  realm/SSSD/Kerberos state only. It does not delete users' home directories.

Cleanup will attempt:
  - realm leave ${DOMAIN:-<detected/default>} when realmd reports a joined realm
  - kdestroy current Kerberos tickets
  - stop sssd
  - backup then remove /etc/krb5.keytab
  - backup then remove /etc/sssd/sssd.conf if present
  - remove SSSD cache/state files under /var/lib/sss/db, /var/lib/sss/mc, /var/lib/sss/pubconf
  - restart sssd if it was previously active

It will NOT delete the AD computer object. If AD has a stale computer object,
reset/delete it in ADUC or with AD PowerShell, then rerun this script.
CLEANUPNOTICE

  if (( CLEANUP_STALE_STATE )); then
    cleanup_log "--cleanup-stale-state supplied; performing stale-state cleanup."
    cleanup_perform_stale_state
  elif (( AUTO || NO_CLEANUP_PROMPT )); then
    warn "Stale-state cleanup skipped because auto mode/no-cleanup-prompt is active. Use --cleanup-stale-state to perform it automatically."
  else
    if confirm "Clean up stale local AD/Kerberos/SSSD state before continuing?" "y"; then
      cleanup_perform_stale_state
    else
      warn "Cleanup skipped by user. Join may fail if stale state is causing the issue."
    fi
  fi
}

cleanup_remove_file_with_backup() {
  local f="$1"
  [[ -e "$f" ]] || return 0
  backup_file "$f"
  if (( DRY_RUN )); then
    info "Would remove $f"
  else
    rm -f "$f"
    ok "Removed $f"
  fi
}

cleanup_remove_dir_files_with_backup() {
  local dir="$1" name file dest
  [[ -d "$dir" ]] || return 0
  while IFS= read -r -d '' file; do
    dest="$BACKUP_DIR${file}"
    if (( DRY_RUN )); then
      info "Would backup and remove $file"
    else
      install -d -m 0700 "$(dirname "$dest")"
      cp -a "$file" "$dest" 2>/dev/null || true
      rm -f "$file"
    fi
  done < <(find "$dir" -mindepth 1 -maxdepth 1 -type f -print0 2>/dev/null)
}

cleanup_perform_stale_state() {
  local sssd_was_active=0 leave_domain="${DOMAIN:-}"
  cleanup_log "Starting stale local AD join state cleanup."

  if command_exists realm; then
    if [[ -z "$leave_domain" ]]; then
      leave_domain="$(realm list 2>/dev/null | awk -F: '/^[^[:space:]].*:$/ {gsub(":", "", $1); print $1; exit}' || true)"
    fi
    if [[ -n "$leave_domain" ]] && realm list 2>/dev/null | grep -qiE "(^${leave_domain}:|domain-name:[[:space:]]*${leave_domain})"; then
      run_cmd realm leave "$leave_domain" || warn "realm leave $leave_domain failed; continuing local cleanup."
    elif realm list 2>/dev/null | grep -q .; then
      run_cmd realm leave || warn "realm leave failed; continuing local cleanup."
    fi
  fi

  if command_exists kdestroy; then
    run_cmd kdestroy || true
  fi

  if command_exists systemctl && systemctl is-active --quiet sssd 2>/dev/null; then
    sssd_was_active=1
    run_cmd systemctl stop sssd || warn "Could not stop sssd before cleanup."
  fi

  cleanup_remove_file_with_backup /etc/krb5.keytab
  cleanup_remove_file_with_backup /etc/sssd/sssd.conf
  cleanup_remove_dir_files_with_backup /var/lib/sss/db
  cleanup_remove_dir_files_with_backup /var/lib/sss/mc
  cleanup_remove_dir_files_with_backup /var/lib/sss/pubconf

  if (( DRY_RUN == 0 )); then
    rm -f /var/lib/sss/db/* /var/lib/sss/mc/* /var/lib/sss/pubconf/* 2>/dev/null || true
  fi

  if (( sssd_was_active )); then
    run_cmd systemctl start sssd || warn "Could not restart sssd after cleanup. It may start after join/configuration."
  fi

  cleanup_log "Stale local AD join state cleanup complete. Backups: $BACKUP_DIR"
  diagnostic_dump "post-cleanup-before-preflight"
}


detect_virtualization_environment() {
  VIRT_TYPE=""
  IS_CONTAINER=0
  IS_LXC=0

  if command_exists systemd-detect-virt; then
    VIRT_TYPE="$(systemd-detect-virt 2>/dev/null || true)"
    if systemd-detect-virt --container >/dev/null 2>&1; then
      IS_CONTAINER=1
      local ctype
      ctype="$(systemd-detect-virt --container 2>/dev/null || true)"
      [[ -n "$ctype" ]] && VIRT_TYPE="$ctype"
    fi
  fi

  if [[ -r /run/systemd/container ]]; then
    local marker
    marker="$(cat /run/systemd/container 2>/dev/null || true)"
    [[ -n "$marker" ]] && VIRT_TYPE="$marker"
    IS_CONTAINER=1
  fi

  if [[ "${VIRT_TYPE,,}" == *lxc* ]] || grep -Eqa 'container=lxc|lxc' /proc/1/environ /proc/1/cgroup 2>/dev/null; then
    IS_CONTAINER=1
    IS_LXC=1
    [[ -z "$VIRT_TYPE" || "$VIRT_TYPE" == "none" ]] && VIRT_TYPE="lxc"
  fi

  if [[ -z "$VIRT_TYPE" ]]; then
    VIRT_TYPE="none-or-undetected"
  fi
}

assess_container_environment() {
  detect_virtualization_environment
  diag_section "LXC_ENV" "Early container assessment"
  diag_line "LXC_ENV" "Detected virtualization type: ${VIRT_TYPE}; IS_CONTAINER=${IS_CONTAINER}; IS_LXC=${IS_LXC}"

  if (( IS_LXC )); then
    warn "LXC/systemd container detected (${VIRT_TYPE}). This will join the LXC container only, not the Proxmox host."
    warn "In LXC, the system clock is inherited from the Proxmox host. NTP inactive inside the container can be normal; fix time sync on the host if Kerberos time skew is suspected."
    warn "Set stable AD DNS/search domain from Proxmox when possible, for example: pct set <CTID> --nameserver <AD_DNS_IP> --searchdomain ${DOMAIN:-ad.example.com}."
    diag_line "LXC_ENV" "LIMITATION: cannot verify Proxmox host chrony/timedatectl from inside the container unless host paths/tools are intentionally exposed."
    diag_line "LXC_ENV" "ACTION: verify Proxmox host timedatectl/chronyc if Kerberos/GSSAPI errors continue."
    if (( AUTO == 0 && NO_CONTAINER_PROMPT == 0 )); then
      if confirm "Continue and join this LXC container itself, not the Proxmox host?" "y"; then
        ok "Continuing with LXC container join workflow."
      else
        die "Stopped by user because LXC container was detected. Run on the Proxmox host/VM if the host is the intended join target."
      fi
    fi
  elif (( IS_CONTAINER )); then
    warn "Container environment detected (${VIRT_TYPE}). AD join may only affect the container and may fail if systemd/DBus/SSSD are restricted."
    if (( AUTO == 0 && NO_CONTAINER_PROMPT == 0 )); then
      if confirm "Continue and join this container itself?" "y"; then
        ok "Continuing with container join workflow."
      else
        die "Stopped by user because a container environment was detected."
      fi
    fi
  else
    ok "No container environment detected by this script (${VIRT_TYPE})."
  fi

  diagnostic_dump "environment-assessment-before-preflight"
}

kerberos_principal_for_join_user() {
  local principal="$JOIN_USER"
  if [[ "$principal" != *"@"* && "$principal" != *"\\"* ]]; then
    principal="${JOIN_USER}@${REALM}"
  fi
  printf '%s' "$principal"
}

kerberos_preflight_probe() {
  [[ -n "$JOIN_PASSWORD" || $DRY_RUN -eq 1 ]] || { fail "Cannot run Kerberos probe because join password is empty."; return 1; }
  [[ -n "$JOIN_USER" && -n "$REALM" ]] || { fail "Cannot run Kerberos probe because JOIN_USER or REALM is empty."; return 1; }
  command_exists kinit || { fail "Cannot run Kerberos probe because kinit is missing."; return 1; }

  local principal rc
  principal="$(kerberos_principal_for_join_user)"
  info "Running Kerberos credential probe for ${principal}. Trace will be logged under [KERBEROS_PROBE]."
  diag_section "KERBEROS_PROBE" "KRB5_TRACE kinit probe before realm/adcli join"
  diag_line "KERBEROS_PROBE" "Principal: ${principal}"
  diag_line "KERBEROS_PROBE" "Purpose: prove DNS/time/Kerberos credentials before realmd/adcli attempts LDAP/SASL join."

  if (( DRY_RUN )); then
    diag_line "KERBEROS_PROBE" "DRY-RUN: would run KRB5_TRACE=/dev/stderr kinit ${principal}"
    return 0
  fi

  set +e
  printf '%s\n' "$JOIN_PASSWORD" | env KRB5_TRACE=/dev/stderr kinit "$principal" 2>&1 | while IFS= read -r line; do
    diag_line "KERBEROS_PROBE" "$line"
  done
  rc=${PIPESTATUS[1]}
  set -e
  diag_line "KERBEROS_PROBE" "EXIT_CODE: $rc"

  if (( rc == 0 )); then
    ok "Kerberos credential probe succeeded for ${principal}."
    diag_cmd_if_exists "KERBEROS_PROBE" "klist after successful probe" klist
    return 0
  fi

  fail "Kerberos credential probe failed for ${principal}. This points to DNS, time sync, realm, or credentials before AD join permissions."
  return "$rc"
}

preflight() {
  info "Starting preflight checks."
  [[ -n "$DOMAIN" ]] || fail "DOMAIN is empty."
  [[ -n "$REALM" ]] || fail "REALM is empty."
  [[ -n "$JOIN_USER" ]] || fail "Join user is empty."
  [[ -n "$JOIN_PASSWORD" || $DRY_RUN -eq 1 ]] || fail "Join password is empty. Use --password-env/--password-file/--password-stdin or interactive mode."

  if [[ "$ID_MAPPING_MODE" == "ad" ]]; then
    [[ -n "$TEST_USER" ]] || fail "--id-mapping ad requires --test-user so uidNumber/gidNumber can be validated after the join."
    warn "AD POSIX ID mode selected: users need uidNumber+gidNumber and referenced groups need unique gidNumber values."
    warn "Do not switch ID mapping on a host with existing AD-owned files without planning numeric ownership migration."
  fi
  if [[ -n "$EXPECT_UID" || -n "$EXPECT_GID" ]]; then
    [[ -n "$TEST_USER" ]] || fail "--expect-uid/--expect-gid require --test-user."
  fi

  if command_exists realm && realm list 2>/dev/null | grep -qi "domain-name: *${DOMAIN}"; then
    warn "System already appears joined to $DOMAIN according to realm list. Use --force to attempt again."
  fi

  validate_hostname
  configure_dns
  configure_ntp
  check_dns_records
  kerberos_preflight_probe || true
  realm_discover
  check_required_commands
  diagnostic_dump "preflight-after-checks"

  if (( FAILURES > 0 && FORCE == 0 )); then
    die "Preflight found ${FAILURES} failure(s). Fix them or rerun with --force. Log: $LOG_FILE"
  fi
  ok "Preflight complete with ${WARNINGS} warning(s), ${FAILURES} failure(s)."
}

find_sssd_domain_section() {
  SSSD_DOMAIN_SECTION=""
  [[ -f /etc/sssd/sssd.conf ]] || return 1
  SSSD_DOMAIN_SECTION="$(awk -F'[][]' '/^\[domain\//{print $2; exit}' /etc/sssd/sssd.conf)"
  [[ -n "$SSSD_DOMAIN_SECTION" ]]
}

set_ini_option() {
  local file="$1" section="$2" key="$3" value="$4" tmp
  tmp="$(mktemp)"
  awk -v sec="$section" -v key="$key" -v val="$value" '
    BEGIN { insec=0; done=0; foundsec=0 }
    $0 ~ /^\[/ {
      if (insec && !done) { print key " = " val; done=1 }
      insec=($0 == "[" sec "]"); if (insec) foundsec=1
    }
    insec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { if (!done) { print key " = " val; done=1 }; next }
    { print }
    END {
      if (insec && !done) { print key " = " val; done=1 }
      if (!foundsec) { print ""; print "[" sec "]"; print key " = " val }
    }
  ' "$file" > "$tmp"
  if (( DRY_RUN )); then
    info "Would set [$section] $key = $value in $file"
    rm -f "$tmp"
  else
    cat "$tmp" > "$file"
    rm -f "$tmp"
  fi
}

remove_ini_option() {
  local file="$1" section="$2" key="$3" tmp
  [[ -f "$file" ]] || return 0
  tmp="$(mktemp)"
  awk -v sec="$section" -v key="$key" '
    BEGIN { insec=0 }
    $0 ~ /^\[/ { insec=($0 == "[" sec "]") }
    insec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { next }
    { print }
  ' "$file" > "$tmp"
  if (( DRY_RUN )); then
    info "Would remove [$section] $key from $file"
    rm -f "$tmp"
  else
    cat "$tmp" > "$file"
    rm -f "$tmp"
  fi
}

get_ini_option() {
  local file="$1" section="$2" key="$3"
  awk -v sec="$section" -v key="$key" '
    BEGIN { insec=0 }
    $0 ~ /^\[/ { insec=($0 == "[" sec "]") }
    insec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "", $0)
      gsub(/[[:space:]]+$/, "", $0)
      print $0
      exit
    }
  ' "$file" 2>/dev/null
}

sssd_ldap_mapping_value() {
  if [[ "$ID_MAPPING_MODE" == "ad" ]]; then
    printf 'False'
  else
    printf 'True'
  fi
}

configure_sssd_options() {
  [[ -f /etc/sssd/sssd.conf ]] || { warn "/etc/sssd/sssd.conf missing; cannot tune SSSD options."; return 0; }
  backup_file /etc/sssd/sssd.conf
  find_sssd_domain_section || { warn "Could not find [domain/...] in sssd.conf; skipping option tuning."; return 0; }

  local fqdn_val="False" home="/home/%u" dyn="True"
  local desired_mapping old_mapping normalized_old
  (( USE_FQDN_NAMES )) && { fqdn_val="True"; home="/home/%d/%u"; }
  (( DYN_DNS == 0 )) && dyn="False"

  desired_mapping="$(sssd_ldap_mapping_value)"
  old_mapping="$(get_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" ldap_id_mapping || true)"
  normalized_old="${old_mapping:-True}"
  if [[ "${normalized_old,,}" != "${desired_mapping,,}" ]]; then
    SSSD_ID_MAPPING_CHANGED=1
    warn "SSSD ID mapping mode is changing from ${normalized_old} to ${desired_mapping}; cached identities must be cleared."
  fi

  set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" cache_credentials True
  set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" use_fully_qualified_names "$fqdn_val"
  set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" fallback_homedir "$home"
  set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" default_shell /bin/bash
  set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" dyndns_update "$dyn"
  set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" ldap_id_mapping "$desired_mapping"

  if [[ -n "$ACCESS_GROUP" && "$JOIN_METHOD_USED" == "adcli" ]]; then
    set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" access_provider simple
    set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" simple_allow_groups "$ACCESS_GROUP"
  elif [[ "$JOIN_METHOD_USED" == "adcli" ]]; then
    set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" access_provider permit
    remove_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" simple_allow_groups
    remove_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" simple_allow_users
  else
    # realmd will apply its own permit/deny policy after this function.
    set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" access_provider ad
    remove_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" simple_allow_groups
    remove_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" simple_allow_users
  fi

  if (( DRY_RUN == 0 )); then
    chown root:root /etc/sssd/sssd.conf
    chmod 0600 /etc/sssd/sssd.conf
  fi
}

clear_sssd_identity_cache_if_needed() {
  (( SSSD_ID_MAPPING_CHANGED )) || return 0

  warn "Clearing SSSD identity caches because ldap_id_mapping changed."
  warn "Cached offline AD credentials will be removed. Keep a local root session open."
  if (( DRY_RUN )); then
    info "Would stop SSSD and clear /var/lib/sss/db/* and /var/lib/sss/mc/*"
    return 0
  fi

  systemctl stop sssd 2>/dev/null || true
  rm -f /var/lib/sss/db/* /var/lib/sss/mc/* 2>/dev/null || true
}

ensure_nsswitch_has_sss() {
  [[ -f /etc/nsswitch.conf ]] || return 0
  backup_file /etc/nsswitch.conf
  if (( DRY_RUN )); then
    info "Would ensure passwd/group/shadow use sss in /etc/nsswitch.conf"
    return 0
  fi
  awk '
    /^(passwd|group|shadow):/ {
      if ($0 !~ /(^|[[:space:]])sss($|[[:space:]])/) $0=$0 " sss"
    }
    { print }
  ' /etc/nsswitch.conf > /etc/nsswitch.conf.tmp
  cat /etc/nsswitch.conf.tmp > /etc/nsswitch.conf
  rm -f /etc/nsswitch.conf.tmp
}

configure_auth_stack() {
  ensure_nsswitch_has_sss
  if (( CREATE_HOME_DIRS )); then
    case "$PKG_MANAGER" in
      dnf|yum)
        if command_exists authselect; then
          run_cmd authselect select sssd with-mkhomedir --force || warn "authselect failed; verify PAM configuration manually."
        elif command_exists authconfig; then
          run_cmd authconfig --enablesssd --enablesssdauth --enablemkhomedir --update || warn "authconfig failed; verify PAM manually."
        fi
        run_cmd systemctl enable --now oddjobd || warn "Could not enable/start oddjobd."
        ;;
      apt)
        if command_exists pam-auth-update; then
          run_cmd pam-auth-update --enable mkhomedir --force || warn "pam-auth-update failed; verify pam_mkhomedir manually."
        else
          warn "pam-auth-update missing; verify pam_mkhomedir manually."
        fi
        ;;
      pacman)
        local pam_file="/etc/pam.d/system-login"
        if [[ -f "$pam_file" ]] && ! grep -q 'pam_mkhomedir.so' "$pam_file"; then
          backup_file "$pam_file"
          if (( DRY_RUN )); then
            info "Would add pam_mkhomedir to $pam_file"
          else
            printf '\n# Added by linux-ad-join\nsession optional pam_mkhomedir.so skel=/etc/skel umask=0077\n' >> "$pam_file"
          fi
        fi
        ;;
    esac
  else
    info "Automatic home directory creation disabled by request."
  fi
}

write_krb5_conf_for_adcli() {
  backup_file /etc/krb5.conf
  if (( DRY_RUN )); then
    info "Would write /etc/krb5.conf for realm $REALM"
    return 0
  fi
  cat > /etc/krb5.conf <<KRB5
[libdefaults]
    default_realm = ${REALM}
    dns_lookup_realm = false
    dns_lookup_kdc = true
    rdns = false
    ticket_lifetime = 24h
    renew_lifetime = 7d
    forwardable = true

[domain_realm]
    .${DOMAIN} = ${REALM}
    ${DOMAIN} = ${REALM}
KRB5
}

write_sssd_conf_for_adcli() {
  backup_file /etc/sssd/sssd.conf
  local fqdn_val="False" home="/home/%u" dyn="True" access_provider="permit" simple_group=""
  local ldap_mapping
  (( USE_FQDN_NAMES )) && { fqdn_val="True"; home="/home/%d/%u"; }
  (( DYN_DNS == 0 )) && dyn="False"
  ldap_mapping="$(sssd_ldap_mapping_value)"
  if [[ -n "$ACCESS_GROUP" ]]; then
    access_provider="simple"
    simple_group="simple_allow_groups = ${ACCESS_GROUP}"
  fi
  if (( DRY_RUN )); then
    info "Would write /etc/sssd/sssd.conf for $DOMAIN with ldap_id_mapping = $ldap_mapping"
    return 0
  fi
  mkdir -p /etc/sssd
  cat > /etc/sssd/sssd.conf <<SSSD
[sssd]
services = nss, pam, ssh
config_file_version = 2
domains = ${DOMAIN}

[domain/${DOMAIN}]
ad_domain = ${DOMAIN}
krb5_realm = ${REALM}
id_provider = ad
auth_provider = ad
chpass_provider = ad
access_provider = ${access_provider}
cache_credentials = True
krb5_store_password_if_offline = True
ldap_id_mapping = ${ldap_mapping}
use_fully_qualified_names = ${fqdn_val}
fallback_homedir = ${home}
default_shell = /bin/bash
dyndns_update = ${dyn}
${simple_group}
SSSD
  chown root:root /etc/sssd/sssd.conf
  chmod 0600 /etc/sssd/sssd.conf
}
join_with_realmd() {
  local cmd=(realm join -v --user="$JOIN_USER" --membership-software=adcli --client-software=sssd)
  [[ -n "$COMPUTER_OU" ]] && cmd+=(--computer-ou="$COMPUTER_OU")
  [[ -n "$COMPUTER_NAME" ]] && cmd+=(--computer-name="$COMPUTER_NAME")
  cmd+=("$DOMAIN")

  info "Joining domain using realmd. Password will be provided on stdin and not logged."
  run_stdin_secret_cmd "$JOIN_PASSWORD" "REALM_JOIN" "${cmd[@]}"
}

join_with_adcli() {
  write_krb5_conf_for_adcli
  local principal="$JOIN_USER"
  if [[ "$principal" != *"@"* && "$principal" != *"\\"* ]]; then
    principal="${JOIN_USER}@${REALM}"
  fi

  info "Priming Kerberos credential cache for $principal"
  run_stdin_secret_cmd "$JOIN_PASSWORD" "KINIT" kinit "$principal" || return $?

  local cmd=(adcli join --login-user="$JOIN_USER" --stdin-password)
  [[ -n "$COMPUTER_OU" ]] && cmd+=(--domain-ou="$COMPUTER_OU")
  [[ -n "$COMPUTER_NAME" ]] && cmd+=(--computer-name="$COMPUTER_NAME")
  cmd+=("$DOMAIN")
  info "Joining domain using adcli. Password will be provided on stdin and not logged."
  run_stdin_secret_cmd "$JOIN_PASSWORD" "ADCLI_JOIN" "${cmd[@]}" || return $?
  write_sssd_conf_for_adcli
}

configure_realm_access() {
  if (( DRY_RUN )); then
    info "Would configure login access policy: ${ACCESS_GROUP:-permit all}"
    return 0
  fi

  if [[ "$JOIN_METHOD_USED" == "realmd" ]] && command_exists realm && realm list 2>/dev/null | grep -qi "domain-name: *${DOMAIN}"; then
    if [[ -n "$ACCESS_GROUP" && $PERMIT_ALL -eq 0 ]]; then
      run_cmd realm deny --all || warn "realm deny --all failed."
      run_cmd realm permit --groups "$ACCESS_GROUP" || warn "realm permit --groups failed; verify the exact group name."
      ok "Configured realmd access restriction for group: $ACCESS_GROUP"
    elif (( PERMIT_ALL )); then
      run_cmd realm permit --all || warn "realm permit --all failed; realmd may already allow logins."
    fi
  elif [[ -n "$ACCESS_GROUP" ]]; then
    find_sssd_domain_section || { fail "Cannot enforce access group because the SSSD domain section was not found."; return 1; }
    set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" access_provider simple
    set_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" simple_allow_groups "$ACCESS_GROUP"
    ok "Configured SSSD simple access restriction for group: $ACCESS_GROUP"
  fi
}

group_gid() {
  local group="$1" entry
  entry="$(getent group "$group" 2>/dev/null || true)"
  [[ -n "$entry" ]] || return 1
  printf '%s' "$entry" | awk -F: '{print $3}'
}

validate_group_resolution() {
  local label="$1" group="$2" entry gid
  [[ -n "$group" ]] || return 0
  entry="$(getent group "$group" 2>/dev/null || true)"
  if [[ -z "$entry" ]]; then
    if [[ "$ID_MAPPING_MODE" == "ad" ]]; then
      fail "$label group '$group' does not resolve. Verify that the AD group has a unique gidNumber."
    else
      fail "$label group '$group' does not resolve through SSSD."
    fi
    return 1
  fi

  gid="$(printf '%s' "$entry" | awk -F: '{print $3}')"
  if [[ ! "$gid" =~ ^[0-9]+$ ]]; then
    fail "$label group '$group' returned a nonnumeric GID: $gid"
    return 1
  fi
  ok "$label group resolves: $group (gid=$gid)"
  return 0
}

validate_identity_and_access() {
  local passwd_entry uid gid resolved_name primary_group uid_owner numeric_groups access_gid
  local validation_failed=0

  if (( DRY_RUN )); then
    info "Would validate test user, UID/GID mapping, AD groups, and PAM sshd access."
    return 0
  fi

  if [[ -n "$ACCESS_GROUP" ]]; then
    validate_group_resolution "Access" "$ACCESS_GROUP" || validation_failed=1
  fi
  if [[ -n "$SUDO_GROUP" ]]; then
    validate_group_resolution "Sudo" "$SUDO_GROUP" || validation_failed=1
  fi

  if [[ -z "$TEST_USER" ]]; then
    warn "No --test-user was supplied; skipping UID/GID and PAM account validation."
    (( validation_failed == 0 )) || return 1
    return 0
  fi

  passwd_entry="$(getent passwd "$TEST_USER" 2>/dev/null || true)"
  if [[ -z "$passwd_entry" ]]; then
    if [[ "$ID_MAPPING_MODE" == "ad" ]]; then
      fail "Test user '$TEST_USER' does not resolve with ldap_id_mapping=False. Verify uidNumber, gidNumber, and replication."
    else
      fail "Test user '$TEST_USER' does not resolve through SSSD."
    fi
    return 1
  fi

  IFS=: read -r resolved_name _ uid gid _ _ _ <<<"$passwd_entry"
  ok "Test user resolves: $resolved_name uid=$uid gid=$gid"

  [[ "$uid" =~ ^[0-9]+$ ]] || { fail "Resolved UID is not numeric: $uid"; validation_failed=1; }
  [[ "$gid" =~ ^[0-9]+$ ]] || { fail "Resolved primary GID is not numeric: $gid"; validation_failed=1; }

  if [[ -n "$EXPECT_UID" && "$uid" != "$EXPECT_UID" ]]; then
    fail "UID mismatch for $TEST_USER: expected $EXPECT_UID, received $uid"
    validation_failed=1
  elif [[ -n "$EXPECT_UID" ]]; then
    ok "UID matches expected AD uidNumber: $EXPECT_UID"
  fi

  if [[ -n "$EXPECT_GID" && "$gid" != "$EXPECT_GID" ]]; then
    fail "Primary GID mismatch for $TEST_USER: expected $EXPECT_GID, received $gid"
    validation_failed=1
  elif [[ -n "$EXPECT_GID" ]]; then
    ok "Primary GID matches expected AD gidNumber: $EXPECT_GID"
  fi

  primary_group="$(getent group "$gid" 2>/dev/null || true)"
  if [[ -z "$primary_group" ]]; then
    if [[ "$ID_MAPPING_MODE" == "ad" ]]; then
      fail "Primary GID $gid does not resolve to a group. The user's gidNumber must match an AD group's gidNumber."
    else
      fail "Primary GID $gid does not resolve to a group."
    fi
    validation_failed=1
  else
    ok "Primary GID resolves: $primary_group"
  fi

  uid_owner="$(getent passwd "$uid" 2>/dev/null | awk -F: 'NR==1 {print $1}')"
  if [[ -n "$uid_owner" && "$uid_owner" != "$resolved_name" ]]; then
    fail "UID collision: $uid is also returned for '$uid_owner'"
    validation_failed=1
  fi

  id "$TEST_USER" 2>&1 | tee -a "$LOG_FILE" >&2 || {
    fail "id lookup failed for $TEST_USER"
    validation_failed=1
  }

  if [[ -n "$ACCESS_GROUP" ]]; then
    access_gid="$(group_gid "$ACCESS_GROUP" || true)"
    numeric_groups="$(id -G "$TEST_USER" 2>/dev/null || true)"
    if [[ -z "$access_gid" || " $numeric_groups " != *" $access_gid "* ]]; then
      fail "$TEST_USER is not reported as a member of access group $ACCESS_GROUP"
      validation_failed=1
    else
      ok "$TEST_USER is a member of access group $ACCESS_GROUP"
    fi
  fi

  if command_exists sssctl; then
    if sssctl user-checks "$TEST_USER" -s sshd 2>&1 | tee -a "$LOG_FILE" >&2; then
      ok "PAM/SSSD account authorization permits $TEST_USER for sshd."
    else
      fail "PAM/SSSD account authorization denied $TEST_USER for sshd. Check the exact permitted group name and membership."
      validation_failed=1
    fi
  fi

  (( validation_failed == 0 )) || {
    (( FORCE )) && { warn "Identity/access validation failed but --force is set."; return 0; }
    die "Identity/access validation failed. Review uidNumber/gidNumber, group membership, realm policy, and $LOG_FILE."
  }
}

sudoers_quote() {
  local value
  value="$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf '"%s"' "$value"
}

configure_sudoers() {
  [[ -n "$SUDO_GROUP" ]] || return 0
  if (( DRY_RUN )); then
    info "Would validate and create sudoers rule for group: $SUDO_GROUP"
    return 0
  fi

  command_exists visudo || die "visudo is not installed. Install sudo or rerun without --no-install."

  validate_group_resolution "Sudo" "$SUDO_GROUP" || {
    (( FORCE )) || die "Refusing to create sudoers rule for unresolved group: $SUDO_GROUP"
  }

  local f="/etc/sudoers.d/ad-domain-group" quoted_group
  backup_file "$f"
  quoted_group="$(sudoers_quote "%${SUDO_GROUP}")"

  printf '%s ALL=(ALL:ALL) ALL\n' "$quoted_group" > "$f"
  chown root:root "$f"
  chmod 0440 "$f"
  visudo -cf "$f" || { rm -f "$f"; die "sudoers syntax failed for $f; removed it."; }
  ok "Created sudoers rule: $f"
}

ensure_sshd_dropin_include() {
  local main="/etc/ssh/sshd_config" tmp
  [[ -f "$main" ]] || die "$main does not exist."
  if grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf([[:space:]]|$)' "$main"; then
    return 0
  fi

  backup_file "$main"
  if (( DRY_RUN )); then
    info "Would prepend Include /etc/ssh/sshd_config.d/*.conf to $main"
    return 0
  fi

  tmp="$(mktemp)"
  {
    printf 'Include /etc/ssh/sshd_config.d/*.conf\n'
    cat "$main"
  } > "$tmp"
  cat "$tmp" > "$main"
  rm -f "$tmp"
}

ssh_service_name() {
  if systemctl list-unit-files ssh.service --no-legend 2>/dev/null | grep -q '^ssh\.service'; then
    printf 'ssh'
  else
    printf 'sshd'
  fi
}

configure_ssh_server() {
  (( CONFIGURE_SSH )) || { info "OpenSSH configuration skipped. Use --configure-ssh to enable it."; return 0; }

  local dropin="/etc/ssh/sshd_config.d/20-ad-kerberos.conf"
  local password_value="yes" service
  (( SSH_PASSWORD_AUTH )) || password_value="no"

  if (( DRY_RUN )); then
    info "Would install/configure OpenSSH and write $dropin with PAM, GSSAPI, and PasswordAuthentication=$password_value"
    return 0
  fi

  command_exists sshd || die "sshd is not installed. Install openssh-server or rerun without --no-install."
  mkdir -p /etc/ssh/sshd_config.d
  ensure_sshd_dropin_include
  backup_file "$dropin"

  cat > "$dropin" <<SSHCONF
# Managed by ${SCRIPT_NAME}
UsePAM yes
GSSAPIAuthentication yes
GSSAPICleanupCredentials yes
GSSAPIStrictAcceptorCheck yes
PasswordAuthentication ${password_value}
SSHCONF
  chown root:root "$dropin"
  chmod 0600 "$dropin"

  sshd -t || die "sshd configuration validation failed after writing $dropin"
  service="$(ssh_service_name)"
  run_cmd systemctl enable --now "$service" || die "Could not enable/start ${service}.service"
  run_cmd systemctl restart "$service" || die "Could not restart ${service}.service"

  if sshd -T 2>/dev/null | grep -Fqx 'gssapiauthentication yes'; then
    ok "OpenSSH GSSAPI authentication is enabled."
  else
    fail "Effective sshd configuration does not show gssapiauthentication yes."
  fi
  if sshd -T 2>/dev/null | grep -Fqx 'usepam yes'; then
    ok "OpenSSH PAM processing is enabled."
  else
    fail "Effective sshd configuration does not show usepam yes."
  fi
}

restart_services() {
  run_cmd systemctl enable --now sssd || warn "Could not enable/start sssd."
  run_cmd systemctl restart sssd || warn "Could not restart sssd."
  if command_exists systemctl && systemctl list-unit-files 2>/dev/null | grep -q '^realmd.service'; then
    run_cmd systemctl restart realmd || true
  fi
}

join_failure_die() {
  local checkpoint="$1" message="$2"
  warn "${message} Writing failure diagnostics to ${LOG_FILE}."
  diagnostic_dump "$checkpoint"
  die "$message Check DNS, time sync, Kerberos realm, credentials, OU/computer-account state, and ${LOG_FILE}."
}

join_domain() {
  if command_exists realm && realm list 2>/dev/null | grep -qi "domain-name: *${DOMAIN}" && (( FORCE == 0 )); then
    warn "Already joined to $DOMAIN; skipping join. Use --force to attempt another join."
    JOIN_METHOD_USED="realmd"
  else
    case "$METHOD" in
      realmd)
        join_with_realmd || join_failure_die "join-failed-realmd" "realmd join failed."
        JOIN_METHOD_USED="realmd"
        ;;
      adcli)
        join_with_adcli || join_failure_die "join-failed-adcli" "adcli join failed."
        JOIN_METHOD_USED="adcli"
        ;;
      auto)
        if command_exists realm; then
          if join_with_realmd; then
            JOIN_METHOD_USED="realmd"
          else
            warn "realmd join failed; writing diagnostics, then trying adcli fallback."
            diagnostic_dump "join-failed-realmd-before-adcli-fallback"
            join_with_adcli || join_failure_die "join-failed-auto-adcli" "Both realmd and adcli joins failed."
            JOIN_METHOD_USED="adcli"
          fi
        else
          join_with_adcli || join_failure_die "join-failed-auto-adcli" "adcli join failed."
          JOIN_METHOD_USED="adcli"
        fi
        ;;
    esac
  fi

  configure_sssd_options
  configure_auth_stack
  configure_realm_access
  clear_sssd_identity_cache_if_needed
  restart_services
  configure_sudoers
  validate_identity_and_access
  configure_ssh_server
}
verify_join() {
  local fqdn host_principal mapping_value realm_output
  info "Verification: realm/adcli/SSSD/PAM/OpenSSH/Kerberos"
  if (( DRY_RUN )); then
    info "Dry run: post-join verification commands are skipped."
    return 0
  fi

  if command_exists realm; then
    realm_output="$(realm list 2>&1 || true)"
    printf '%s
' "$realm_output" | tee -a "$LOG_FILE" >&2
    [[ -n "$realm_output" ]] || warn "realm list returned no joined realm."
    if [[ -n "$ACCESS_GROUP" && "$JOIN_METHOD_USED" == "realmd" ]]; then
      if grep -Fqi "$ACCESS_GROUP" <<<"$realm_output"; then
        ok "realmd policy lists the expected access group: $ACCESS_GROUP"
      else
        fail "realmd policy does not list the expected access group: $ACCESS_GROUP"
      fi
    fi
  fi

  if command_exists adcli; then
    adcli info "$DOMAIN" 2>&1 | sed 's/^/[adcli] /' | tee -a "$LOG_FILE" >&2 || warn "adcli info failed."
    if adcli testjoin 2>&1 | tee -a "$LOG_FILE" >&2; then
      ok "adcli testjoin validated the machine account."
    else
      fail "adcli testjoin failed; the machine password/keytab may be stale."
    fi
  fi

  if command_exists sssctl; then
    sssctl domain-list 2>&1 | sed 's/^/[sssctl] /' | tee -a "$LOG_FILE" >&2 || true
    sssctl domain-status "$DOMAIN" 2>&1 | sed 's/^/[sssctl] /' | tee -a "$LOG_FILE" >&2 || warn "sssctl domain-status failed."
    sssctl config-check 2>&1 | sed 's/^/[sssctl] /' | tee -a "$LOG_FILE" >&2 || warn "sssctl config-check found issues."
  fi

  if find_sssd_domain_section; then
    mapping_value="$(get_ini_option /etc/sssd/sssd.conf "$SSSD_DOMAIN_SECTION" ldap_id_mapping || true)"
    info "Effective configured ldap_id_mapping: ${mapping_value:-default-True}"
    if [[ "$ID_MAPPING_MODE" == "ad" && "${mapping_value,,}" != "false" ]]; then
      fail "AD uidNumber/gidNumber mode was requested, but ldap_id_mapping is not False."
    elif [[ "$ID_MAPPING_MODE" == "sid" && -n "$mapping_value" && "${mapping_value,,}" != "true" ]]; then
      fail "SID-derived ID mode was requested, but ldap_id_mapping is not True."
    else
      ok "SSSD ID-mapping configuration matches requested mode: $ID_MAPPING_MODE"
    fi
  fi

  validate_identity_and_access

  fqdn="$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)"
  host_principal="host/${fqdn,,}@${REALM}"
  if [[ -r /etc/krb5.keytab ]] && command_exists klist; then
    if klist -kte /etc/krb5.keytab 2>&1 | tee -a "$LOG_FILE" >&2 | grep -Fqi "$host_principal"; then
      ok "Keytab contains the SSH Kerberos host principal: $host_principal"
    else
      fail "Keytab does not contain the expected host principal: $host_principal"
    fi
  else
    fail "/etc/krb5.keytab is missing or klist is unavailable."
  fi

  if (( CONFIGURE_SSH )); then
    sshd -t || fail "sshd configuration syntax check failed."
    sshd -T 2>&1 | grep -Ei \
      '^(usepam|passwordauthentication|gssapiauthentication|gssapicleanupcredentials|authenticationmethods)[[:space:]]' |
      tee -a "$LOG_FILE" >&2 || true
    sshd -T 2>/dev/null | grep -Fqx 'gssapiauthentication yes' ||
      fail "Effective sshd configuration does not enable GSSAPIAuthentication."
    sshd -T 2>/dev/null | grep -Fqx 'usepam yes' ||
      fail "Effective sshd configuration does not enable UsePAM."
  fi
}
reboot_status() {
  if [[ -f /var/run/reboot-required ]]; then
    warn "OS reports reboot required: /var/run/reboot-required"
    REBOOT_RECOMMENDED=1
  fi
  if command_exists needs-restarting; then
    if ! needs-restarting -r >/dev/null 2>&1; then
      warn "needs-restarting reports reboot recommended."
      REBOOT_RECOMMENDED=1
    fi
  fi

  (( NO_REBOOT )) && { info "Reboot suppressed by --no-reboot."; return 0; }
  (( REBOOT_RECOMMENDED )) || { ok "No reboot requirement detected by this script."; return 0; }

  if (( AUTO_REBOOT )); then
    warn "Auto reboot requested; rebooting now."
    run_cmd systemctl reboot
  elif [[ $AUTO -eq 0 ]]; then
    if confirm "Reboot now?" "n"; then
      run_cmd systemctl reboot
    else
      warn "Reboot deferred. Reboot manually if authentication or hostname behavior is inconsistent."
    fi
  else
    warn "Reboot recommended. Rerun with --auto-reboot to reboot automatically, or reboot manually."
  fi
}

summary() {
  local fqdn host_principal password_state
  fqdn="$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)"
  host_principal="host/${fqdn,,}@${REALM}"
  password_state="disabled"
  (( SSH_PASSWORD_AUTH )) && password_state="enabled"

  cat <<SUMMARY | tee -a "$LOG_FILE" >&2

${BOLD}Summary${RESET}
  Domain:               ${DOMAIN}
  Realm:                ${REALM}
  Requested method:     ${METHOD}
  Join method used:     ${JOIN_METHOD_USED:-unknown}
  Runtime:              ${VIRT_TYPE:-unknown} (container=${IS_CONTAINER}, lxc=${IS_LXC})
  Computer name:        ${COMPUTER_NAME}
  Hostname/FQDN:        ${fqdn}
  DNS configured:       ${CONFIGURE_DNS}
  Home dirs enabled:    ${CREATE_HOME_DIRS}
  FQDN login names:     ${USE_FQDN_NAMES}
  ID mapping mode:      ${ID_MAPPING_MODE}
  Expected UID/GID:     ${EXPECT_UID:-not specified}/${EXPECT_GID:-not specified}
  Access group:         ${ACCESS_GROUP:-permit-all or default realm policy}
  Sudo group:           ${SUDO_GROUP:-not configured}
  SSH configured:       ${CONFIGURE_SSH}
  SSH password auth:    ${password_state}
  Kerberos SSH SPN:     ${host_principal}
  Cleanup auto:         ${CLEANUP_STALE_STATE}
  Log:                  ${LOG_FILE}
  Backups:              ${BACKUP_DIR}

Important ID-mapping rule:
  sid mode -> SSSD derives UID/GID values from AD objectSID.
  ad mode  -> SSSD uses AD uidNumber/gidNumber; users without those values will not resolve.
  In ad mode, a user's gidNumber must match a group object's gidNumber.

Server checks:
  realm list
  adcli testjoin
  sssctl config-check
  sssctl domain-status '${DOMAIN}'
  getent passwd '${TEST_USER:-user@domain}'
  id '${TEST_USER:-user@domain}'
  getent group '${ACCESS_GROUP:-group@domain}'
  sssctl user-checks '${TEST_USER:-user@domain}' -s sshd
  klist -kte /etc/krb5.keytab
  sshd -T | grep -Ei '^(usepam|passwordauthentication|gssapiauthentication|authenticationmethods) '

Password-login test from another client:
  ssh -o GSSAPIAuthentication=no -o PubkeyAuthentication=no \
      -o PreferredAuthentications=password \
      -l '${TEST_USER:-user@domain}' '${fqdn}'

Kerberos/GSSAPI test from a client with a valid AD ticket:
  klist
  kvno '${host_principal}'
  ssh -vvv -o GSSAPIAuthentication=yes \
      -o PreferredAuthentications=gssapi-with-mic \
      -l '${TEST_USER:-user@domain}' '${fqdn}'

Windows client note:
  Run the SSH command from the intended AD user's Windows session, use the FQDN,
  and verify 'ssh -G ${fqdn}' shows gssapiauthentication yes. Missing id_rsa files
  are not a Kerberos failure; the client must actually attempt gssapi-with-mic.

Diagnostic log sections:
  grep -E '(\[ERROR\]|\[CLEANUP\]|\[DIAG\]\[(LXC_ENV|DNS|TIME_SYNC|KERBEROS|KERBEROS_PROBE|REALM|SSSD|AUTH_STACK|SSH|JOURNAL|CLEANUP)\])' '${LOG_FILE}'
SUMMARY
}
main() {
  parse_args "$@"
  load_password
  need_root
  init_log
  detect_os

  if (( AUTO == 0 )); then
    interactive_wizard
  else
    normalize_inputs
    [[ -n "$DOMAIN" ]] || die "--auto requires --domain"
    [[ -n "$JOIN_USER" ]] || die "--auto requires --user"
    [[ -n "$JOIN_PASSWORD" || $DRY_RUN -eq 1 ]] || die "--auto requires password via --password-env, --password-file, --password-stdin, or --password"
  fi

  normalize_inputs
  assess_container_environment
  pkg_install
  cleanup_assess_stale_state
  preflight
  join_domain
  verify_join
  diagnostic_dump "post-join-after-verification"
  reboot_status
  summary
  ok "AD join workflow completed."
}

main "$@"
