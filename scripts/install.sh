#!/usr/bin/env bash
# NEP installer: downloads a release binary, verifies it against SHA256SUMS,
# installs it as `nepd` and links `nep` to it.
#
#   curl -fsSL https://raw.githubusercontent.com/creditbird/nep/main/scripts/install.sh | bash
#
# Environment:
#   NEP_VERSION      Release tag to install (default: latest)
#   NEP_INSTALL_DIR  Target directory (default: $HOME/.local/bin)
#   NEP_BASE_URL     Directory URL holding the assets (mirrors and tests)
set -euo pipefail

fail() {
  echo "nep install: $*" >&2
  exit 1
}

detect_asset() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"
  case "${os}/${arch}" in
    Linux/x86_64 | Linux/amd64) echo "nepd-x86_64" ;;
    Linux/aarch64 | Linux/arm64) echo "nepd-aarch64" ;;
    Darwin/*) fail "macOS is not supported yet: https://github.com/creditbird/nep/issues/25" ;;
    MINGW*/* | MSYS*/* | CYGWIN*/* | Windows*/*) fail "this script does not install on Windows (detected ${os}/${arch}); download nepd-x86_64-windows.exe and its DLLs as described in https://github.com/creditbird/nep#windows-x86_64" ;;
    *) fail "unsupported platform: ${os}/${arch} (prebuilt binaries exist for Linux x86_64 and aarch64)" ;;
  esac
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    fail "sha256sum or shasum is required"
  fi
}

tmp_dir=""
stage=""
cleanup() {
  if [[ -n "$stage" ]]; then
    rm -f -- "$stage"
  fi
  if [[ -n "$tmp_dir" ]]; then
    rm -rf -- "$tmp_dir"
  fi
}

main() {
  command -v curl >/dev/null 2>&1 || fail "curl is required"

  local version="${NEP_VERSION:-latest}"
  local dir="${NEP_INSTALL_DIR:-${HOME}/.local/bin}"
  local base="${NEP_BASE_URL:-}"
  if [[ -z "$base" ]]; then
    if [[ "$version" == "latest" ]]; then
      base="https://github.com/creditbird/nep/releases/latest/download"
    else
      base="https://github.com/creditbird/nep/releases/download/${version}"
    fi
  fi

  local asset
  asset="$(detect_asset)"
  tmp_dir="$(mktemp -d)"
  trap cleanup EXIT

  curl -fsSL -o "${tmp_dir}/${asset}" "${base}/${asset}" || fail "download failed: ${base}/${asset}"
  curl -fsSL -o "${tmp_dir}/SHA256SUMS" "${base}/SHA256SUMS" || fail "download failed: ${base}/SHA256SUMS"

  local expected actual
  expected="$(awk -v name="$asset" '$2 == name || $2 == "*" name {print $1; exit}' "${tmp_dir}/SHA256SUMS")"
  [[ -n "$expected" ]] || fail "SHA256SUMS has no entry for ${asset}"
  actual="$(sha256_of "${tmp_dir}/${asset}")"
  [[ "$actual" == "$expected" ]] || fail "checksum mismatch for ${asset}; nothing was installed"

  mkdir -p "$dir"
  # Stage next to the target via mktemp so the final rename is atomic and symlink-safe.
  stage="$(mktemp "${dir}/.nepd.new.XXXXXX")"
  cp "${tmp_dir}/${asset}" "$stage"
  chmod 755 "$stage"
  mv -f -- "$stage" "${dir}/nepd"
  stage=""
  ln -sfn nepd "${dir}/nep"

  echo "Installed ${asset} to ${dir}/nepd (alias: ${dir}/nep)"
  case ":${PATH}:" in
    *":${dir}:"*) ;;
    *) echo "Add ${dir} to your PATH to run \`nep\`." ;;
  esac
}

main "$@"
