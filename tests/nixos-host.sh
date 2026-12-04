#!/usr/bin/env bash
# An Incus host need not be Debian. On NixOS there is no apt-get: ensure_whiptail
# ran apt_update_safe three times, failed `apt-get install` with 127 and ended
# the run before anything was created. And a ct script that only asks for its
# OS on Proxmox VE (`command -v pveversion`) reached base_settings with var_os
# unset, where `[ -z "$var_os" ]` stopped it under set -u.
set -uo pipefail

CORE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
eval "$(awk '/^_cs_host_is_nixos\(\) \{/,/^}/' "$CORE_DIR/core/core.func")"
eval "$(awk '/^_cs_host_nix_build\(\) \{/,/^}/' "$CORE_DIR/core/core.func")"
eval "$(awk '/^_cs_host_nix_provide\(\) \{/,/^}/' "$CORE_DIR/core/core.func")"
eval "$(awk '/^_cs_host_pkg_install\(\) \{/,/^}/' "$CORE_DIR/core/core.func")"

passed=0 failed=0
expect() {
  if [[ "$2" == "$3" ]]; then
    echo "PASS $1"
    passed=$((passed + 1))
  else
    echo "FAIL $1: expected <$2>, got <$3>" >&2
    failed=$((failed + 1))
  fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A host with only the commands we hand it.
host_path() {
  local d="$1"
  shift
  mkdir -p "$d"
  local c
  for c in "$@"; do ln -sf "$(command -v "$c")" "$d/$c"; done
}
BASE_CMDS=(bash env mkdir ln id dirname cat printf true chmod)

# --- NixOS: nix builds the package, apt is never tried -----------------------
nixbin="$tmp/nixos/bin"
host_path "$nixbin" "${BASE_CMDS[@]}"
cat >"$nixbin/nix" <<'EOF'
#!/usr/bin/env bash
# stub: `nix ... build --out-link <link> nixpkgs#<attr>`
while (($#)); do
  case "$1" in
  --out-link) link="$2"; shift ;;
  nixpkgs#*) attr="${1#nixpkgs#}" ;;
  esac
  shift
done
echo "$attr" >>"$NIX_LOG"
mkdir -p "$link/bin"
printf '#!/bin/sh\necho stub\n' >"$link/bin/whiptail"
chmod +x "$link/bin/whiptail"
EOF
cat >"$nixbin/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >>"$NIX_LOG"
exit 1
EOF
chmod +x "$nixbin/nix" "$nixbin/apt-get"
rm -f "$nixbin/apt-get" # NixOS has none; the stub only records a mistake

out="$(
  export PATH="$nixbin" HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" NIX_LOG="$tmp/nix.log"
  _cs_host_is_nixos() { return 0; }
  _cs_host_pkg_install whiptail apt=whiptail nix=newt && command -v whiptail
)"
expect "NixOS: whiptail comes from the nix build, on PATH" "$tmp/config/community-scripts/nix/newt/bin/whiptail" "$out"
expect "NixOS: built nixpkgs#newt once" "newt" "$(cat "$tmp/nix.log" 2>/dev/null)"

: >"$tmp/nix.log"
(
  export PATH="$nixbin" HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" NIX_LOG="$tmp/nix.log"
  _cs_host_is_nixos() { return 0; }
  _cs_host_pkg_install whiptail apt=whiptail nix=newt
) >/dev/null
expect "NixOS: a second run reuses the build" "" "$(cat "$tmp/nix.log")"

rc=0
(
  export PATH="$nixbin" HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/config" NIX_LOG="$tmp/nix.log"
  _cs_host_is_nixos() { return 0; }
  _cs_host_pkg_install sometool apt=sometool
) >/dev/null 2>&1 || rc=$?
expect "NixOS: no nix= entry fails cleanly instead of trying apt" "1" "$rc"

# --- community_scripts_dir missing (VM path): never builds into /nix ----------
out="$(
  export PATH="$nixbin" HOME="$tmp/home2" XDG_CONFIG_HOME="" NIX_LOG="$tmp/nix.log"
  unset -f community_scripts_dir 2>/dev/null
  _cs_host_nix_build newt
)"
expect "without community_scripts_dir the build goes under HOME" "$tmp/home2/.config/community-scripts/nix/newt" "$out"

# --- Debian as root: apt-get with the apt= name --------------------------------
debbin="$tmp/debian/bin"
host_path "$debbin" "${BASE_CMDS[@]}"
cat >"$debbin/apt-get" <<EOF
#!/usr/bin/env bash
echo "apt-get \$*" >>"$tmp/apt.log"
if [[ "\$1" == install ]]; then
  printf '#!/bin/sh\n' >"$debbin/whiptail"
  chmod +x "$debbin/whiptail"
fi
EOF
chmod +x "$debbin/apt-get"
unlink "$debbin/id" # a link to the real id: replace it, never write through it
cat >"$debbin/id" <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
chmod +x "$debbin/id"

rc=0
(
  PATH="$debbin"
  _cs_host_is_nixos() { return 1; }
  _cs_host_pkg_install whiptail apt=whiptail nix=newt
) || rc=$?
expect "Debian: installs with apt-get and succeeds" "0" "$rc"
expect "Debian: apt-get install names the apt package" "1" "$(grep -c 'install -y -qq whiptail' "$tmp/apt.log")"

# --- no package manager, not NixOS: fails without exiting ----------------------
barebin="$tmp/bare/bin"
host_path "$barebin" "${BASE_CMDS[@]}"
rc=0
(
  PATH="$barebin"
  _cs_host_is_nixos() { return 1; }
  _cs_host_pkg_install whiptail apt=whiptail
  echo "still running"
) >"$tmp/bare.out" 2>&1 || rc=$?
expect "no package manager: returns 1 and the caller decides" "still running" "$(cat "$tmp/bare.out")"

# --- base_settings with var_os unset under set -u ------------------------------
eval "$(awk '/^base_settings\(\) \{/,/^}/' "$CORE_DIR/ui/defaults.func")"
detect_lxc_platform() { echo incus; }
get_valid_container_id() { echo 100; }
resolve_os_version() { echo "os=${var_os} version=${var_version}"; }
msg_info() { :; }
msg_ok() { :; }
msg_warn() { :; }
msg_error() { :; }
msg_custom() { :; }
out="$(
  set -u
  unset var_os var_version
  NSAPP=adguard NEXTID=adguard timezone=Etc/UTC
  base_settings 2>&1
  echo "rc=$?"
)"
expect "base_settings without var_os takes the Debian defaults" "os=debian version=12" "$(grep '^os=' <<<"$out")"
expect "base_settings without var_os does not stop the run" "rc=0" "$(tail -n1 <<<"$out")"

printf '%s passed, %s failed\n' "$passed" "$failed"
((failed == 0))
