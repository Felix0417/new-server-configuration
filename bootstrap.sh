#!/usr/bin/env bash
# One-command loader: download the repository tarball and run setup.sh.
# Intended for an interactive root shell, either directly or via ssh -tt.
set -Eeuo pipefail
umask 077

REPO_OWNER="${SERVER_SETUP_OWNER:-Felix0417}"
REPO_NAME="${SERVER_SETUP_REPO:-new-server-configuration}"
REF="${SERVER_SETUP_REF:-from-ai}"
BASE_URL="${SERVER_SETUP_GITHUB:-https://github.com/${REPO_OWNER}/${REPO_NAME}}"

die() {
  printf 'bootstrap: %s\n' "$*" >&2
  exit 1
}

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  die "запустите от root: curl ... | sudo bash"
fi
if [[ ! -r /dev/tty ]]; then
  die "нужен интерактивный TTY: используйте ssh -tt или обычный терминал"
fi

command -v tar >/dev/null 2>&1 || die "не найден tar"
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
  die "нужен curl или wget"
fi

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
archive="$tmp/repo.tar.gz"
url="${BASE_URL}/archive/refs/heads/${REF}.tar.gz"

if command -v curl >/dev/null 2>&1; then
  curl -fsSL --retry 3 --connect-timeout 20 "$url" -o "$archive" || die "не удалось скачать $url"
else
  wget -q --tries=3 --timeout=20 "$url" -O "$archive" || die "не удалось скачать $url"
fi

tar -xzf "$archive" -C "$tmp" || die "не удалось распаковать архив"
repo_dir="$(find "$tmp" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
[[ -n $repo_dir && -f $repo_dir/setup.sh ]] || die "в архиве нет setup.sh"

printf 'bootstrap: запускаю setup.sh (%s, ветка %s)\n' "$repo_dir" "$REF"
bash "$repo_dir/setup.sh" "$@" </dev/tty
