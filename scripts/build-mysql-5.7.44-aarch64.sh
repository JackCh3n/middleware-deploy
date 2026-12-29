#!/usr/bin/env bash
# =============================================================================
# MySQL 5.7.44 aarch64 源码构建脚本（GitHub Actions / CNB / Kylin V10 本机共用）
#
# 背景：MySQL 5.7.44 官方未提供 aarch64 二进制包（Generic 仅 x86_64、Docker
# 官方镜像仅 linux/amd64）。本脚本固化部署指南
#   mysql/01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md
# 第 3~7 节已验证的源码编译流程，并补充编译后冒烟测试（初始化/启动/建库建表
# 读写/关闭）与二进制打包，供 CI 在 arm64 节点 + AlmaLinux 8 aarch64 容器中
# 产出可直接部署到银河麒麟 V10 aarch64 的二进制包。
#
# 用法：
#   sudo bash scripts/build-mysql-5.7.44-aarch64.sh
#   BUILD_JOBS=4 SMOKE_TEST=1 bash scripts/build-mysql-5.7.44-aarch64.sh
#
# 产物（默认 dist/mysql-binaries/）：
#   mysql-5.7.44-linux-aarch64.tar.gz
#   SHA256SUMS
# 压缩包内目录：mysql-5.7.44-linux-aarch64/
#   bin/ lib/ share/ support-files/ ...   make install 安装树（basedir）
#   my.cnf.example                        与部署文档 8.2 节一致的 /etc/my.cnf 模板
#   BUILD-INFO.txt                        构建环境/源码校验/CMake 参数/符号版本
#   COPYING / LICENSE                     源码许可证
#
# 可覆盖环境变量：
#   MYSQL_VERSION           默认 5.7.44
#   MYSQL_BOOST_URL         源码包地址（mysql-boost-5.7.44.tar.gz）
#   MYSQL_BOOST_MD5         源码包 MD5（默认官方值；置空跳过校验）
#   MYSQL_BOOST_TARBALL     本地源码包路径（优先于 URL，供离线/镜像使用）
#   MYSQL_INSTALL_PREFIX    编译期 basedir，默认 /data/mysql/5.7.44/mysql（与文档一致）
#   MYSQL_DATADIR           编译期 datadir，默认 /data/mysql/5.7.44/data（与文档一致）
#   BUILD_JOBS              make 并行度；默认按 CPU/内存推荐（4 核/8G 用 2）
#   SMOKE_TEST              1=安装后做初始化/启动/读写冒烟测试（默认 1）
#   OUT_DIR                 默认 <repo>/dist/mysql-binaries
#   WORK_DIR                默认 /tmp/mysql-5.7.44-build
# 要求：aarch64 Linux + yum/dnf（银河麒麟 V10 / AlmaLinux 8 / Rocky 8 等，
#       glibc 2.28 + OpenSSL 1.1.1 + GCC 7~8），root 权限。
# =============================================================================
set -euo pipefail
umask 022

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

MYSQL_VERSION="${MYSQL_VERSION:-5.7.44}"
MYSQL_BOOST_URL="${MYSQL_BOOST_URL:-https://cdn.mysql.com/Downloads/MySQL-5.7/mysql-boost-${MYSQL_VERSION}.tar.gz}"
MYSQL_BOOST_MD5="${MYSQL_BOOST_MD5-1a637fce4599d9bf5f1c81699f086274}"
MYSQL_BOOST_TARBALL="${MYSQL_BOOST_TARBALL:-}"
MYSQL_INSTALL_PREFIX="${MYSQL_INSTALL_PREFIX:-/data/mysql/5.7.44/mysql}"
MYSQL_DATADIR="${MYSQL_DATADIR:-/data/mysql/5.7.44/data}"
SMOKE_TEST="${SMOKE_TEST:-1}"
OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist/mysql-binaries}"
WORK_DIR="${WORK_DIR:-/tmp/mysql-5.7.44-build}"
BUILD_LOG="${WORK_DIR}/mysql-build.log"

info() { echo "[INFO] $*"; }
warn() { echo "[WARN] $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

# ------------------------------ 基础环境检查 ---------------------------------
[ "$(id -u)" -eq 0 ] || die "请以 root 运行（CI 容器内默认 root；Kylin 本机请用 sudo）"
[ "$(uname -m)" = "aarch64" ] || die "本脚本仅支持 aarch64，当前架构：$(uname -m)"

if command -v dnf >/dev/null 2>&1; then
  PKG_MGR="dnf"
elif command -v yum >/dev/null 2>&1; then
  PKG_MGR="yum"
else
  die "未找到 dnf/yum，本脚本面向银河麒麟 V10 / AlmaLinux 8 / Rocky 8 等 RPM 发行版"
fi

for cmd in awk sed grep tar gzip curl md5sum; do
  command -v "${cmd}" >/dev/null 2>&1 || die "缺少命令：${cmd}"
done

# 运行期临时目录（打包暂存、冒烟测试数据）；退出时清理
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mysql-build.XXXXXX")"
SMOKE_PID=""
cleanup() {
  if [ -n "${SMOKE_PID}" ] && kill -0 "${SMOKE_PID}" 2>/dev/null; then
    kill "${SMOKE_PID}" 2>/dev/null || true
    wait "${SMOKE_PID}" 2>/dev/null || true
  fi
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

# ------------------------------ 1. 安装编译依赖 ------------------------------
info "安装编译依赖（${PKG_MGR}）..."
"${PKG_MGR}" install -y \
  gcc gcc-c++ make cmake binutils ncurses-devel openssl-devel \
  libaio-devel bison tar gzip curl wget perl \
  which findutils diffutils \
  || die "编译依赖安装失败，请检查 ${PKG_MGR} 源/网络（Kylin 本机可参考文档第 4 节）"

if rpm -q numactl-devel >/dev/null 2>&1; then
  info "numactl-devel 已就绪"
else
  if ! "${PKG_MGR}" install -y numactl-devel; then
    warn "numactl-devel 未安装成功：构建将不带 libnuma 支持（不影响 mysqld/InnoDB 核心功能）"
  fi
fi

if ! command -v pkg-config >/dev/null 2>&1; then
  "${PKG_MGR}" install -y pkgconf-pkg-config >/dev/null 2>&1 \
    || "${PKG_MGR}" install -y pkgconfig >/dev/null 2>&1 \
    || true
fi

have_libtirpc() {
  rpm -q libtirpc-devel >/dev/null 2>&1 \
    && command -v rpcgen >/dev/null 2>&1 \
    && [ -f /usr/include/tirpc/rpc/rpc.h ]
}

ensure_libtirpc() {
  local repo
  if have_libtirpc; then
    info "libtirpc-devel / rpcgen 已就绪"
    return 0
  fi

  info "安装 libtirpc-devel / rpcgen（Group Replication 编译依赖）..."
  "${PKG_MGR}" install -y libtirpc-devel rpcgen || true

  # EL8/EL9 等发行版 rpcgen 位于可选仓库（powertools / CRB）
  if ! have_libtirpc; then
    for repo in powertools PowerTools crb CRB; do
      info "尝试启用可选仓库 ${repo} 安装 libtirpc-devel / rpcgen..."
      "${PKG_MGR}" install -y --enablerepo="${repo}" libtirpc-devel rpcgen || true
      if have_libtirpc; then
        break
      fi
    done
  fi

  # 文档 12.2：部分环境只降级了 libtirpc 未装 devel，尝试升级到匹配版本
  if ! have_libtirpc; then
    info "尝试 ${PKG_MGR} upgrade libtirpc libtirpc-devel rpcgen..."
    "${PKG_MGR}" upgrade -y libtirpc libtirpc-devel rpcgen || true
  fi

  if ! have_libtirpc; then
    die "libtirpc-devel / rpcgen 安装失败：请按文档 4.1 / 12.1 安装与已装 libtirpc 匹配的 libtirpc-devel 与 rpcgen 后重试"
  fi
  if ! pkg-config --cflags --libs libtirpc >/dev/null 2>&1; then
    die "pkg-config 无法解析 libtirpc（请安装 pkgconf-pkg-config / pkgconfig）"
  fi
  info "libtirpc 校验通过：$(pkg-config --cflags --libs libtirpc)"
}
ensure_libtirpc

detect_build_jobs() {
  local cpus mem_gb jobs
  cpus="$(nproc 2>/dev/null || echo 2)"
  mem_gb="$(awk '/MemTotal:/ {printf "%d", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo 8)"
  if [ "${mem_gb}" -le 6 ]; then
    jobs=1
  elif [ "${mem_gb}" -le 10 ]; then
    jobs=2
  elif [ "${cpus}" -ge 8 ] && [ "${mem_gb}" -ge 24 ]; then
    jobs=6
  else
    jobs=4
  fi
  if [ "${cpus}" -lt "${jobs}" ]; then
    jobs="${cpus}"
  fi
  echo "${jobs}"
}

if [ -z "${BUILD_JOBS:-}" ]; then
  BUILD_JOBS="$(detect_build_jobs)"
fi
case "${BUILD_JOBS}" in
  ''|*[!0-9]*) die "BUILD_JOBS 必须为正整数：${BUILD_JOBS}" ;;
esac
[ "${BUILD_JOBS}" -ge 1 ] || die "BUILD_JOBS 必须 >= 1"
info "make 并行度：${BUILD_JOBS}（CPU=$(nproc)，内存 $(awk '/MemTotal:/ {printf "%d", $2/1024/1024}' /proc/meminfo)GB）"
info "工具链：$(gcc --version | head -n 1)；$(cmake --version | head -n 1)；$(openssl version 2>/dev/null || true)"

# ------------------------------ 2. 下载/校验源码 ------------------------------
mkdir -p "${WORK_DIR}"
SRC_ARCHIVE="${WORK_DIR}/mysql-boost-${MYSQL_VERSION}.tar.gz"
SRC_DIR="${WORK_DIR}/mysql-${MYSQL_VERSION}"

if [ -n "${MYSQL_BOOST_TARBALL}" ]; then
  [ -f "${MYSQL_BOOST_TARBALL}" ] || die "本地源码包不存在：${MYSQL_BOOST_TARBALL}"
  info "使用本地源码包：${MYSQL_BOOST_TARBALL}"
  cp -f "${MYSQL_BOOST_TARBALL}" "${SRC_ARCHIVE}"
else
  info "下载源码包：${MYSQL_BOOST_URL}"
  # CNB 等国内节点直连海外源可能很慢：放宽总超时，并在持续低速 2 分钟时中断重试
  curl -fSL --retry 3 --retry-delay 5 --connect-timeout 15 --max-time 3600 \
    --speed-limit 1024 --speed-time 120 \
    -o "${SRC_ARCHIVE}" "${MYSQL_BOOST_URL}" \
    || die "源码包下载失败：${MYSQL_BOOST_URL}（可设置 MYSQL_BOOST_TARBALL 使用本地包）"
fi

MD5_VERIFIED="skipped"
if [ -n "${MYSQL_BOOST_MD5}" ]; then
  ACTUAL_MD5="$(md5sum "${SRC_ARCHIVE}" | awk '{print $1}')"
  [ "${ACTUAL_MD5}" = "${MYSQL_BOOST_MD5}" ] \
    || die "源码包 MD5 不匹配：期望 ${MYSQL_BOOST_MD5}，实际 ${ACTUAL_MD5}"
  MD5_VERIFIED="${ACTUAL_MD5}"
  info "源码包 MD5 校验通过：${ACTUAL_MD5}"
fi

# ------------------------------ 3. 解压与源码补丁 ----------------------------
rm -rf "${SRC_DIR}"
info "解压源码到 ${SRC_DIR} ..."
tar -xzf "${SRC_ARCHIVE}" -C "${WORK_DIR}" || die "源码解压失败"
[ -f "${SRC_DIR}/CMakeLists.txt" ] || die "源码目录缺少 CMakeLists.txt：${SRC_DIR}"
[ -f "${SRC_DIR}/boost/boost_1_59_0/boost/config.hpp" ] \
  || die "未找到 boost/boost_1_59_0（请确认使用的是 mysql-boost-${MYSQL_VERSION}.tar.gz）"

# 文档 7 / 12.4：麒麟 V10 等 glibc 2.28 环境编译 sql/mysqld.cc 报
# "prctl was not declared in this scope"，预先补充 <sys/prctl.h>（幂等）
PRCTL_PATCH="not-needed"
if ! grep -q '#include <sys/prctl.h>' "${SRC_DIR}/sql/mysqld.cc"; then
  sed -i '1i #include <sys/prctl.h>' "${SRC_DIR}/sql/mysqld.cc"
  PRCTL_PATCH="applied"
  info "已在 sql/mysqld.cc 补充 #include <sys/prctl.h>"
fi

# ------------------------------ 4. CMake 配置与编译 --------------------------
mkdir -p "${SRC_DIR}/build"

# 与部署文档第 6 节已验证参数保持一致（仅路径按环境变量，默认即文档路径）
CMAKE_ARGS=(
  -DCMAKE_INSTALL_PREFIX="${MYSQL_INSTALL_PREFIX}"
  -DMYSQL_DATADIR="${MYSQL_DATADIR}"
  -DSYSCONFDIR=/etc
  -DWITH_SSL=system
  -DWITH_BOOST=../boost/boost_1_59_0
  -DWITH_UNIT_TESTS=OFF
  -DWITH_MYSQLX=OFF
  -DWITH_EMBEDDED_SERVER=OFF
  -DENABLE_DOWNLOADS=0
  -DENABLE_DTRACE=OFF
  -DCMAKE_C_FLAGS=-O2
  -DCMAKE_CXX_FLAGS=-O2
)

info "CMake 配置（与文档第 6 节参数一致）..."
cd "${SRC_DIR}/build"
if ! cmake .. "${CMAKE_ARGS[@]}" 2>&1 | tee "${BUILD_LOG}"; then
  die "CMake 配置失败，详见 ${BUILD_LOG}"
fi

info "编译 MySQL ${MYSQL_VERSION}（make -j${BUILD_JOBS}，日志 ${BUILD_LOG}）..."
if ! make -j"${BUILD_JOBS}" 2>&1 | tee -a "${BUILD_LOG}"; then
  tail -n 80 "${BUILD_LOG}" >&2 || true
  die "编译失败：完整日志 ${BUILD_LOG}（可尝试降低 BUILD_JOBS，见文档 12.5）"
fi

info "安装到 ${MYSQL_INSTALL_PREFIX} ..."
if ! make install 2>&1 | tee -a "${BUILD_LOG}"; then
  die "make install 失败，详见 ${BUILD_LOG}"
fi
cd "${ROOT_DIR}"

# ------------------------------ 5. 安装产物校验 ------------------------------
MYSQLD="${MYSQL_INSTALL_PREFIX}/bin/mysqld"
MYSQL="${MYSQL_INSTALL_PREFIX}/bin/mysql"
MYSQLADMIN="${MYSQL_INSTALL_PREFIX}/bin/mysqladmin"
[ -x "${MYSQLD}" ] || die "未找到 ${MYSQLD}"
[ -x "${MYSQL}" ] || die "未找到 ${MYSQL}"
[ -x "${MYSQLADMIN}" ] || die "未找到 ${MYSQLADMIN}"

VERSION_OUT="$("${MYSQLD}" --version 2>&1 || true)"
info "安装产物版本：${VERSION_OUT}"
case "${VERSION_OUT}" in
  *"Ver ${MYSQL_VERSION}"*aarch64*) ;;
  *) die "mysqld 版本/架构不符合预期（期望 Ver ${MYSQL_VERSION} ... aarch64）：${VERSION_OUT}" ;;
esac

max_version_symbol() {  # $1=ELF 文件 $2=符号前缀（如 GLIBC_ / GLIBCXX_）
  strings -a "$1" 2>/dev/null | grep -oE "$2[0-9]+(\.[0-9]+)+" | sort -V | tail -n 1 || true
}
GLIBC_MAX="$(max_version_symbol "${MYSQLD}" 'GLIBC_')"
GLIBCXX_MAX="$(max_version_symbol "${MYSQLD}" 'GLIBCXX_')"
info "mysqld 最高符号版本：${GLIBC_MAX:-未知} / ${GLIBCXX_MAX:-未知}"
if [ -n "${GLIBC_MAX}" ] && [ "$(printf '%s\n' 'GLIBC_2.28' "${GLIBC_MAX}" | sort -V | tail -n 1)" != 'GLIBC_2.28' ]; then
  warn "mysqld 需要的 GLIBC 符号 ${GLIBC_MAX} 高于银河麒麟 V10 的 glibc 2.28，请确认目标系统"
fi
if [ -n "${GLIBCXX_MAX}" ] && [ "$(printf '%s\n' 'GLIBCXX_3.4.24' "${GLIBCXX_MAX}" | sort -V | tail -n 1)" != 'GLIBCXX_3.4.24' ]; then
  warn "mysqld 需要的 GLIBCXX 符号 ${GLIBCXX_MAX} 高于 Kylin V10（GCC 7.3）的 GLIBCXX_3.4.24，请确认目标机 libstdc++"
fi

# ------------------------------ 6. 冒烟测试 ----------------------------------
if [ "${SMOKE_TEST}" = "1" ]; then
  info "冒烟测试：--initialize-insecure → 启动 → 建库建表读写 → 关闭..."
  SMOKE_DIR="${TMP_ROOT}/smoke"
  SMOKE_DATA="${SMOKE_DIR}/data"
  SMOKE_SOCK="${SMOKE_DIR}/mysql.sock"
  SMOKE_ERR="${SMOKE_DIR}/error.log"
  mkdir -p "${SMOKE_DATA}"

  if ! "${MYSQLD}" --no-defaults --initialize-insecure \
      --basedir="${MYSQL_INSTALL_PREFIX}" --datadir="${SMOKE_DATA}" \
      --user=root --innodb-flush-method=fsync \
      --log-error="${SMOKE_DIR}/init.log"; then
    tail -n 80 "${SMOKE_DIR}/init.log" >&2 || true
    die "冒烟测试初始化失败"
  fi

  "${MYSQLD}" --no-defaults \
    --basedir="${MYSQL_INSTALL_PREFIX}" --datadir="${SMOKE_DATA}" \
    --socket="${SMOKE_SOCK}" --pid-file="${SMOKE_DIR}/mysqld.pid" \
    --skip-networking --log-error="${SMOKE_ERR}" \
    --user=root --server-id=1 \
    --log-bin="${SMOKE_DATA}/mysql-bin" --binlog-format=ROW \
    --gtid-mode=ON --enforce-gtid-consistency=ON \
    --character-set-server=utf8mb4 --collation-server=utf8mb4_general_ci \
    --innodb-buffer-pool-size=128M --innodb-flush-method=fsync \
    --skip-name-resolve >/dev/null 2>&1 &
  SMOKE_PID=$!

  SMOKE_READY=0
  for _ in $(seq 1 120); do
    if "${MYSQLADMIN}" --no-defaults --socket="${SMOKE_SOCK}" -uroot ping >/dev/null 2>&1; then
      SMOKE_READY=1
      break
    fi
    if ! kill -0 "${SMOKE_PID}" 2>/dev/null; then
      break
    fi
    sleep 1
  done
  if [ "${SMOKE_READY}" != "1" ]; then
    tail -n 80 "${SMOKE_ERR}" >&2 || true
    die "冒烟测试启动失败/超时"
  fi

  if ! SMOKE_QUERY="$("${MYSQL}" --no-defaults --socket="${SMOKE_SOCK}" -uroot -N -B \
      -e "SELECT VERSION(), @@version_compile_os, @@version_compile_machine, @@innodb_page_size;")"; then
    tail -n 80 "${SMOKE_ERR}" >&2 || true
    die "冒烟测试版本查询失败"
  fi
  info "冒烟查询：${SMOKE_QUERY}"
  case "${SMOKE_QUERY}" in
    *"${MYSQL_VERSION}"*aarch64*16384*) ;;
    *) die "冒烟查询结果不符合预期：${SMOKE_QUERY}" ;;
  esac

  "${MYSQL}" --no-defaults --socket="${SMOKE_SOCK}" -uroot -e "
CREATE DATABASE test_arm;
USE test_arm;
CREATE TABLE t (
  id INT PRIMARY KEY AUTO_INCREMENT,
  name VARCHAR(50),
  ts TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);
INSERT INTO t(name) VALUES ('ok');
" || die "冒烟测试建库建表写入失败"

  if ! SMOKE_COUNT="$("${MYSQL}" --no-defaults --socket="${SMOKE_SOCK}" -uroot -N -B \
      -e "SELECT COUNT(*) FROM test_arm.t;")"; then
    tail -n 80 "${SMOKE_ERR}" >&2 || true
    die "冒烟测试读取失败"
  fi
  [ "${SMOKE_COUNT}" = "1" ] || die "冒烟测试读写校验失败：COUNT=${SMOKE_COUNT}"

  "${MYSQL}" --no-defaults --socket="${SMOKE_SOCK}" -uroot \
    -e "DROP DATABASE test_arm;" || die "冒烟测试删库失败"

  "${MYSQLADMIN}" --no-defaults --socket="${SMOKE_SOCK}" -uroot shutdown >/dev/null 2>&1 || true
  SMOKE_STOPPED=0
  for _ in $(seq 1 30); do
    if ! kill -0 "${SMOKE_PID}" 2>/dev/null; then
      SMOKE_STOPPED=1
      break
    fi
    sleep 1
  done
  if [ "${SMOKE_STOPPED}" != "1" ]; then
    kill "${SMOKE_PID}" 2>/dev/null || true
    wait "${SMOKE_PID}" 2>/dev/null || true
    SMOKE_PID=""
    die "冒烟测试：mysqld 关闭超时"
  fi
  wait "${SMOKE_PID}" 2>/dev/null || true
  SMOKE_PID=""
  info "冒烟测试通过"
fi

# ------------------------------ 7. 打包 --------------------------------------
PKG_NAME="mysql-${MYSQL_VERSION}-linux-aarch64"
STAGE_ROOT="${TMP_ROOT}/pkg"
STAGE="${STAGE_ROOT}/${PKG_NAME}"
mkdir -p "${STAGE}"
cp -a "${MYSQL_INSTALL_PREFIX}/." "${STAGE}/"

DATA_ROOT_DIR="$(dirname "${MYSQL_DATADIR}")"
RUN_DIR="${DATA_ROOT_DIR}/run"
LOG_DIR="${DATA_ROOT_DIR}/log"

cat > "${STAGE}/my.cnf.example" <<EOF
# MySQL ${MYSQL_VERSION} 示例配置（与部署文档 8.2 节一致）
# 使用：cp my.cnf.example /etc/my.cnf 后按实际环境调整内存/端口/目录
[mysqld]
user = mysql
basedir = ${MYSQL_INSTALL_PREFIX}
datadir = ${MYSQL_DATADIR}
socket = ${RUN_DIR}/mysql.sock
pid-file = ${RUN_DIR}/mysqld.pid
log-error = ${LOG_DIR}/mysqld.log
port = 3306
server-id = 1

character-set-server = utf8mb4
collation-server = utf8mb4_general_ci

log_bin = ${MYSQL_DATADIR}/mysql-bin
binlog_format = ROW
binlog_row_image = FULL
expire_logs_days = 7

gtid_mode = ON
enforce_gtid_consistency = ON

innodb_buffer_pool_size = 1G
innodb_log_file_size = 256M
innodb_flush_method = fsync
skip_name_resolve = ON

[client]
socket = ${RUN_DIR}/mysql.sock
default-character-set = utf8mb4
EOF

BUILD_OS_NAME="unknown"
if [ -f /etc/os-release ]; then
  BUILD_OS_NAME="$(. /etc/os-release && echo "${PRETTY_NAME:-unknown}")"
fi

cat > "${STAGE}/BUILD-INFO.txt" <<EOF
MySQL binary build info
=======================
MYSQL_VERSION=${MYSQL_VERSION}
TARGET_OS=linux
TARGET_ARCH=aarch64
PACKAGE=${PKG_NAME}.tar.gz
TARGET_COMPAT=glibc 2.28 / OpenSSL 1.1.1 / GCC 7-8 (银河麒麟 V10 aarch64 已验证环境)
MYSQL_INSTALL_PREFIX=${MYSQL_INSTALL_PREFIX}
MYSQL_DATADIR=${MYSQL_DATADIR}
MYSQL_BOOST_URL=${MYSQL_BOOST_URL}
MYSQL_BOOST_MD5=${MYSQL_BOOST_MD5}
MYSQL_BOOST_MD5_VERIFIED=${MD5_VERIFIED}
PRCTL_PATCH=${PRCTL_PATCH}
CMAKE_OPTIONS=${CMAKE_ARGS[*]}
BUILD_OS=${BUILD_OS_NAME}
BUILD_GCC=$(gcc --version | head -n 1)
BUILD_CMAKE=$(cmake --version | head -n 1)
BUILD_OPENSSL=$(openssl version 2>/dev/null || true)
BUILD_GLIBC=$(ldd --version 2>&1 | head -n 1 || true)
BUILD_JOBS=${BUILD_JOBS}
SMOKE_TEST=${SMOKE_TEST}
MYSQLD_VERSION=${VERSION_OUT}
MAX_REQUIRED_GLIBC=${GLIBC_MAX}
MAX_REQUIRED_GLIBCXX=${GLIBCXX_MAX}
BUILD_TIME_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

for f in COPYING LICENSE; do
  if [ -f "${SRC_DIR}/${f}" ]; then
    cp -f "${SRC_DIR}/${f}" "${STAGE}/${f}"
  fi
done

mkdir -p "${OUT_DIR}"
rm -f "${OUT_DIR}/${PKG_NAME}.tar.gz" "${OUT_DIR}/SHA256SUMS"
info "打包 ${OUT_DIR}/${PKG_NAME}.tar.gz ..."
tar -czf "${OUT_DIR}/${PKG_NAME}.tar.gz" -C "${STAGE_ROOT}" "${PKG_NAME}"

sha256_line() {  # $1=文件名（在 OUT_DIR 内）
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1"
  else
    die "缺少 sha256sum/shasum，无法生成校验文件"
  fi
}
(
  cd "${OUT_DIR}"
  sha256_line "${PKG_NAME}.tar.gz" > SHA256SUMS
)

echo
info "构建完成，产物如下："
ls -lh "${OUT_DIR}/${PKG_NAME}.tar.gz" "${OUT_DIR}/SHA256SUMS"
cat "${OUT_DIR}/SHA256SUMS"

info "部署提示（详见 mysql/01-standalone/mysql-5.7.44-kylin-v10-aarch64-source-build.md 第 8~10 节）："
info "  mkdir -p ${MYSQL_INSTALL_PREFIX} && tar -xzf ${PKG_NAME}.tar.gz -C ${MYSQL_INSTALL_PREFIX} --strip-components=1"
info "  cp ${MYSQL_INSTALL_PREFIX}/my.cnf.example /etc/my.cnf   # 按需调整后执行 mysqld --initialize --user=mysql"
