#!/bin/sh
#
# Add new SSH signing keys from GitHub to the allowed_signers files.
#
# This script is only for working in the dotfiles repo. It is listed in
# .chezmoiignore, so chezmoi never copies it to the home folder.
#
# It handles both accounts from .chezmoi.toml.tmpl:
#
#   github_user          -> private_dot_config/git/private_allowed_signers
#   github_machine_user  -> private_dot_config/git/private_allowed_signers_machine
#
# The user names and the principals (github_user_email and
# github_machine_user_email) are read with "chezmoi data". Signing keys come
# from "gh api users/<user>/ssh_signing_keys", so the request is
# authenticated and does not hit the anonymous rate limit.
#
# The files stay the source of truth. Their order sets which key the
# signing-key-command prefers, so existing lines are never moved or removed:
#
#   - A key on GitHub that is missing from the file is appended at the end.
#     Its GitHub title becomes the comment, with unusual characters turned
#     into "-".
#   - A key in the file that is no longer on GitHub is kept and only
#     reported. Removing a retired key is a decision to make by hand, because
#     it stops old commits signed with that key from verifying.
#
# Usage: update-allowed-signers.sh [--write]
#
#   (no option)  Show a diff of what would change. Nothing is written.
#   --write      Apply the changes to the files.
#
# Nothing is written if any step fails, for example when gh cannot reach
# GitHub or GitHub returns no keys for an account. Review the diff and commit
# the result the usual way. This script never commits.

set -eu

die() {
  echo "update-allowed-signers: $*" >&2
  exit 1
}

write=0
case "${1:-}" in
  "") ;;
  --write) write=1 ;;
  *)
    echo "usage: $0 [--write]" >&2
    exit 2
    ;;
esac

for tool in chezmoi gh jq; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done

repo=$(cd "$(dirname "$0")" && pwd)
signers_dir=private_dot_config/git

tab=$(printf '\t')
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

data=$(chezmoi data --format=json) || die "chezmoi data failed"

# get KEY: print one value from the chezmoi data, or stop if it is missing.
get() {
  printf '%s\n' "$data" |
    jq -er --arg k "$1" '.[$k] | strings | select(length > 0)' ||
    die "$1 is missing from the chezmoi data (see .chezmoi.toml.tmpl)"
}

# fingerprint KEY: print the SHA256 fingerprint of a "<type> <base64>" key,
# or nothing if ssh-keygen is not available or cannot read it.
fingerprint() {
  printf '%s\n' "$1" | ssh-keygen -lf - 2>/dev/null | awk '{ print $2 }'
}

# prepare NAME USER PRINCIPAL FILE
#
# Build the new content of FILE for the GitHub account USER. Files in $tmp
# hold the result:
#
#   NAME.new      the new content of FILE
#   NAME.added    one line per key appended, for the report
#   NAME.missing  one line per key kept that is not on GitHub, for the report
prepare() {
  name=$1
  user=$2
  principal=$3
  file=$4

  case $user in
    "" | *[!A-Za-z0-9-]*) die "unexpected GitHub user name: $user" ;;
  esac
  [ -r "$file" ] || die "cannot read $file"

  # One line per signing key: "<type> <base64>", a tab, then the title.
  gh api --hostname github.com --paginate \
    "users/$user/ssh_signing_keys" \
    --jq '.[] | [.key, (.title // "")] | @tsv' >"$tmp/$name.remote" ||
    die "gh could not list the signing keys of $user"
  [ -s "$tmp/$name.remote" ] ||
    die "GitHub returned no signing keys for $user, not changing $file"

  # One line per key in the file: "<type> <base64>", a tab, then the comment.
  # The scan is the same as in the signing-key-command: options before the
  # key vary, so look for the first field that is a key type.
  awk '
    /^[[:space:]]*(#|$)/ { next }
    {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^(ssh-|ecdsa-|sk-)/ && (i + 1) <= NF) {
          comment = ""
          for (j = i + 2; j <= NF; j++) {
            comment = comment (j > i + 2 ? " " : "") $j
          }
          print $i " " $(i + 1) "\t" comment
          break
        }
      }
    }
  ' "$file" >"$tmp/$name.local"

  cut -f1 "$tmp/$name.local" >"$tmp/$name.local-keys"
  cut -f1 "$tmp/$name.remote" >"$tmp/$name.remote-keys"

  # Start from the current file so existing lines keep their order. It stays
  # byte for byte the same unless a key is appended.
  cp "$file" "$tmp/$name.new"
  appended=0
  : >"$tmp/$name.added"
  : >"$tmp/$name.missing"

  while IFS=$tab read -r key title; do
    # Never write something odd into a trust file.
    printf '%s\n' "$key" |
      grep -Eq '^(ssh-|ecdsa-|sk-)[A-Za-z0-9@.-]+ [A-Za-z0-9+/]+=*$' ||
      die "unexpected key format from GitHub for $user"

    grep -qxF -- "$key" "$tmp/$name.local-keys" && continue

    if [ "$appended" -eq 0 ]; then
      # Drop blank lines at the end (and add a missing final newline), so
      # the new keys follow the last key directly.
      awk '
        /^[[:space:]]*$/ { blank++; next }
        { for (; blank > 0; blank--) print ""; print }
      ' "$tmp/$name.new" >"$tmp/$name.trimmed"
      mv "$tmp/$name.trimmed" "$tmp/$name.new"
      appended=1
    fi

    comment=$(printf '%s' "$title" | tr -c 'A-Za-z0-9._@+-' '-' |
      tr -s '-' | sed 's/^-//; s/-$//')
    printf '%s namespaces="git" %s%s\n' "$principal" "$key" \
      "${comment:+ $comment}" >>"$tmp/$name.new"
    echo "$(fingerprint "$key") ${title:-(no title)}" >>"$tmp/$name.added"
  done <"$tmp/$name.remote"

  while IFS=$tab read -r key comment; do
    grep -qxF -- "$key" "$tmp/$name.remote-keys" && continue
    echo "$(fingerprint "$key") ${comment:-(no comment)}" >>"$tmp/$name.missing"
  done <"$tmp/$name.local"
}

# report NAME USER FILE: show what prepare found for one file.
report() {
  name=$1
  user=$2
  file=$3

  echo "== $user: $file"
  if cmp -s "$file" "$tmp/$name.new"; then
    echo "up to date"
  else
    diff -u --label "$file" --label "$file (new)" "$file" "$tmp/$name.new" ||
      true
    sed 's/^/added from GitHub: /' "$tmp/$name.added"
  fi
  sed 's/^/kept, not on GitHub: /' "$tmp/$name.missing"
  echo
}

# Prepare both files before writing either, so a failure on the second
# account cannot leave the first one changed.
# The shell has no local variables, so these names differ from the ones used
# inside the functions above.
main_user=$(get github_user)
main_principal=$(get github_user_email)
machine_user=$(get github_machine_user)
machine_principal=$(get github_machine_user_email)

main_file=$repo/$signers_dir/private_allowed_signers
machine_file=$repo/$signers_dir/private_allowed_signers_machine

prepare main "$main_user" "$main_principal" "$main_file"
prepare machine "$machine_user" "$machine_principal" "$machine_file"

cd "$repo"
report main "$main_user" "$signers_dir/private_allowed_signers"
report machine "$machine_user" "$signers_dir/private_allowed_signers_machine"

changed=0
for name in main machine; do
  eval "file=\$${name}_file"
  cmp -s "$file" "$tmp/$name.new" && continue
  changed=1
  if [ "$write" -eq 1 ]; then
    cat "$tmp/$name.new" >"$file"
    echo "wrote $file"
  fi
done

if [ "$changed" -eq 1 ] && [ "$write" -eq 0 ]; then
  echo "Nothing was written. Run again with --write to apply."
fi
