#!/bin/sh
# Signed certificate channel. This file is sourced by psc_tls_bundle.sh.

# Fixed during package preparation. Never select a channel from mutable keys
# or the caller's environment, including during transaction recovery.
psc_cert_channel() { echo production; }

psc_cert_configure() (
  [ "$1" = "$(psc_cert_channel)" ] || exit 1
  keys=$PSC_TLS_KEY_DIR
  case "$1" in
    production)
      # Rebuild the cache only from a verified production bundle. Never
      # authenticate the release server with a leftover local test CA.
      psc_cert_set_valid "$keys" production || exit 1
      [ ! -L "$keys/psc-cert-ca" ] && [ ! -d "$keys/psc-cert-ca" ] || exit 1
      if ! cat "$keys/cacert.pem" "$keys/r12.pem" "$keys/e8.pem" | cmp -s - "$keys/psc-cert-ca"; then
        tmp=$(mktemp -d "$keys/.psc-cert-download.XXXXXXXX") || exit 1
        trap 'rm -rf "$tmp"' EXIT HUP INT TERM
        cat "$keys/cacert.pem" "$keys/r12.pem" "$keys/e8.pem" > "$tmp/trust.pem" || exit 1
        mv -f "$tmp/trust.pem" "$keys/psc-cert-ca" || exit 1
      fi
      ;;
    test)
      [ -s "$keys/psc-cert-ca" ] || exit 1
      ;;
    *) exit 1 ;;
  esac
)

psc_cert_base() {
  [ "$1" = "$(psc_cert_channel)" ] || return 1
  verifier=/media/project_eris/etc/project_eris/SUP/binaries/psc_cert_manifest_verify
  endpoint=$("$verifier" --endpoint) || return 1
  prefix="PSC-CERT-URL|$1|"
  case "$endpoint" in "$prefix"https://?*) cert_base_url=${endpoint#"$prefix"} ;; *) return 1 ;; esac
  case "$1" in
    production)
      printf '%s\n' "$cert_base_url"
      ;;
    test)
      case "$cert_base_url" in https://*) authority=${cert_base_url#https://} ;; *) return 1 ;; esac
      case "$authority" in *:*) test_ip=${authority%:*}; test_port=${authority##*:} ;; *) return 1 ;; esac
      case "$test_ip:$test_port" in *[!0-9.:]*|:*|*:) return 1 ;; esac
      awk -v ip="$test_ip" -v port="$test_port" 'BEGIN {
        if (split(ip, octet, ".") != 4 || port !~ /^[0-9]+$/ || port < 1 || port > 65535) exit 1
        for (i = 1; i <= 4; i++) if (octet[i] !~ /^[0-9]+$/ || octet[i] < 0 || octet[i] > 255) exit 1
      }' || return 1
      printf '%s\n' "$cert_base_url"
      ;;
    *) return 1 ;;
  esac
}

# Only exact, signed entries for the three expected files are accepted.
psc_cert_manifest_valid() (
  dir=$1
  channel=$2
  [ "$channel" = production ] || [ "$(psc_cert_channel)" = test ] || exit 1
  manifest="$dir/manifest.txt"
  signature="$dir/manifest.sig"
  if [ "$dir" = "$PSC_TLS_KEY_DIR" ]; then
    manifest="$dir/cert-manifest.txt"
    signature="$dir/cert-manifest.sig"
  fi
  verifier=/media/project_eris/etc/project_eris/SUP/binaries/psc_cert_manifest_verify
  [ -x "$verifier" ] || exit 1
  "$verifier" "$manifest" "$signature" || exit 1
  awk -F'|' -v channel="$channel" '
    NR == 1 { if (NF != 3 || $1 != "PSC-CERT-1" || $2 != channel || $3 !~ /^[0-9]+$/ || length($3) > 10) exit 1; next }
    NR == 2 { if (NF != 2 || $1 != "cacert.pem") exit 1 }
    NR == 3 { if (NF != 2 || $1 != "r12.pem") exit 1 }
    NR == 4 { if (NF != 2 || $1 != "e8.pem") exit 1 }
    NR > 4 { exit 1 }
    NR >= 2 { if (length($2) != 64 || $2 !~ /^[0123456789abcdef]+$/) exit 1 }
    END { if (NR != 4) exit 1 }
  ' "$manifest"
)

psc_cert_set_valid() (
  dir=$1
  channel=$2
  psc_cert_manifest_valid "$dir" "$channel" || exit 1
  manifest="$dir/manifest.txt"
  [ "$dir" != "$PSC_TLS_KEY_DIR" ] || manifest="$dir/cert-manifest.txt"
  for name in cacert.pem r12.pem e8.pem; do
    hash=$(awk -F'|' -v name="$name" '$1 == name {print $2}' "$manifest")
    psc_tls_hash_matches "$dir/$name" "$hash" || exit 1
    case "$name" in
      cacert.pem) psc_tls_pem_sane "$dir/$name" 10000 2000000 || exit 1 ;;
      *) psc_tls_pem_sane "$dir/$name" 1000 50000 || exit 1 ;;
    esac
  done
)

# Only compare revisions within the same signed channel. Check metadata even
# when the active PEMs need repair. Equal revisions must be byte-identical.
psc_cert_check_revision() (
  candidate=$1
  channel=$2
  reference=$3
  psc_cert_manifest_valid "$reference" "$channel" || exit 0
  current="$reference/manifest.txt"
  [ "$reference" != "$PSC_TLS_KEY_DIR" ] || current="$reference/cert-manifest.txt"
  active_version=$(awk -F'|' 'NR == 1 {print $3}' "$current")
  version=$(awk -F'|' 'NR == 1 {print $3}' "$candidate/manifest.txt")
  [ "$version" -gt "$active_version" ] 2>/dev/null && exit 0
  cmp -s "$candidate/manifest.txt" "$current"
)

psc_cert_revision_allowed() (
  psc_cert_manifest_valid "$1" "$2" || exit 1
  psc_cert_check_revision "$1" "$2" "$PSC_TLS_KEY_DIR"
)

psc_cert_active_channel() (
  channel=$(awk -F'|' 'NR == 1 {print $2}' "$PSC_TLS_KEY_DIR/cert-manifest.txt" 2>/dev/null)
  case "$channel" in production|test) ;; *) exit 1 ;; esac
  psc_cert_set_valid "$PSC_TLS_KEY_DIR" "$channel" || exit 1
  printf '%s\n' "$channel"
)

# Finish a verified staged revision before allowing the active files to be used.
psc_cert_recover() (
  txn="$PSC_TLS_KEY_DIR/.psc-cert-transaction"
  [ -e "$txn" ] || exit 0
  [ -d "$txn" ] && [ ! -L "$txn" ] || exit 1
  candidate="$txn/candidate"
  channel=$(awk -F'|' 'NR == 1 {print $2}' "$candidate/manifest.txt" 2>/dev/null)
  if ! { { [ "$channel" = production ] || [ "$channel" = test ]; } && psc_cert_set_valid "$candidate" "$channel"; }; then
    candidate="$txn/backup"
    channel=$(awk -F'|' 'NR == 1 {print $2}' "$candidate/manifest.txt" 2>/dev/null)
    case "$channel" in production|test) ;; *) exit 1 ;; esac
    psc_cert_set_valid "$candidate" "$channel" || exit 1
    psc_tls_log 'recovering previously verified certificate set'
  fi
  psc_cert_revision_allowed "$candidate" "$channel" || exit 1
  # During recovery the two active metadata files can be from different
  # revisions. The verified backup still supplies the pre-update revision.
  if [ "$candidate" != "$txn/backup" ] && [ -d "$txn/backup" ]; then
    psc_cert_check_revision "$candidate" "$channel" "$txn/backup" || exit 1
  fi
  for name in cacert.pem r12.pem e8.pem; do
    cp "$candidate/$name" "$PSC_TLS_KEY_DIR/.psc-new-$name" || exit 1
    chmod 0644 "$PSC_TLS_KEY_DIR/.psc-new-$name" || exit 1
    sync || exit 1
    mv -f "$PSC_TLS_KEY_DIR/.psc-new-$name" "$PSC_TLS_KEY_DIR/$name" || exit 1
  done
  for name in txt sig; do
    cp "$candidate/manifest.$name" "$PSC_TLS_KEY_DIR/.psc-new-manifest.$name" || exit 1
    chmod 0644 "$PSC_TLS_KEY_DIR/.psc-new-manifest.$name" || exit 1
    sync || exit 1
    mv -f "$PSC_TLS_KEY_DIR/.psc-new-manifest.$name" "$PSC_TLS_KEY_DIR/cert-manifest.$name" || exit 1
  done
  sync || exit 1
  psc_cert_set_valid "$PSC_TLS_KEY_DIR" "$channel" || exit 1
  rm -rf "$txn" || exit 1
  sync || exit 1
  psc_tls_log "signed certificate revision $(awk -F'|' 'NR == 1 {print $3}' "$PSC_TLS_KEY_DIR/cert-manifest.txt") installed ($channel)"
)

psc_cert_install() (
  candidate=$1
  channel=$2
  txn="$PSC_TLS_KEY_DIR/.psc-cert-transaction"
  [ ! -e "$txn" ] || exit 1
  psc_cert_set_valid "$candidate" "$channel" || exit 1
  psc_cert_revision_allowed "$candidate" "$channel" || exit 1
  work=$(mktemp -d "$PSC_TLS_KEY_DIR/.psc-cert-stage.XXXXXXXX") || exit 1
  trap 'rm -rf "$work"' EXIT HUP INT TERM
  mkdir "$work/candidate" || exit 1
  for name in manifest.txt manifest.sig cacert.pem r12.pem e8.pem; do
    cp "$candidate/$name" "$work/candidate/$name" || exit 1
  done
  old_channel=$(psc_cert_active_channel 2>/dev/null || true)
  if [ -n "$old_channel" ]; then
    mkdir "$work/backup" || exit 1
    cp "$PSC_TLS_KEY_DIR/cert-manifest.txt" "$work/backup/manifest.txt" || exit 1
    cp "$PSC_TLS_KEY_DIR/cert-manifest.sig" "$work/backup/manifest.sig" || exit 1
    for name in cacert.pem r12.pem e8.pem; do
      cp "$PSC_TLS_KEY_DIR/$name" "$work/backup/$name" || exit 1
    done
    psc_cert_set_valid "$work/backup" "$old_channel" || exit 1
  fi
  psc_cert_set_valid "$work/candidate" "$channel" || exit 1
  sync || exit 1
  mv "$work" "$txn" || exit 1
  sync || exit 1
  psc_cert_recover
)

# Remove only our known temporary files after journal recovery, retaining any
# unrecognised files that may have been placed in these directories.
psc_cert_clean_orphans() (
  [ ! -e "$PSC_TLS_KEY_DIR/.psc-cert-transaction" ] || exit 1
  for name in cacert.pem r12.pem e8.pem; do rm -f "$PSC_TLS_KEY_DIR/.psc-new-$name" || exit 1; done
  for name in txt sig; do rm -f "$PSC_TLS_KEY_DIR/.psc-new-manifest.$name" || exit 1; done
  for dir in "$PSC_TLS_KEY_DIR"/.psc-cert-stage.* "$PSC_TLS_KEY_DIR"/.psc-cert-download.*; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    for sub in candidate backup; do
      [ -d "$dir/$sub" ] && [ ! -L "$dir/$sub" ] || continue
      for name in manifest.txt manifest.sig cacert.pem r12.pem e8.pem; do rm -f "$dir/$sub/$name" || exit 1; done
      rmdir "$dir/$sub" 2>/dev/null || true
    done
    for name in manifest.txt manifest.sig cacert.pem r12.pem e8.pem trust.pem; do rm -f "$dir/$name" || exit 1; done
    rmdir "$dir" 2>/dev/null || true
  done
)

# Production SCP deployment can provide a signed bootstrap after test mode.
psc_cert_import_incoming() (
  channel=$1
  for incoming in "$PSC_TLS_KEY_DIR"/.psc-cert-incoming.*; do
    [ -d "$incoming" ] && [ ! -L "$incoming" ] && [ -f "$incoming/ready" ] || continue
    psc_cert_set_valid "$incoming" "$channel" || continue
    psc_cert_revision_allowed "$incoming" "$channel" || continue
    psc_cert_install "$incoming" "$channel" || exit 1
    rm -f "$incoming/manifest.txt" "$incoming/manifest.sig" "$incoming/cacert.pem" "$incoming/r12.pem" "$incoming/e8.pem" "$incoming/ready" || exit 1
    rmdir "$incoming" 2>/dev/null || true
    exit 0
  done
  exit 1
)

psc_cert_use_active() {
  cert_use_channel=$1
  psc_cert_set_valid "$PSC_TLS_KEY_DIR" "$cert_use_channel" || return 1
  cert_tmp=$(mktemp /tmp/psc_cert_bundle_XXXXXX) || return 1
  if ! cat "$PSC_TLS_KEY_DIR/cacert.pem" "$PSC_TLS_KEY_DIR/r12.pem" "$PSC_TLS_KEY_DIR/e8.pem" > "$cert_tmp"; then
    rm -f "$cert_tmp"; return 1
  fi
  chmod 0644 "$cert_tmp" || { rm -f "$cert_tmp"; return 1; }
  mv -f "$cert_tmp" "$PSC_TLS_BUNDLE" || { rm -f "$cert_tmp"; return 1; }
  export PSC_CURL_CA_BUNDLE="$PSC_TLS_BUNDLE"
  return 0
}

# 1.8.1 installs the signed metadata through its app updater, but has no
# production CA cache. Authenticate only its exact shipped PEM snapshot.
# This trust is confined to fetching the signed set, never exported to apps.
psc_cert_upgrade_trust() (
  keys=$PSC_TLS_KEY_DIR
  [ "$(psc_cert_channel)" = production ] || exit 1
  [ ! -e "$keys/psc-cert-ca" ] && [ ! -L "$keys/psc-cert-ca" ] || exit 1
  psc_cert_manifest_valid "$keys" production || exit 1
  for name in cacert.pem r12.pem e8.pem; do
    [ -f "$keys/$name" ] && [ ! -L "$keys/$name" ] || exit 1
  done
  cat "$keys/cacert.pem" "$keys/r12.pem" "$keys/e8.pem" > "$1" || exit 1
  psc_tls_hash_matches "$1" b30defe0f80d3532cc1dfe91d9753acf1536064400e7eab352c5a6b1b77de3ca
)

psc_cert_refresh() (
  channel=$1
  base=$(psc_cert_base "$channel") || { psc_tls_log "missing or invalid embedded certificate URL ($channel)"; exit 1; }
  stage=$(mktemp -d "$PSC_TLS_KEY_DIR/.psc-cert-download.XXXXXXXX") || exit 1
  trap 'rm -rf "$stage"' EXIT HUP INT TERM
  curlbin=$(psc_tls_pick_curl_bin) || exit 1
  if psc_cert_configure "$channel"; then
    cp "$PSC_TLS_KEY_DIR/psc-cert-ca" "$stage/trust.pem" || exit 1
    if [ "$channel" = production ]; then
      cat "$PSC_TLS_KEY_DIR/cacert.pem" "$PSC_TLS_KEY_DIR/r12.pem" "$PSC_TLS_KEY_DIR/e8.pem" |
        cmp -s - "$stage/trust.pem" || exit 1
    fi
  elif [ "$channel" = production ] && psc_cert_upgrade_trust "$stage/trust.pem"; then
    psc_tls_log 'using verified 1.8.1 certificates for initial production refresh'
  else
    psc_tls_log "missing or invalid certificate HTTPS configuration ($channel)"
    exit 1
  fi
  fetch() {
    "$curlbin" --noproxy '*' --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --silent --show-error --location \
      --connect-timeout 8 --max-time 45 --max-filesize "$3" --cacert "$stage/trust.pem" -o "$2" "$1"
  }
  fetch "$base/cert-manifest.txt" "$stage/manifest.txt" 16384 || exit 1
  fetch "$base/cert-manifest.sig" "$stage/manifest.sig" 1024 || exit 1
  psc_cert_revision_allowed "$stage" "$channel" || exit 1
  if psc_cert_set_valid "$PSC_TLS_KEY_DIR" "$channel" &&
     cmp -s "$stage/manifest.txt" "$PSC_TLS_KEY_DIR/cert-manifest.txt"; then exit 0; fi
  for name in cacert.pem r12.pem e8.pem; do
    case "$name" in cacert.pem) limit=2000000 ;; *) limit=50000 ;; esac
    fetch "$base/$name" "$stage/$name" "$limit" || exit 1
  done
  psc_cert_set_valid "$stage" "$channel" || exit 1
  psc_cert_install "$stage" "$channel" || exit 1
  psc_cert_configure "$channel"
)

psc_cert_prepare() {
  PSC_CERT_REFRESH_FAILED=0
  cert_channel=$(psc_cert_channel)
  psc_cert_recover || { psc_tls_log 'certificate transaction recovery failed'; return 1; }
  psc_cert_clean_orphans || return 1
  psc_cert_import_incoming "$cert_channel" || true
  [ ! -e "$PSC_TLS_KEY_DIR/.psc-cert-transaction" ] || return 1
  psc_cert_use_active "$cert_channel" || true
  if [ "${1:-refresh}" = refresh ] && psc_tls_time_is_sane; then
    if ! psc_cert_refresh "$cert_channel"; then
      PSC_CERT_REFRESH_FAILED=1
      psc_tls_log "signed certificate refresh failed ($cert_channel)"
    fi
  fi
  [ ! -e "$PSC_TLS_KEY_DIR/.psc-cert-transaction" ] || return 1
  if ! psc_cert_use_active "$cert_channel"; then
    # A production-signed active set is valid for game downloads while the
    # test channel is unavailable; it is never used to authenticate test HTTPS.
    [ "$cert_channel" = test ] && psc_cert_use_active production || return 1
  fi
  if [ "${1:-refresh}" != refresh ] && [ "$cert_channel" = production ]; then
    psc_cert_configure production || psc_tls_log "could not update production HTTPS configuration"
  fi
  return 0
}
