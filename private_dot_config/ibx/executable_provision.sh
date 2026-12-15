#!/usr/bin/env bash
# provision.sh - setup steps inside an ibx VM. RUNS IN THE GUEST, from /tmp/ibx,
# where ibx pushes it (together with the kit folders) before every run:
#
#   provision.sh apt DIR...    as root:  install the apt.txt of each kit folder
#   provision.sh kit DIR...    as user:  install the brew.txt of each kit folder
#                                        (Homebrew first, if the VM has none yet)
#   provision.sh finish        as user:  the steps that are not package lists, the
#                                        skill packages and the dotfiles
#   provision.sh sanitize      as root:  make the VM safe to publish as an image
#
# finish and sanitize are used by `ibx image build` only. Based on
# /code/ada/bin/provision.sh.
set -euo pipefail

die() { echo "provision.sh: $*" >&2; exit 1; }

# brew's "ask mode" waits for a confirmation whenever a terminal is attached,
# which would block an unattended run for ever.
export HOMEBREW_NO_ASK=1 NONINTERACTIVE=1

ensure_brew() {
  if [ ! -d /home/linuxbrew/.linuxbrew ]; then
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi
  grep -q 'brew shellenv' "$HOME/.bashrc" 2>/dev/null ||
    echo 'eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"' >>"$HOME/.bashrc"
  eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
}

# apt.txt: package names separated by white space or newlines, # starts a comment.
apt_kit() {
  [ "$(id -u)" = 0 ] || die "apt needs root"
  local pkgs=() dir file line
  for dir; do
    file=$dir/apt.txt
    [ -f "$file" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%%#*}
      # shellcheck disable=SC2206  # words on purpose
      pkgs+=($line)
    done <"$file"
  done
  [ ${#pkgs[@]} -gt 0 ] || return 0
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y "${pkgs[@]}"
}

# brew.txt: one package per line, "cask <name>" for a cask, # starts a comment.
# Only what is missing is installed, so a second run costs a few seconds.
brew_kit() {
  local dir file line word formulae=() casks=() missing_f=() missing_c=() have
  for dir; do
    file=$dir/brew.txt
    [ -f "$file" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%%#*}
      # shellcheck disable=SC2206  # words on purpose
      set -- $line
      [ $# -gt 0 ] || continue
      if [ "$1" = cask ]; then
        shift
        casks+=("$@")
      else
        formulae+=("$@")
      fi
    done <"$file"
  done
  have=$'\n'$(brew list --formula -1; brew list --cask -1)$'\n'
  for word in ${formulae[@]+"${formulae[@]}"}; do
    case $have in *$'\n'"$word"$'\n'*) ;; *) missing_f+=("$word") ;; esac
  done
  for word in ${casks[@]+"${casks[@]}"}; do
    case $have in *$'\n'"$word"$'\n'*) ;; *) missing_c+=("$word") ;; esac
  done
  if [ ${#missing_f[@]} -gt 0 ]; then brew install "${missing_f[@]}"; fi
  if [ ${#missing_c[@]} -gt 0 ]; then brew install --cask "${missing_c[@]}"; fi
}

finish() {
  mkdir -p "$HOME/.local/bin"
  touch "$HOME/.hushlogin"
  eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"

  # Skill packages for claude-code and codex through the skills CLI, each with
  # every skill it contains, globally (the same list as ada).
  local skill_packages=(
    juliusbrussee/caveman
    Fission-AI/OpenSpec
    blader/humanizer
  )
  local have pkg
  have=$(skills list -g --json 2>/dev/null || echo '[]')
  for pkg in "${skill_packages[@]}"; do
    case $have in *"$pkg"*) continue ;; esac
    skills add "$pkg" -s "*" -a claude-code codex -g -y
  done

  # The dotfiles repo is public, so this clone over https needs no agent. The
  # dotfiles then rewrite https to ssh for later fetches. ibx runs chezmoi apply
  # again when a VM is created, because they depend on the hostname.
  if [ ! -d "$HOME/.local/share/chezmoi" ]; then
    chezmoi init --force --apply szkiba/dotfiles
  fi
}

# Everything that must not be copied into the clones: apt caches, ssh host keys,
# shell history, and the cloud-init state with the machine id. The clones then
# run cloud-init as new instances (host name, host keys, disk growth, login key).
sanitize() {
  [ "$(id -u)" = 0 ] || die "sanitize needs root"
  apt-get clean
  rm -rf /var/lib/apt/lists/*
  rm -f /etc/ssh/ssh_host_*
  rm -f /root/.bash_history /home/*/.bash_history
  journalctl --rotate >/dev/null 2>&1 || true
  journalctl --vacuum-time=1s >/dev/null 2>&1 || true
  if ! cloud-init clean --logs --machine-id; then
    cloud-init clean --logs
    : >/etc/machine-id
  fi
  rm -rf /tmp/ibx
}

case ${1:-} in
  apt)
    shift
    apt_kit "$@"
    ;;
  kit)
    shift
    ensure_brew
    brew_kit "$@"
    ;;
  finish)
    finish
    ;;
  sanitize)
    sanitize
    ;;
  *)
    echo "usage: provision.sh apt DIR... | kit DIR... | finish | sanitize" >&2
    exit 2
    ;;
esac
