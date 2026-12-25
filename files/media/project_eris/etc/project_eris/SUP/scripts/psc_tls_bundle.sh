#!/bin/sh

# Runtime TLS trust-bundle management for PSC Store.
# Security model:
# - Download only fixed HTTPS URLs.
# - Verify signed certificate metadata and each PEM's SHA-256.
# - Recover interrupted updates before using the active set.
# - Never execute downloaded content.
# - Journal and verify replacements of the active trust files.

PSC_TLS_KEY_DIR="${PSC_TLS_KEY_DIR:-/media/project_eris/etc/project_eris/SUP/keys}"
PSC_TLS_BUNDLE="${PSC_TLS_BUNDLE:-/tmp/pscstore-ca-bundle.pem}"
PSC_TLS_LOCKDIR="${PSC_TLS_LOCKDIR:-/tmp/pscstore_tls_bundle.lock}"

PSC_CERT_CHANNEL_HELPER="/media/project_eris/etc/project_eris/SUP/scripts/psc_cert_channel.sh"
[ ! -r "$PSC_CERT_CHANNEL_HELPER" ] || . "$PSC_CERT_CHANNEL_HELPER"

psc_tls_log() {
  msg="$*"
  if command -v pe_log >/dev/null 2>&1; then
    pe_log "tls: $msg"
    return 0
  fi
  if [ "${PSCSTORE_LOGGING:-0}" = "1" ]; then
    echo "[tls] $msg"
  fi
  return 0
}

psc_tls_now_epoch() {
  date -u +%s 2>/dev/null
}

psc_tls_time_is_sane() {
  # 2026-01-01 00:00:00 UTC
  min_epoch=1767225600
  now_epoch="$(psc_tls_now_epoch)"
  [ -n "$now_epoch" ] || now_epoch=0
  [ "$now_epoch" -ge "$min_epoch" ] 2>/dev/null
}

psc_tls_network_ready() {
  ip route show default 2>/dev/null | grep -q '^default '
}

psc_tls_sha256_file() {
  file="$1"
  [ -r "$file" ] || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" 2>/dev/null | awk '{print tolower($1)}'
    return $?
  fi
  if command -v busybox >/dev/null 2>&1; then
    busybox sha256sum "$file" 2>/dev/null | awk '{print tolower($1)}'
    return $?
  fi
  return 1
}

psc_tls_hash_matches() {
  file="$1"
  expected="$(printf "%s" "$2" | awk '{print tolower($0)}')"
  got="$(psc_tls_sha256_file "$file")" || return 1
  [ "$got" = "$expected" ]
}

psc_tls_pem_sane() {
  file="$1"
  min_size="$2"
  max_size="$3"
  [ -r "$file" ] || return 1
  sz="$(wc -c < "$file" 2>/dev/null)"
  [ -n "$sz" ] || return 1
  [ "$sz" -ge "$min_size" ] 2>/dev/null || return 1
  [ "$sz" -le "$max_size" ] 2>/dev/null || return 1
  grep -q "^-----BEGIN CERTIFICATE-----" "$file" 2>/dev/null || return 1
  grep -q "^-----END CERTIFICATE-----" "$file" 2>/dev/null || return 1
  return 0
}

psc_tls_pick_curl_bin() {
  if [ -x "/media/project_eris/etc/project_eris/SUP/binaries/psc_curl_static" ]; then
    echo "/media/project_eris/etc/project_eris/SUP/binaries/psc_curl_static"
    return 0
  fi
  if command -v curl >/dev/null 2>&1; then
    echo "curl"
    return 0
  fi
  return 1
}

psc_tls_write_placeholder() {
  placeholder="$(mktemp /tmp/psc_tls_placeholder_XXXXXX 2>/dev/null)" || return 1
  chmod 0644 "$placeholder" >/dev/null 2>&1 || { rm -f "$placeholder"; return 1; }
  mv -f "$placeholder" "$PSC_TLS_BUNDLE" >/dev/null 2>&1 || { rm -f "$placeholder"; return 1; }
  return 0
}

psc_tls_prepare_bundle() {
  # Project Eris may still have these functions loaded after uninstall.
  [ -r "$PSC_CERT_CHANNEL_HELPER" ] && [ -d "$PSC_TLS_KEY_DIR" ] || return 1
  if ! mkdir "$PSC_TLS_LOCKDIR" >/dev/null 2>&1; then
    psc_tls_log 'certificate preparation already in progress'
    return 1
  fi

  rc=1
  if command -v psc_cert_prepare >/dev/null 2>&1 && psc_cert_prepare "${1:-refresh}"; then
    rc=0
  else
    psc_tls_log 'no verified signed certificate bundle available'
  fi

  rmdir "$PSC_TLS_LOCKDIR" >/dev/null 2>&1 || true
  return "$rc"
}
