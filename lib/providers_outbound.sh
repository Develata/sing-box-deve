#!/usr/bin/env bash

build_warp_endpoint_singbox() {
  local private_key="${WARP_PRIVATE_KEY:-}"
  local peer_public_key="${WARP_PEER_PUBLIC_KEY:-}"
  local local_v4="${WARP_LOCAL_V4:-172.16.0.2/32}"
  local local_v6="${WARP_LOCAL_V6:-2606:4700:110:876d:4d3c:4206:c90c:6bd0/128}"
  local reserved="${WARP_RESERVED:-[0,0,0]}"
  local private_key_json peer_public_key_json local_v4_json local_v6_json

  if [[ -z "$private_key" ]] && declare -F provider_warp_account_load_optional >/dev/null 2>&1; then
    provider_warp_account_load_optional
    private_key="${WARP_PRIVATE_KEY:-}"
    peer_public_key="${WARP_PEER_PUBLIC_KEY:-$peer_public_key}"
    local_v4="${WARP_LOCAL_V4:-$local_v4}"
    local_v6="${WARP_LOCAL_V6:-$local_v6}"
    reserved="${WARP_RESERVED:-$reserved}"
  fi

  [[ -n "$private_key" ]] || die "WARP_PRIVATE_KEY is required when warp protocol is enabled"
  [[ -n "$peer_public_key" ]] || die "WARP_PEER_PUBLIC_KEY is required when warp protocol is enabled"
  [[ "$local_v4" == */* ]] || local_v4="${local_v4}/32"
  [[ "$local_v6" == */* ]] || local_v6="${local_v6}/128"
  private_key_json="$(sbd_json_string "$private_key")"
  peer_public_key_json="$(sbd_json_string "$peer_public_key")"
  local_v4_json="$(sbd_json_string "$local_v4")"
  local_v6_json="$(sbd_json_string "$local_v6")"

  cat <<EOF
    {"type": "wireguard", "tag": "warp-out", "address": [${local_v4_json}, ${local_v6_json}], "private_key": ${private_key_json}, "mtu": 1280, "domain_resolver": "dns-local", "peers": [{"address": "engage.cloudflareclient.com", "port": 2408, "public_key": ${peer_public_key_json}, "allowed_ips": ["0.0.0.0/0", "::/0"], "reserved": ${reserved}}]}
EOF
}

singbox_domain_resolver_fragment() {
  local host="$1"
  if [[ "$host" == *:* || "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    return 0
  fi
  printf '%s' ', "domain_resolver": "dns-local"'
}

build_upstream_outbound_singbox() {
  if [[ -n "${OUTBOUND_PROXY_LINK:-}" ]]; then
    sbd_egress_link_parse "$OUTBOUND_PROXY_LINK" sing-box
    return $?
  fi
  local mode="${OUTBOUND_PROXY_MODE:-direct}"
  [[ "$mode" != "direct" ]] || return 0

  local host port user pass auth host_json user_json pass_json resolver
  host="${OUTBOUND_PROXY_HOST}"
  port="${OUTBOUND_PROXY_PORT}"
  user="${OUTBOUND_PROXY_USER:-}"
  pass="${OUTBOUND_PROXY_PASS:-}"
  host_json="$(sbd_json_string "$host")"
  resolver="$(singbox_domain_resolver_fragment "$host")"

  auth=""
  if [[ -n "$user" || -n "$pass" ]]; then
    user_json="$(sbd_json_string "$user")"
    pass_json="$(sbd_json_string "$pass")"
    auth=", \"username\": ${user_json}, \"password\": ${pass_json}"
  fi

  case "$mode" in
    socks)
      cat <<EOF
    {"type": "socks", "tag": "proxy-out", "server": ${host_json}, "server_port": ${port}${auth}${resolver}}
EOF
      ;;
    http)
      cat <<EOF
    {"type": "http", "tag": "proxy-out", "server": ${host_json}, "server_port": ${port}${auth}${resolver}}
EOF
      ;;
    https)
      cat <<EOF
    {"type": "http", "tag": "proxy-out", "server": ${host_json}, "server_port": ${port}${auth}${resolver}, "tls": {"enabled": true, "server_name": ${host_json}}}
EOF
      ;;
    *) log_error "Protocol egress requires a node link"; return 1 ;;
  esac
}

xray_target_strategy_fragment() {
  case "${IP_PREFERENCE:-auto}" in
    auto) ;;
    v4) printf '%s' ',"targetStrategy":"UseIPv4"' ;;
    v6) printf '%s' ',"targetStrategy":"UseIPv6"' ;;
  esac
}

build_upstream_outbound_xray() {
  if [[ -n "${OUTBOUND_PROXY_LINK:-}" ]]; then
    local outbound
    outbound="$(sbd_egress_link_parse "$OUTBOUND_PROXY_LINK" xray)" || return 1
    case "${IP_PREFERENCE:-auto}" in
      v4) jq '.targetStrategy = "UseIPv4"' <<< "$outbound" ;;
      v6) jq '.targetStrategy = "UseIPv6"' <<< "$outbound" ;;
      *) printf '%s\n' "$outbound" ;;
    esac
    return $?
  fi
  local mode="${OUTBOUND_PROXY_MODE:-direct}"
  [[ "$mode" != "direct" ]] || return 0

  local protocol host port user pass users_json stream_tls target_strategy host_json user_json pass_json
  host="${OUTBOUND_PROXY_HOST}"
  port="${OUTBOUND_PROXY_PORT}"
  user="${OUTBOUND_PROXY_USER:-}"
  pass="${OUTBOUND_PROXY_PASS:-}"
  host_json="$(sbd_json_string "$host")"

  users_json="[]"
  if [[ -n "$user" || -n "$pass" ]]; then
    user_json="$(sbd_json_string "$user")"
    pass_json="$(sbd_json_string "$pass")"
    users_json="[{\"user\":${user_json},\"pass\":${pass_json}}]"
  fi

  case "$mode" in
    socks)
      protocol="socks"
      stream_tls=""
      ;;
    http)
      protocol="http"
      stream_tls=""
      ;;
    https)
      protocol="http"
      stream_tls=",\"streamSettings\":{\"security\":\"tls\"}"
      ;;
    *) log_error "Protocol egress requires a node link"; return 1 ;;
  esac
  target_strategy="$(xray_target_strategy_fragment)"

  cat <<EOF
    {"protocol":"${protocol}","tag":"proxy-out","settings":{"servers":[{"address":${host_json},"port":${port},"users":${users_json}}]}${stream_tls}${target_strategy}}
EOF
}

build_warp_outbound_xray() {
  local private_key="${WARP_PRIVATE_KEY:-}"
  local local_v6_raw="${WARP_LOCAL_V6:-2606:4700:110:876d:4d3c:4206:c90c:6bd0}"
  local local_v6
  local reserved="${WARP_RESERVED:-[0,0,0]}"
  local domain_strategy
  local private_key_json local_v6_json domain_strategy_json
  domain_strategy="$(xray_domain_strategy_from_warp_mode)"
  if [[ -z "$private_key" ]] && declare -F provider_warp_account_load_optional >/dev/null 2>&1; then
    provider_warp_account_load_optional
    private_key="${WARP_PRIVATE_KEY:-}"
    local_v6_raw="${WARP_LOCAL_V6:-$local_v6_raw}"
    reserved="${WARP_RESERVED:-$reserved}"
  fi
  local_v6="${local_v6_raw%%/*}"
  [[ -n "$local_v6" ]] || local_v6="2606:4700:110:876d:4d3c:4206:c90c:6bd0"

  [[ -n "$private_key" ]] || die "WARP_PRIVATE_KEY is required when warp mode targets xray"
  private_key_json="$(sbd_json_string "$private_key")"
  local_v6_json="$(sbd_json_string "${local_v6}/128")"
  domain_strategy_json="$(sbd_json_string "$domain_strategy")"

  cat <<EOF
    {"tag":"x-warp-out","protocol":"wireguard","settings":{"secretKey":${private_key_json},"address":["172.16.0.2/32",${local_v6_json}],"peers":[{"publicKey":"bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=","allowedIPs":["0.0.0.0/0","::/0"],"endpoint":"engage.cloudflareclient.com:2408"}],"reserved":${reserved}}},
    {"tag":"warp-out","protocol":"freedom","streamSettings":{"sockopt":{"domainStrategy":${domain_strategy_json},"dialerProxy":"x-warp-out"}}}
EOF
}

validate_generated_config() {
  local engine="$1"
  local with_rollback="${2:-false}"
  local output config_file

  case "$engine" in
    sing-box)
      config_file="${SBD_CONFIG_DIR}/config.json"
      [[ -x "${SBD_BIN_DIR}/sing-box" ]] || die "sing-box binary not found"
      if ! output="$(sbd_run_deadline 30 "${SBD_BIN_DIR}/sing-box" check -c "$config_file" 2>&1)"; then
        if [[ "$with_rollback" == "true" ]] && sbd_restore_latest_file_backup "$config_file"; then
          log_warn "$(msg "配置验证失败，已回滚到上一版本" "Config validation failed, rolled back to previous version")"
        fi
        log_error "$output"
        die "sing-box config validation failed"
      fi
      ;;
    xray)
      config_file="${SBD_CONFIG_DIR}/xray-config.json"
      [[ -x "${SBD_BIN_DIR}/xray" ]] || die "xray binary not found"
      if ! output="$(sbd_run_deadline 30 "${SBD_BIN_DIR}/xray" run -test -config "$config_file" 2>&1)"; then
        if [[ "$with_rollback" == "true" ]] && sbd_restore_latest_file_backup "$config_file"; then
          log_warn "$(msg "配置验证失败，已回滚到上一版本" "Config validation failed, rolled back to previous version")"
        fi
        log_error "$output"
        die "xray config validation failed"
      fi
      ;;
    *)
      die "Unsupported engine for config validation: $engine"
      ;;
  esac
}
