#!/usr/bin/env bash
# PhoneBox provisioning for Linux: install/update PhoneBox, push a central template config, open the firewall.
#
#   curl -fsSL https://raw.githubusercontent.com/n-niverse/phonebox/main/provision/provision.sh | bash
#   curl -fsSL .../provision.sh | bash -s -- --no-phone --template https://example.com/my-config.json
#
# Run as yourself, not root (sudo is used only for the firewall and packages).
# Idempotent: run it again to re-apply the template or update PhoneBox.
#
# Options:
#   --template <url|file>   template config (default: $PHONEBOX_TEMPLATE, else provision/config.template.json in this repo)
#   --lan-cidr <cidr>       optional: allow the Wi-Fi port only from this network (default: open to everyone,
#                           since the firewall lives at the router/edge)
#   --no-firewall           do not touch ufw / firewalld
#   --no-install            only apply the template + firewall (PhoneBox already installed)
#   --no-phone              pass through to setup.sh: skip installing the phone app over USB
#   --dry-run               show what would change; write nothing
#   -h, --help
# Environment: PHONEBOX_TEMPLATE, PHONEBOX_PROVISION_REPO (default n-niverse/phonebox), PHONEBOX_PROVISION_REF (main)
set -euo pipefail

prov_repo="${PHONEBOX_PROVISION_REPO:-n-niverse/phonebox}"
prov_ref="${PHONEBOX_PROVISION_REF:-main}"
upstream_setup="https://raw.githubusercontent.com/ersinkoc/phonebox/main/setup.sh"
template="${PHONEBOX_TEMPLATE:-https://raw.githubusercontent.com/$prov_repo/$prov_ref/provision/config.template.json}"
cidr=""; firewall=1; install=1; dry=0; setup_args=(--yes)

say() { printf '\033[36m==>\033[0m %s\n' "$*"; }
ok()  { printf '    \033[32mOK\033[0m  %s\n' "$*"; }
warn(){ printf '    \033[33m!\033[0m   %s\n' "$*"; }
die() { printf '\n\033[31mProvision stopped: %s\033[0m\n' "$*" >&2; exit 1; }
have(){ command -v "$1" >/dev/null 2>&1; }
fetch(){ if have curl; then curl -fsSL "$1" -o "$2"; else wget -q -O "$2" "$1"; fi; }
run() { if [ "$dry" = 1 ]; then echo "    would run: $*"; else "$@"; fi; }

while [ $# -gt 0 ]; do
  case "$1" in
    --template) [ $# -ge 2 ] || die "--template needs a value"; template="$2"; shift ;;
    --lan-cidr) [ $# -ge 2 ] || die "--lan-cidr needs a value"; cidr="$2"; [ "$cidr" != any ] || cidr=""; shift ;;
    --no-firewall) firewall=0 ;;
    --no-install) install=0 ;;
    --no-phone) setup_args+=(--no-phone) ;;
    --dry-run) dry=1 ;;
    -h|--help) sed -n '2,19p' "$0" 2>/dev/null || true; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

[ "$(id -u)" != 0 ] || die "run as your own user, not root: PhoneBox's settings belong to your account."
[ "$(uname -s)" = Linux ] || die "Linux only (macOS/Windows: run setup.sh / setup.ps1 and copy the template by hand)."
have curl || have wget || die "curl or wget is needed."

tmp="$(mktemp -d "${TMPDIR:-/tmp}/phonebox-provision.XXXXXX")"; trap 'rm -rf "$tmp"' EXIT

# ---- 1. jq (the merge needs it) ---------------------------------------------------------------------------------
if ! have jq; then
  say "Installing jq (needed to merge the template)"
  if   have apt-get; then run sudo apt-get install -y jq
  elif have dnf;     then run sudo dnf install -y jq
  elif have pacman;  then run sudo pacman -S --noconfirm jq
  elif have zypper;  then run sudo zypper install -y jq
  else die "install jq and run again."; fi
  [ "$dry" = 1 ] || have jq || die "jq could not be installed."
fi

# ---- 2. fetch + validate the template ---------------------------------------------------------------------------
say "Template: $template"
case "$template" in
  http://*|https://*) fetch "$template" "$tmp/template.json" || die "could not download the template." ;;
  *) [ -f "$template" ] || die "template file not found: $template"; cp "$template" "$tmp/template.json" ;;
esac
jq -e 'type == "object"' "$tmp/template.json" >/dev/null 2>&1 || die "the template is not a JSON object."
# per-device secrets and the explanatory key never come from the template
jq 'del(._comment) | if .lan then .lan |= del(.token, .webhookToken) else . end' "$tmp/template.json" > "$tmp/overlay.json"
ok "valid ($(jq -r 'keys | join(", ")' "$tmp/overlay.json"))"

# ---- 3. install / update PhoneBox via the upstream setup script -------------------------------------------------
if [ "$install" = 1 ]; then
  say "Running upstream setup.sh"
  if [ "$dry" = 1 ]; then setup_args+=(--dry-run); fi
  fetch "$upstream_setup" "$tmp/setup.sh" || die "could not download setup.sh."
  # --yes answers sudo-using questions too (adb, helpers); setup asks for the sudo password itself if needed
  bash "$tmp/setup.sh" "${setup_args[@]}" --no-start </dev/null || die "setup.sh failed."
fi

# ---- 4. merge the template into config.json --------------------------------------------------------------------
cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}/PhoneBox"; cfg="$cfg_dir/config.json"
say "Applying template to $cfg"
if [ -f "$cfg" ]; then jq -e . "$cfg" >/dev/null 2>&1 || die "$cfg is not plain JSON; fix or remove it first."; base="$cfg"
else echo '{}' > "$tmp/empty.json"; base="$tmp/empty.json"; fi
jq -s '.[0] * .[1]' "$base" "$tmp/overlay.json" > "$tmp/merged.json"
if [ -f "$cfg" ] && cmp -s "$cfg" "$tmp/merged.json"; then ok "already up to date"
elif [ "$dry" = 1 ]; then echo "    would write:"; jq . "$tmp/merged.json" | sed 's/^/      /' | head -40
else
  mkdir -p "$cfg_dir"
  [ ! -f "$cfg" ] || cp "$cfg" "$cfg.bak.$(date +%Y%m%d-%H%M%S)"
  pkill -x PhoneBoxAgent 2>/dev/null || true; systemctl --user stop phonebox.service 2>/dev/null || true  # it rewrites config.json on exit
  install -m 600 "$tmp/merged.json" "$cfg"
  ok "written (previous config backed up next to it)"
fi
port="$(jq -r '.lan.port // 8766' "$tmp/merged.json")"
lan_on="$(jq -r '.lan.enabled // false' "$tmp/merged.json")"

# ---- 5. firewall ------------------------------------------------------------------------------------------------
# Default: open the port to everyone (0.0.0.0). The real firewall is at the router/edge; --lan-cidr narrows it.
if [ "$firewall" = 1 ] && [ "$lan_on" = true ]; then
  say "Firewall: TCP $port for Wi-Fi pairing (${cidr:-from anywhere})"
  if have ufw; then
    st="$(sudo ufw status 2>&1)" || { warn "could not read ufw status (sudo failed?): $st"; st=""; }
    if [ "$dry" = 0 ] && [ -n "$st" ] && ! printf '%s' "$st" | grep -q "Status: active"; then
      warn "ufw is installed but inactive: no rule needed."
    elif [ -n "$cidr" ]; then run sudo ufw allow from "$cidr" to any port "$port" proto tcp comment phonebox
    else run sudo ufw allow "$port/tcp" comment phonebox; fi
    [ "$dry" = 1 ] || sudo ufw status | grep -E "^$port(/tcp)? " | head -3 | sed 's/^/    /' || true
  elif have firewall-cmd && sudo firewall-cmd --state >/dev/null 2>&1; then
    run sudo firewall-cmd --permanent --add-port="$port/tcp"; run sudo firewall-cmd --reload
    ok "firewalld: $port/tcp open"
  else warn "no ufw/firewalld found: nothing to open."; fi
fi

# ---- 6. start ---------------------------------------------------------------------------------------------------
if [ "$dry" = 0 ]; then
  say "Starting PhoneBox"
  if [ -f "$HOME/.config/systemd/user/phonebox.service" ]; then systemctl --user restart phonebox.service
  else nohup "${XDG_DATA_HOME:-$HOME/.local/share}/PhoneBox/app/PhoneBoxAgent" >/dev/null 2>&1 & disown; fi
  for _ in $(seq 1 30); do curl -fsS --max-time 2 http://127.0.0.1:8765/api/info >/dev/null 2>&1 && { ok "running: http://127.0.0.1:8765"; break; }; sleep 0.7; done
fi
say "Done."
