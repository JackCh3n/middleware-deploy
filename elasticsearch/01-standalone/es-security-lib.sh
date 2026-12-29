#!/usr/bin/env bash
# =============================================================================
# Elasticsearch 9.6.0 裸机单机安全模式公共函数库（由 install-elasticsearch.sh 与
# security-mode.sh 共同 source）
#
# 支持两种模式：
#   secure   （默认）HTTP TLS + transport TLS + 强口令（elastic / kibana_system）
#   insecure        显式关闭认证、明文 HTTP（仅隔离内网/测试环境）
#
# 约定：调用方需先设置/可用以下变量：
#   INSTALL_DIR、CONF_DIR、CONF_FILE、ES_HTTP_HOST、ES_HTTP_PORT
# 以及 info/warn/error/run_timeout 函数；未设置的路径使用默认值。
# =============================================================================

INSTALL_DIR="${INSTALL_DIR:-/opt/elasticsearch}"
CONF_DIR="${CONF_DIR:-/etc/elasticsearch}"
CONF_FILE="${CONF_FILE:-${CONF_DIR}/elasticsearch.yml}"
ES_HTTP_HOST="${ES_HTTP_HOST:-0.0.0.0}"
ES_HTTP_PORT="${ES_HTTP_PORT:-9200}"
ES_SECURITY_ENV_FILE="${ES_SECURITY_ENV_FILE:-${CONF_DIR}/security.env}"
ES_CREDENTIALS_FILE="${ES_CREDENTIALS_FILE:-${CONF_DIR}/credentials.env}"
ES_CA_DIR="${ES_CA_DIR:-${CONF_DIR}/ca}"
ES_CERTS_DIR="${ES_CERTS_DIR:-${CONF_DIR}/certs}"
ES_CA_CERT="${ES_CA_CERT:-${ES_CERTS_DIR}/ca.crt}"
ES_NODE_CERT="${ES_NODE_CERT:-${ES_CERTS_DIR}/node.crt}"
ES_NODE_KEY="${ES_NODE_KEY:-${ES_CERTS_DIR}/node.key}"
ES_CA_KEY="${ES_CA_KEY:-${ES_CA_DIR}/ca.key}"

ES_SECURITY_LAST_PASSWORD=""
ES_SECURITY_ELASTIC_PASSWORD=""
ES_SECURITY_KIBANA_SYSTEM_PASSWORD=""

# 安全块标记：切换模式时只替换本块并清理历史未标记的 xpack.security.* 行
ES_SECURITY_BLOCK_BEGIN="# >>> middleware-deploy ES security managed >>>"
ES_SECURITY_BLOCK_END="# <<< middleware-deploy ES security managed <<<"

es_security_normalize_mode() {
  local mode
  mode="$(printf '%s' "${1:-secure}" | tr '[:upper:]' '[:lower:]')"
  case "${mode}" in
    secure|enabled|true|on)     printf '%s' "secure" ;;
    insecure|disabled|false|off) printf '%s' "insecure" ;;
    *) return 1 ;;
  esac
}

es_security_probe_host() {
  case "${ES_HTTP_HOST}" in
    0.0.0.0|"") printf '%s' "127.0.0.1" ;;
    *)          printf '%s' "${ES_HTTP_HOST}" ;;
  esac
}

es_security_http_url() {
  printf 'http://%s:%s' "$(es_security_probe_host)" "${ES_HTTP_PORT}"
}

es_security_https_url() {
  printf 'https://%s:%s' "$(es_security_probe_host)" "${ES_HTTP_PORT}"
}

es_security_is_ipv4() {
  local value="$1" octet
  printf '%s' "${value}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
  local IFS='.'
  for octet in ${value}; do [ "${octet}" -le 255 ] || return 1; done
  return 0
}

es_security_read_env_value() {  # $1=文件 $2=键名
  [ -f "$1" ] || return 0
  grep -E "^$2=" "$1" 2>/dev/null | tail -n 1 | cut -d'=' -f2- | tr -d '\r' \
    | sed -e "s/^'//" -e "s/'$//" || true
}

es_security_validate_password() {  # $1=密码 $2=名称
  local pw="${1:-}" label="${2:-密码}"
  [ "${#pw}" -ge 8 ] || error "${label} 至少需要 8 个字符（建议 16 位以上强随机密码）"
  if ! printf '%s' "${pw}" | grep -Eq '^[A-Za-z0-9._@%+=:,!/-]+$'; then
    error "${label} 仅支持字母/数字/._@%+=:,!/-（避免空格、引号、反斜杠与 shell 特殊字符）"
  fi
}

es_security_generate_strong_password() {
  local rand="" fallback=""
  if command -v openssl >/dev/null 2>&1; then
    rand="$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' || true)"
  fi
  if [ "${#rand}" -lt 20 ]; then
    fallback="$(dd if=/dev/urandom bs=64 count=1 2>/dev/null | base64 | tr -dc 'A-Za-z0-9' || true)"
    rand="${fallback}"
  fi
  rand="${rand:0:20}"
  [ "${#rand}" -eq 20 ] || error "生成随机强密码失败（openssl 与 /dev/urandom 均不可用）"
  # 固定包含大小写、数字与特殊字符，整体 24 位
  printf 'Es9!%s' "${rand}"
}

es_security_fix_cert_permissions() {
  if [ -d "${ES_CA_DIR}" ]; then
    # ES 9.6 FileUserPasswdStore 会递归监听整个配置目录（含 ca/ 子目录）；
    # 目录需对 elasticsearch 组可读可进入，否则启动报 AccessDeniedException。
    # CA 私钥仍保持 root:root 0600，elasticsearch 仅能列目录、无法读取私钥。
    chown root:elasticsearch "${ES_CA_DIR}"
    chmod 0750 "${ES_CA_DIR}"
  fi
  if [ -f "${ES_CA_KEY}" ]; then
    chown root:root "${ES_CA_KEY}"
    chmod 0600 "${ES_CA_KEY}"
  fi
  if [ -d "${ES_CERTS_DIR}" ]; then
    chown root:elasticsearch "${ES_CERTS_DIR}"
    chmod 0750 "${ES_CERTS_DIR}"
    local f
    for f in "${ES_CA_CERT}" "${ES_NODE_CERT}" "${ES_NODE_KEY}"; do
      if [ -f "${f}" ]; then
        chown root:elasticsearch "${f}"
        chmod 0640 "${f}"
      fi
    done
  fi
}

es_security_generate_certs() {
  command -v openssl >/dev/null 2>&1 || error "未找到 openssl，无法生成 Elasticsearch TLS 证书（请安装 openssl）"
  if [ -s "${ES_CA_CERT}" ] && [ -s "${ES_NODE_CERT}" ] && [ -s "${ES_NODE_KEY}" ]; then
    info "检测到已有 TLS 证书，沿用：${ES_CA_CERT} / ${ES_NODE_CERT}（如需重签请先备份并移走 ${ES_CERTS_DIR}）"
    es_security_fix_cert_permissions
    return 0
  fi

  info "生成 Elasticsearch 自签 CA 与节点证书（PEM，有效期 3650 天）..."
  local tmpdir old_umask cn dns_list ip_list idx alt_lines
  tmpdir="$(mktemp -d)"
  old_umask="$(umask)"
  umask 077

  # DNS SAN：localhost、本机主机名/全限定名
  dns_list="localhost"
  local h
  for h in "$(hostname 2>/dev/null | tr -d '\r' || true)" "$(hostname -f 2>/dev/null | tr -d '\r' || true)"; do
    [ -n "${h}" ] || continue
    printf '%s' "${h}" | grep -Eq '^[A-Za-z0-9.-]+$' || continue
    case " ${dns_list} " in *" ${h} "*) ;; *) dns_list="${dns_list} ${h}" ;; esac
  done
  cn="$(hostname 2>/dev/null | tr -d '\r' || true)"
  printf '%s' "${cn}" | grep -Eq '^[A-Za-z0-9._-]+$' || cn="es-node-1"

  # IP SAN：127.0.0.1、ES_HTTP_HOST（如为具体 IP）、本机所有 IPv4
  ip_list="127.0.0.1"
  local ip
  for ip in "${ES_HTTP_HOST}" $(hostname -I 2>/dev/null || true) \
            $(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true); do
    [ "${ip}" = "0.0.0.0" ] && continue
    es_security_is_ipv4 "${ip}" || continue
    case " ${ip_list} " in *" ${ip} "*) ;; *) ip_list="${ip_list} ${ip}" ;; esac
  done
  if [ "${ES_HTTP_HOST}" != "0.0.0.0" ] && ! es_security_is_ipv4 "${ES_HTTP_HOST}" \
     && printf '%s' "${ES_HTTP_HOST}" | grep -Eq '^[A-Za-z0-9.-]+$'; then
    case " ${dns_list} " in *" ${ES_HTTP_HOST} "*) ;; *) dns_list="${dns_list} ${ES_HTTP_HOST}" ;; esac
  fi

  alt_lines=""
  idx=1
  local d
  for d in ${dns_list}; do
    alt_lines+="DNS.${idx} = ${d}"$'\n'
    idx=$((idx + 1))
  done
  idx=1
  for ip in ${ip_list}; do
    alt_lines+="IP.${idx} = ${ip}"$'\n'
    idx=$((idx + 1))
  done

  cat > "${tmpdir}/ca.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
CN = Elasticsearch Stack CA

[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF

  cat > "${tmpdir}/node.cnf" <<EOF
[req]
distinguished_name = dn
req_extensions = v3_req
prompt = no

[dn]
CN = ${cn}

[v3_req]
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth,clientAuth
subjectAltName = @alt_names

[alt_names]
${alt_lines}
EOF

  local ok=0
  if run_timeout 60 openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days 3650 \
       -keyout "${tmpdir}/ca.key" -out "${tmpdir}/ca.crt" -config "${tmpdir}/ca.cnf" >/dev/null 2>&1 \
     && run_timeout 60 openssl req -new -newkey rsa:4096 -nodes -sha256 \
       -keyout "${tmpdir}/node.key" -out "${tmpdir}/node.csr" -config "${tmpdir}/node.cnf" >/dev/null 2>&1 \
     && run_timeout 60 openssl x509 -req -sha256 -days 3650 -in "${tmpdir}/node.csr" \
       -CA "${tmpdir}/ca.crt" -CAkey "${tmpdir}/ca.key" -CAcreateserial \
       -out "${tmpdir}/node.crt" -extfile "${tmpdir}/node.cnf" -extensions v3_req >/dev/null 2>&1 \
     && run_timeout 30 openssl verify -CAfile "${tmpdir}/ca.crt" "${tmpdir}/node.crt" >/dev/null 2>&1; then
    ok=1
  fi
  if [ "${ok}" -ne 1 ]; then
    rm -rf "${tmpdir}"
    umask "${old_umask}"
    error "生成 Elasticsearch TLS 证书失败（请检查系统 openssl 版本/权限）"
  fi

  install -d -m 0750 -o root -g elasticsearch "${ES_CA_DIR}"
  install -d -m 0750 -o root -g elasticsearch "${ES_CERTS_DIR}"
  install -m 0600 -o root -g root "${tmpdir}/ca.key" "${ES_CA_KEY}" || { rm -rf "${tmpdir}"; umask "${old_umask}"; error "安装 CA 私钥失败：${ES_CA_KEY}"; }
  install -m 0640 -o root -g elasticsearch "${tmpdir}/ca.crt" "${ES_CA_CERT}" || { rm -rf "${tmpdir}"; umask "${old_umask}"; error "安装 CA 证书失败：${ES_CA_CERT}"; }
  install -m 0640 -o root -g elasticsearch "${tmpdir}/node.key" "${ES_NODE_KEY}" || { rm -rf "${tmpdir}"; umask "${old_umask}"; error "安装节点私钥失败：${ES_NODE_KEY}"; }
  install -m 0640 -o root -g elasticsearch "${tmpdir}/node.crt" "${ES_NODE_CERT}" || { rm -rf "${tmpdir}"; umask "${old_umask}"; error "安装节点证书失败：${ES_NODE_CERT}"; }
  rm -rf "${tmpdir}"
  umask "${old_umask}"
  es_security_fix_cert_permissions
  info "TLS 证书已生成：CA=${ES_CA_CERT}，节点证书=${ES_NODE_CERT}（SAN：DNS ${dns_list}；IP ${ip_list}）"
}

es_security_apply_config() {  # $1=secure|insecure；重写 elasticsearch.yml 的安全块与 security.env
  local mode
  mode="$(es_security_normalize_mode "${1:-}")" || error "无效的安全模式：${1:-（空）}（可选 secure | insecure）"
  [ -f "${CONF_FILE}" ] || error "未找到配置文件：${CONF_FILE}"

  local tmp="${CONF_FILE}.security.$$"
  if ! awk -v begin="${ES_SECURITY_BLOCK_BEGIN}" -v end="${ES_SECURITY_BLOCK_END}" '
      $0 == begin { skip = 1; next }
      $0 == end   { skip = 0; next }
      skip        { next }
      /^[[:space:]]*xpack\.security\./ { next }
      { print }
    ' "${CONF_FILE}" > "${tmp}"; then
    rm -f "${tmp}"
    error "重写配置文件失败：${CONF_FILE}"
  fi

  {
    printf '%s\n' "${ES_SECURITY_BLOCK_BEGIN}"
    if [ "${mode}" = "secure" ]; then
      cat <<'EOF'
# 安全模式：secure（默认）—— HTTP TLS + transport TLS + 强口令
xpack.security.enabled: true
xpack.security.enrollment.enabled: false
xpack.security.autoconfiguration.enabled: false
xpack.security.http.ssl.enabled: true
xpack.security.http.ssl.key: certs/node.key
xpack.security.http.ssl.certificate: certs/node.crt
xpack.security.http.ssl.certificate_authorities: ["certs/ca.crt"]
xpack.security.transport.ssl.enabled: true
xpack.security.transport.ssl.verification_mode: certificate
xpack.security.transport.ssl.client_authentication: required
xpack.security.transport.ssl.key: certs/node.key
xpack.security.transport.ssl.certificate: certs/node.crt
xpack.security.transport.ssl.certificate_authorities: ["certs/ca.crt"]
EOF
    else
      cat <<'EOF'
# 安全模式：insecure——仅用于隔离内网/测试环境（无认证、明文 HTTP）
xpack.security.enabled: false
xpack.security.enrollment.enabled: false
xpack.security.autoconfiguration.enabled: false
EOF
    fi
    printf '%s\n' "${ES_SECURITY_BLOCK_END}"
  } >> "${tmp}"

  chown root:elasticsearch "${tmp}"
  chmod 0640 "${tmp}"
  mv -f "${tmp}" "${CONF_FILE}"

  local env_tmp="${ES_SECURITY_ENV_FILE}.tmp.$$"
  {
    printf '%s\n' '# Elasticsearch 安全模式元数据（不含密码，由 install/security-mode.sh 维护）'
    printf "ES_SECURITY_MODE='%s'\n" "${mode}"
    if [ "${mode}" = "secure" ]; then
      printf "ES_HTTP_SCHEME='https'\n"
      printf "ES_HTTP_CA_CERT='%s'\n" "${ES_CA_CERT}"
    else
      printf "ES_HTTP_SCHEME='http'\n"
      printf "ES_HTTP_CA_CERT=''\n"
    fi
  } > "${env_tmp}"
  chown root:root "${env_tmp}"
  chmod 0640 "${env_tmp}"
  mv -f "${env_tmp}" "${ES_SECURITY_ENV_FILE}"
}

es_security_ensure_keystore() {
  if [ -f "${CONF_DIR}/elasticsearch.keystore" ]; then
    chown elasticsearch:elasticsearch "${CONF_DIR}/elasticsearch.keystore"
    chmod 0660 "${CONF_DIR}/elasticsearch.keystore"
    return 0
  fi
  info "预创建 Elasticsearch keystore：${CONF_DIR}/elasticsearch.keystore ..."
  chmod 0770 "${CONF_DIR}"
  local created=0
  if command -v runuser >/dev/null 2>&1; then
    if runuser -u elasticsearch -- env ES_PATH_CONF="${CONF_DIR}" \
         "${INSTALL_DIR}/bin/elasticsearch-keystore" create >/dev/null 2>&1; then
      created=1
    fi
  elif command -v su >/dev/null 2>&1; then
    if su -s /bin/sh elasticsearch -c \
         "ES_PATH_CONF='${CONF_DIR}' '${INSTALL_DIR}/bin/elasticsearch-keystore' create" >/dev/null 2>&1; then
      created=1
    fi
  fi
  chmod 0750 "${CONF_DIR}"
  if [ "${created}" -ne 1 ] || [ ! -f "${CONF_DIR}/elasticsearch.keystore" ]; then
    error "预创建 elasticsearch.keystore 失败。可手工执行：chmod 0770 ${CONF_DIR} && runuser -u elasticsearch -- env ES_PATH_CONF=${CONF_DIR} ${INSTALL_DIR}/bin/elasticsearch-keystore create && chmod 0750 ${CONF_DIR}"
  fi
  chown elasticsearch:elasticsearch "${CONF_DIR}/elasticsearch.keystore"
  chmod 0660 "${CONF_DIR}/elasticsearch.keystore"
  info "keystore 预创建完成（elasticsearch:elasticsearch 0660），配置目录权限保持 root:elasticsearch 0750"
}

es_security_wait_https_ready() {  # $1=超时秒；等待 systemd active 且 HTTPS 端口可完成 TLS 握手（401/200 均可）
  local timeout="${1:-120}" start now code
  local url
  url="$(es_security_https_url)"
  start="$(date +%s)"
  while :; do
    if systemctl is-active --quiet elasticsearch 2>/dev/null; then
      code="$(run_timeout 15 curl -s -o /dev/null -w '%{http_code}' --noproxy '*' \
        --cacert "${ES_CA_CERT}" "${url}/" 2>/dev/null || true)"
      case "${code}" in
        200|401|403) return 0 ;;
      esac
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      return 1
    fi
    sleep 2
  done
}

es_security_wait_http_health() {  # $1=超时秒；等待无认证 HTTP health green/yellow（insecure 模式）
  local timeout="${1:-120}" start now body status
  local base
  base="$(es_security_http_url)"
  start="$(date +%s)"
  while :; do
    if body="$(run_timeout 15 curl -fsS --noproxy '*' \
        "${base}/_cluster/health?wait_for_status=yellow&timeout=5s" 2>/dev/null)"; then
      status="$(printf '%s' "${body}" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)"
      case "${status}" in green|yellow) return 0 ;; esac
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      return 1
    fi
    sleep 2
  done
}

es_security_wait_auth_health() {  # $1=elastic 密码 $2=超时秒
  local pw="$1" timeout="${2:-120}" start now body status
  local url
  url="$(es_security_https_url)"
  start="$(date +%s)"
  while :; do
    if body="$(run_timeout 15 curl -fsS --noproxy '*' --cacert "${ES_CA_CERT}" \
        --user "elastic:${pw}" "${url}/_cluster/health" 2>/dev/null)"; then
      status="$(printf '%s' "${body}" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)"
      case "${status}" in green|yellow) return 0 ;; esac
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "${timeout}" ]; then
      return 1
    fi
    sleep 2
  done
}

es_security_reset_password() {  # $1=用户名；结果写入 ES_SECURITY_LAST_PASSWORD（不打印密码）
  local user="$1" out="" rc=0 parsed="" attempt=0 url
  url="$(es_security_https_url)"
  [ -n "${user}" ] || error "es_security_reset_password 缺少用户名"
  info "重置内置用户 ${user} 的密码（调用 elasticsearch-reset-password，自动生成临时强密码）..."
  while [ "${attempt}" -lt 15 ]; do
    attempt=$((attempt + 1))
    out=""
    rc=0
    chmod 0770 "${CONF_DIR}"
    if command -v runuser >/dev/null 2>&1; then
      out="$(run_timeout 120 runuser -u elasticsearch -- env ES_PATH_CONF="${CONF_DIR}" \
        "${INSTALL_DIR}/bin/elasticsearch-reset-password" --url "${url}" -u "${user}" -a -b -f 2>&1)" || rc=$?
    elif command -v su >/dev/null 2>&1; then
      out="$(run_timeout 120 su -s /bin/sh elasticsearch -c \
        "ES_PATH_CONF='${CONF_DIR}' '${INSTALL_DIR}/bin/elasticsearch-reset-password' --url '${url}' -u '${user}' -a -b -f" 2>&1)" || rc=$?
    else
      chmod 0750 "${CONF_DIR}"
      error "未找到 runuser/su，无法以 elasticsearch 用户执行 elasticsearch-reset-password"
    fi
    chmod 0750 "${CONF_DIR}"

    if [ "${rc}" -eq 0 ]; then
      parsed="$(printf '%s\n' "${out}" | tr -d '\r' | awk '
        /New value:/ {
          v = $0
          sub(/^.*New value:[[:space:]]*/, "", v)
          sub(/[[:space:]]+$/, "", v)
          last = v; found = 1
        }
        tolower($0) ~ /password is:/ {
          v = $0
          sub(/^.*[Pp]assword is:[[:space:]]*/, "", v)
          sub(/[[:space:]]+$/, "", v)
          last = v; found = 1
        }
        END { if (found) print last }
      ')"
      if [ -z "${parsed}" ]; then
        parsed="$(printf '%s\n' "${out}" | tr -d '\r' | awk '
          NF == 1 && length($0) >= 8 { last = $0 }
          END { print last }
        ')"
      fi
      if [ -n "${parsed}" ] && printf '%s' "${parsed}" | grep -Eq '^[^[:space:]]{8,}$'; then
        ES_SECURITY_LAST_PASSWORD="${parsed}"
        return 0
      fi
    fi
    sleep 2
  done
  error "重置用户 ${user} 密码失败（已重试 ${attempt} 次）。请检查 elasticsearch 服务与 TLS 配置；命令输出尾部：$(printf '%s' "${out}" | tail -n 5)"
}

es_security_api_set_password() {  # $1=目标用户 $2=新密码 $3=认证用户 $4=认证密码
  local user="$1" newpass="$2" auth_user="$3" auth_pass="$4" url resp="" rc=0
  url="$(es_security_https_url)"
  es_security_validate_password "${newpass}" "${user} 密码"
  resp="$(run_timeout 30 curl -fsS --noproxy '*' --cacert "${ES_CA_CERT}" \
    --user "${auth_user}:${auth_pass}" -X PUT -H 'Content-Type: application/json' \
    -d "{\"password\":\"${newpass}\"}" \
    "${url}/_security/user/${user}/_password" 2>&1)" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    error "设置用户 ${user} 密码失败（HTTP API）：${resp:-空}"
  fi
}

es_security_save_credentials() {  # $1=elastic 密码 $2=kibana_system 密码
  local elastic_pw="$1" kibana_pw="$2" tmp="${ES_CREDENTIALS_FILE}.tmp.$$"
  es_security_validate_password "${elastic_pw}" "elastic 密码"
  es_security_validate_password "${kibana_pw}" "kibana_system 密码"
  umask 077
  {
    printf '%s\n' '# Elasticsearch 9.6.0 安全凭据（仅 root 可读，0600；请妥善保管/备份）'
    printf "ES_ELASTIC_USER='elastic'\n"
    printf "ES_ELASTIC_PASSWORD='%s'\n" "${elastic_pw}"
    printf "ES_KIBANA_SYSTEM_USER='kibana_system'\n"
    printf "ES_KIBANA_SYSTEM_PASSWORD='%s'\n" "${kibana_pw}"
  } > "${tmp}"
  chown root:root "${tmp}"
  chmod 0600 "${tmp}"
  mv -f "${tmp}" "${ES_CREDENTIALS_FILE}"
  umask 022
}

es_security_bootstrap_passwords() {
  local desired_elastic="${ES_ELASTIC_PASSWORD:-}"
  local desired_kibana="${ES_KIBANA_SYSTEM_PASSWORD:-}"
  local saved_elastic="" saved_kibana="" auto_elastic="" auto_kibana=""

  if [ -f "${ES_CREDENTIALS_FILE}" ]; then
    saved_elastic="$(es_security_read_env_value "${ES_CREDENTIALS_FILE}" ES_ELASTIC_PASSWORD)"
    saved_kibana="$(es_security_read_env_value "${ES_CREDENTIALS_FILE}" ES_KIBANA_SYSTEM_PASSWORD)"
    [ -z "${desired_elastic}" ] && [ -n "${saved_elastic}" ] && desired_elastic="${saved_elastic}"
    [ -z "${desired_kibana}" ] && [ -n "${saved_kibana}" ] && desired_kibana="${saved_kibana}"
  fi
  [ -n "${desired_elastic}" ] || desired_elastic="$(es_security_generate_strong_password)"
  [ -n "${desired_kibana}" ] || desired_kibana="$(es_security_generate_strong_password)"
  es_security_validate_password "${desired_elastic}" "elastic 密码"
  es_security_validate_password "${desired_kibana}" "kibana_system 密码"

  es_security_reset_password "elastic"
  auto_elastic="${ES_SECURITY_LAST_PASSWORD}"
  es_security_api_set_password "elastic" "${desired_elastic}" "elastic" "${auto_elastic}"

  es_security_reset_password "kibana_system"
  auto_kibana="${ES_SECURITY_LAST_PASSWORD}"
  es_security_api_set_password "kibana_system" "${desired_kibana}" "elastic" "${desired_elastic}"

  es_security_save_credentials "${desired_elastic}" "${desired_kibana}"
  ES_SECURITY_ELASTIC_PASSWORD="${desired_elastic}"
  ES_SECURITY_KIBANA_SYSTEM_PASSWORD="${desired_kibana}"
  info "强口令已设置（elastic / kibana_system），凭据保存到 ${ES_CREDENTIALS_FILE}（0600 root:root）"
}

es_security_switch_mode() {  # $1=secure|insecure；对已安装的裸机单机切换安全模式并重启验证
  local mode
  mode="$(es_security_normalize_mode "${1:-}")" || error "无效的安全模式：${1:-（空）}（可选 secure | insecure）"
  [ "$(id -u)" -eq 0 ] || error "切换安全模式需要 root 权限"
  [ -x "${INSTALL_DIR}/bin/elasticsearch" ] || error "未找到 ${INSTALL_DIR}/bin/elasticsearch，请先安装 Elasticsearch"
  [ -f "${CONF_FILE}" ] || error "未找到配置文件：${CONF_FILE}"
  command -v systemctl >/dev/null 2>&1 || error "未找到 systemctl"
  local wait_sec="${WAIT_TIMEOUT:-180}"

  if [ "${mode}" = "secure" ]; then
    es_security_generate_certs
    es_security_apply_config secure
    es_security_fix_cert_permissions
    es_security_ensure_keystore
    info "重启 elasticsearch 以应用 secure 模式（TLS + 强口令）..."
    systemctl restart elasticsearch || {
      systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
      journalctl -u elasticsearch -n 60 --no-pager 2>&1 || true
      error "systemctl restart elasticsearch 失败"
    }
    es_security_wait_https_ready "${wait_sec}" || {
      systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
      journalctl -u elasticsearch -n 80 --no-pager 2>&1 || true
      error "Elasticsearch HTTPS 在 ${wait_sec} 秒内未就绪"
    }
    es_security_bootstrap_passwords
    es_security_wait_auth_health "${ES_SECURITY_ELASTIC_PASSWORD}" "${wait_sec}" || {
      journalctl -u elasticsearch -n 80 --no-pager 2>&1 || true
      error "Elasticsearch 启用安全后带认证 health 检查未通过（${wait_sec} 秒）"
    }
    info "已切换为 secure 模式：https://$(es_security_probe_host):${ES_HTTP_PORT}，凭据文件 ${ES_CREDENTIALS_FILE}"
  else
    es_security_apply_config insecure
    es_security_ensure_keystore
    info "重启 elasticsearch 以应用 insecure 模式（无认证、明文 HTTP）..."
    systemctl restart elasticsearch || {
      systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
      journalctl -u elasticsearch -n 60 --no-pager 2>&1 || true
      error "systemctl restart elasticsearch 失败"
    }
    es_security_wait_http_health "${wait_sec}" || {
      systemctl status elasticsearch --no-pager -l 2>&1 | tail -n 30 || true
      journalctl -u elasticsearch -n 80 --no-pager 2>&1 || true
      error "Elasticsearch 在 ${wait_sec} 秒内未以 insecure 模式就绪"
    }
    if [ -f "${ES_CREDENTIALS_FILE}" ]; then
      rm -f "${ES_CREDENTIALS_FILE}"
      warn "insecure 模式下已移除旧凭据文件 ${ES_CREDENTIALS_FILE}"
    fi
    warn "已切换为 insecure 模式：http://$(es_security_probe_host):${ES_HTTP_PORT}（无认证、明文 HTTP），仅限隔离内网/测试环境"
  fi
}
