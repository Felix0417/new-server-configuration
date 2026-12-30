#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2034
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
# shellcheck source=../../lib/ssh.sh
source "$REPO_ROOT/lib/ssh.sh"
# shellcheck source=../../lib/system.sh
source "$REPO_ROOT/lib/system.sh"
# shellcheck source=../../lib/admin.sh
source "$REPO_ROOT/lib/admin.sh"
# shellcheck source=../../lib/verify.sh
source "$REPO_ROOT/lib/verify.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TMP_DIR"' EXIT
TESTS=0
FAILED=0

pass() {
  TESTS=$((TESTS + 1))
  printf 'ok %d - %s\n' "$TESTS" "$1"
}

fail() {
  TESTS=$((TESTS + 1))
  FAILED=$((FAILED + 1))
  printf 'not ok %d - %s\n' "$TESTS" "$1" >&2
}

check_true() {
  local description="$1"
  shift
  if "$@"; then
    pass "$description"
  else
    fail "$description"
  fi
}

check_false() {
  local description="$1"
  shift
  if "$@"; then
    fail "$description"
  else
    pass "$description"
  fi
}

assert_eq() {
  local expected="$1" actual="$2" description="$3"
  if [[ $actual == "$expected" ]]; then
    pass "$description"
  else
    fail "$description (expected: $expected, actual: $actual)"
  fi
}

# Username validation.
check_true "accepts a normal username" valid_username "ops-admin_1"
check_false "rejects root" valid_username "root"
check_false "rejects uppercase" valid_username "Admin"
check_false "rejects shell/glob characters" valid_username "admin;reboot"
check_false "rejects a leading dash" valid_username "-admin"

# Verification helper must have a defined challenge directory prefix under set -u.
if [[ -n ${CHALLENGE_PREFIX:-} ]]; then
  pass "challenge directory prefix is defined"
else
  fail "challenge directory prefix is defined"
fi
if login_line_to_ip "ops-admin" "Accepted publickey for ops-admin from 203.0.113.10 port 2222 ssh2: ED25519 SHA256:test"; then
  assert_eq "203.0.113.10" "$LOGIN_SOURCE_IP" "extracts operator IP from an SSH login line"
else
  fail "extracts operator IP from an SSH login line"
fi
if login_line_to_ip "ops-admin" "Accepted publickey for ops-admin from hostname.example port 22 ssh2: ED25519 SHA256:test"; then
  assert_eq "" "${LOGIN_SOURCE_IP}" "accepts a hostname in logs without treating it as an IP"
else
  fail "accepts a hostname in logs without treating it as an IP"
fi

# Public-key handling with freshly generated keys.
ssh-keygen -q -t ed25519 -N '' -f "$TMP_DIR/ed25519"
ed_key="$(cat "$TMP_DIR/ed25519.pub")"
if validate_public_key "$ed_key"; then
  pass "accepts an ed25519 public key"
else
  fail "accepts an ed25519 public key"
fi
assert_eq "256" "$VALID_KEY_BITS" "reports ed25519 key size"
if [[ $VALID_KEY_FINGERPRINT == SHA256:* ]]; then
  pass "reports SHA256 fingerprint"
else
  fail "reports SHA256 fingerprint"
fi

check_false "rejects a key with authorized_keys options" validate_public_key "command=\"/bin/true\" $ed_key"
check_false "rejects private key material" validate_public_key "-----BEGIN OPENSSH PRIVATE KEY-----"

ssh-keygen -q -t rsa -b 2048 -N '' -f "$TMP_DIR/rsa2048"
rsa_key="$(cat "$TMP_DIR/rsa2048.pub")"
check_false "rejects RSA shorter than 3072 bits" validate_public_key "$rsa_key"

# Rendered policy checks.
policy="$(render_ssh_hardening "ops-admin_1")"
if ! grep -q '__ADMIN__' <<<"$policy"; then
  pass "renders the administrator placeholder"
else
  fail "renders the administrator placeholder"
fi
for directive in \
  'PasswordAuthentication no' \
  'KbdInteractiveAuthentication no' \
  'AuthenticationMethods publickey' \
  'PermitRootLogin no' \
  'UseDNS no' \
  'MaxAuthTries 3' \
  'MaxSessions 3' \
  'LoginGraceTime 15m' \
  'AllowUsers ops-admin_1'; do
  if grep -Fxq "$directive" <<<"$policy"; then
    pass "policy contains: $directive"
  else
    fail "policy contains: $directive"
  fi
done
if grep -Eq '^PasswordAuthentication yes' <<<"$policy"; then
  fail "policy never enables password authentication"
else
  pass "policy never enables password authentication"
fi
if grep -Eq '^AllowUsers .+ ' <<<"$policy"; then
  fail "policy allowlist contains only one account"
else
  pass "policy allowlist contains only one account"
fi

# Validate the effective-policy parser with a mocked sshd output.
mock_ssh_effective() {
  local password="no" extra="" maxsessions="3" logingracetime="900"
  if [[ ${MOCK_SSH_MODE:-good} == "password" ]]; then
    password="yes"
  fi
  if [[ ${MOCK_SSH_MODE:-good} == "extra" ]]; then
    extra="allowusers another-admin"
  fi
  if [[ ${MOCK_SSH_MODE:-good} == "sessions" ]]; then
    maxsessions="10"
  fi
  if [[ ${MOCK_SSH_MODE:-good} == "grace" ]]; then
    logingracetime="120"
  fi
  cat <<EOF
passwordauthentication $password
kbdinteractiveauthentication no
pubkeyauthentication yes
authenticationmethods publickey
permitrootlogin no
permitemptypasswords no
maxauthtries 3
maxsessions $maxsessions
logingracetime $logingracetime
permituserenvironment no
usedns no
authorizedkeysfile .ssh/authorized_keys .ssh/authorized_keys2
allowgroups
port 2222
allowusers ops-admin
$extra
EOF
}
sshd() { :; }
sshd_effective() { mock_ssh_effective; }
STATE_ADMIN="ops-admin"
SSH_PORT="2222"

MOCK_SSH_MODE=good
check_true "accepts a compliant effective sshd policy" ssh_config_is_hardened
MOCK_SSH_MODE=password
check_false "rejects effective PasswordAuthentication yes" ssh_config_is_hardened
MOCK_SSH_MODE=extra
check_false "rejects an extra AllowUsers entry" ssh_config_is_hardened
MOCK_SSH_MODE=sessions
check_false "rejects MaxSessions above the managed limit" ssh_config_is_hardened
MOCK_SSH_MODE=grace
check_false "rejects an unexpected LoginGraceTime" ssh_config_is_hardened

# Port detection must cover sshd listeners and systemd socket activation.
check_false "rejects a non-sshd process as an SSH listener" ssh_listener_pid_is_sshd "$$"
ssh_listener_pid_is_sshd() { return 0; }
ss() {
  case "${MOCK_SS_MODE:-daemon}" in
    daemon)
      printf '%s\n' 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))'
      printf '%s\n' 'LISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=1,fd=4))'
      printf '%s\n' 'LISTEN 0 128 0.0.0.0:8080 0.0.0.0:* users:(("nginx",pid=2,fd=3))'
      ;;
    socket) printf '%s\n' 'LISTEN 0 128 0.0.0.0:2200 0.0.0.0:* users:(("systemd",pid=1,fd=10))' ;;
    none) : ;;
  esac
}
systemctl() {
  case "$*" in
    *"is-active --quiet ssh.socket"*) [[ ${MOCK_SS_MODE:-daemon} == socket ]] ;;
    *"show ssh.socket -p Listen --value"*) printf '%s' '0.0.0.0:2200 (Stream) [::]:2200 (Stream)' ;;
    *) return 1 ;;
  esac
}
MOCK_SS_MODE=daemon
assert_eq "22 2222" "$(read_ssh_ports)" "detects multiple daemon SSH ports"
MOCK_SS_MODE=socket
assert_eq "2200" "$(read_ssh_ports)" "detects systemd socket-activated SSH port"
MOCK_SS_MODE=none
check_false "fails when no SSH listeners are found" read_ssh_ports

# Login proof must match the enrolled key fingerprint, not just the username.
journal_available() { return 0; }
journalctl() {
  printf '%s\n' 'Accepted publickey for ops-admin from 203.0.113.7 port 50000 ssh2: ED25519 SHA256:enrolled-fingerprint'
}
if find_new_publickey_login "ops-admin" 0 "" "SHA256:enrolled-fingerprint"; then
  assert_eq "203.0.113.7" "$LOGIN_SOURCE_IP" "accepts login only with enrolled fingerprint"
else
  fail "accepts login only with enrolled fingerprint"
fi
check_false "rejects a login made with a different key fingerprint" \
  find_new_publickey_login "ops-admin" 0 "" "SHA256:other-fingerprint"

# The full entrypoint must remain parseable and its help must work without root.
if help_output="$(bash "$REPO_ROOT/setup.sh" --help 2>&1)" && grep -Fq 'Параметры:' <<<"$help_output"; then
  pass "setup.sh --help runs without root"
else
  fail "setup.sh --help runs without root"
fi

# UFW block action is required for the fail2ban jail.
if grep -Fxq 'banaction = ufw' "$REPO_ROOT/templates/fail2ban-sshd.local"; then
  pass "fail2ban template uses UFW"
else
  fail "fail2ban template uses UFW"
fi
if grep -Fq 'ignoreip = 127.0.0.1/8 ::1__ADMIN_IP__' "$REPO_ROOT/templates/fail2ban-sshd.local"; then
  pass "fail2ban template has a managed operator IP placeholder"
else
  fail "fail2ban template has a managed operator IP placeholder"
fi

# Post-install verification and the one-line loader are part of the entrypoint.
if grep -Fq 'tests/acceptance/verify.sh' "$REPO_ROOT/setup.sh" \
  && grep -Fq 'run_post_install_verification || true' "$REPO_ROOT/setup.sh"; then
  pass "setup.sh invokes the acceptance verifier automatically"
else
  fail "setup.sh invokes the acceptance verifier automatically"
fi
if [[ -x $REPO_ROOT/bootstrap.sh ]] && grep -Fq 'archive/refs/heads' "$REPO_ROOT/bootstrap.sh"; then
  pass "bootstrap.sh is executable and downloads the repository archive"
else
  fail "bootstrap.sh is executable and downloads the repository archive"
fi

# The automatic verification function must record both success and failure.
run_auto_verify_case() {
  local wanted="$1" output
  output="$(bash -c '
    set +e
    source "$1/setup.sh" >/dev/null 2>&1
    wanted="$2"
    bash() { return "$wanted"; }
    sleep() { :; }
    section() { :; }
    ok() { :; }
    warn() { :; }
    if run_post_install_verification; then rc=0; else rc=$?; fi
    printf "%s %s %s" "$rc" "$POSTCHECK_RAN" "$POSTCHECK_FAILED"
  ' _ "$REPO_ROOT" "$wanted")"
  printf '%s' "$output"
}
assert_eq "0 1 0" "$(run_auto_verify_case 0)" "auto verification records success"
assert_eq "1 1 1" "$(run_auto_verify_case 1)" "auto verification records failure"

printf '\n%d tests, %d failed\n' "$TESTS" "$FAILED"
((FAILED == 0))
