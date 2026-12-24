#!/usr/bin/env bash
# =============================================================
# antigravity-proxy-mac — 三款应用直连免命令启动 & 固定证书签名适配脚本
# 支持：
#   1. Antigravity IDE (/Applications/Antigravity IDE.app)
#   2. Antigravity     (/Applications/Antigravity.app)
#   3. Gemini          (/Applications/Gemini.app)
#
# 用法：
#   ./setup_apps.sh           # 安装/更新三款应用的原生 Wrapper 与固定证书签名
#   ./setup_apps.sh restore   # 一键还原三款应用到官方原始状态
# =============================================================

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${BLUE}[信息]${NC} $*"; }
ok()    { echo -e "${GREEN}[成功]${NC} $*"; }
warn()  { echo -e "${YELLOW}[警告]${NC} $*"; }
error() { echo -e "${RED}[错误]${NC} $*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_SUPPORT_DIR="${HOME}/Library/Application Support/antigravity-proxy"
SIGNER_NAME="AntigravityProxySigner"
KEYCHAIN_DB="${HOME}/Library/Keychains/login.keychain-db"

TARGETS=(
    "Antigravity IDE|/Applications/Antigravity IDE.app/Contents/MacOS/Electron"
    "Antigravity|/Applications/Antigravity.app/Contents/MacOS/Antigravity"
    "Gemini|/Applications/Gemini.app/Contents/MacOS/Gemini"
)

# ---------- 还原模式 ----------
if [[ "${1:-}" == "restore" ]]; then
    echo -e "${CYAN}=================================================${NC}"
    echo -e "${CYAN}  还原所有已适配应用至官方原始状态               ${NC}"
    echo -e "${CYAN}=================================================${NC}"
    for item in "${TARGETS[@]}"; do
        name="${item%%|*}"
        exec_path="${item#*|}"
        if [[ -f "${exec_path}.orig" ]]; then
            cp -p "${exec_path}.orig" "$exec_path"
            rm -f "${exec_path}.real" "${exec_path}.orig"
            ok "已还原 ${name}: ${exec_path}"
        elif [[ -f "${exec_path}.real" ]]; then
            mv -f "${exec_path}.real" "$exec_path"
            ok "已从 .real 还原 ${name}: ${exec_path}"
        else
            info "跳过 ${name}（未发现修改记录）"
        fi
    done
    exit 0
fi

# ---------- 1. 确保已编译 dylib 与 app_wrapper ----------
mkdir -p "$APP_SUPPORT_DIR"

if [[ ! -f "${SCRIPT_DIR}/output/antigravity_proxy.dylib" || ! -f "${SCRIPT_DIR}/output/app_wrapper" ]]; then
    info "正在编译 dylib 与通用原生启动器..."
    (cd "$SCRIPT_DIR" && make all >/dev/null)
    ok "编译完成"
fi

cp -f "${SCRIPT_DIR}/output/antigravity_proxy.dylib" "${APP_SUPPORT_DIR}/antigravity_proxy.dylib"
cp -f "${SCRIPT_DIR}/output/app_wrapper" "${APP_SUPPORT_DIR}/app_wrapper"
if [[ -f "${SCRIPT_DIR}/config.json" && ! -f "${APP_SUPPORT_DIR}/config.json" ]]; then
    cp -f "${SCRIPT_DIR}/config.json" "${APP_SUPPORT_DIR}/config.json"
fi
if [[ -f "${SCRIPT_DIR}/launch.sh" ]]; then
    cp -f "${SCRIPT_DIR}/launch.sh" "${APP_SUPPORT_DIR}/launch.sh"
    chmod +x "${APP_SUPPORT_DIR}/launch.sh"
fi

# ---------- 2. 确保本机存在固定的 Code Signing 证书 ----------
ensure_codesign_identity() {
    local existing
    existing="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    if [[ "$existing" == *"$SIGNER_NAME"* ]]; then
        ok "检测到固定代码签名证书: ${SIGNER_NAME} ✓"
        return 0
    fi

    if ! command -v openssl &>/dev/null; then
        warn "未找到 openssl，将回退到 ad-hoc 签名（可能导致 Keychain 反复弹窗）"
        SIGNER_NAME="-"
        return 0
    fi

    info "正在创建本地固定代码签名证书 (${SIGNER_NAME})，用于避免 Keychain 反复输密码..."
    local tmp_dir
    tmp_dir="$(mktemp -d)"

    cat > "${tmp_dir}/cert.cfg" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_codesign
prompt             = no

[ req_dn ]
CN = ${SIGNER_NAME}
O  = AntigravityProxyLocal

[ v3_codesign ]
basicConstraints = critical, CA:FALSE
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "${tmp_dir}/key.pem" \
        -out "${tmp_dir}/cert.pem" \
        -days 3650 \
        -config "${tmp_dir}/cert.cfg" >/dev/null 2>&1

    openssl pkcs12 -export \
        -out "${tmp_dir}/cert.p12" \
        -inkey "${tmp_dir}/key.pem" \
        -in "${tmp_dir}/cert.pem" \
        -passout pass:antigravity \
        -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 >/dev/null 2>&1

    security import "${tmp_dir}/cert.p12" \
        -k "$KEYCHAIN_DB" \
        -P "antigravity" \
        -T /usr/bin/codesign >/dev/null 2>&1

    security add-trusted-cert -r trustRoot -p codeSign \
        -k "$KEYCHAIN_DB" \
        "${tmp_dir}/cert.pem" >/dev/null 2>&1 || true

    rm -rf "$tmp_dir"

    existing="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    if [[ "$existing" == *"$SIGNER_NAME"* ]]; then
        ok "固定代码签名证书创建并信任成功 ✓"
    else
        warn "证书未能成为有效代码签名身份，将回退到 ad-hoc 签名"
        SIGNER_NAME="-"
    fi
}

ensure_codesign_identity

# 用固定证书签名 dylib
codesign -f -s "$SIGNER_NAME" "${APP_SUPPORT_DIR}/antigravity_proxy.dylib" >/dev/null 2>&1
ok "已使用 [${SIGNER_NAME}] 签名 antigravity_proxy.dylib"

# ---------- 3. 为三款应用逐一部署 Wrapper 与固定签名 ----------
is_our_wrapper() {
    local bin_path="$1"
    grep -a "\[antigravity-proxy\]" "$bin_path" >/dev/null 2>&1
}

sign_binary() {
    local target="$1"
    local tmp_bin
    tmp_bin="$(mktemp /tmp/agy_sign.XXXXXX)"
    cp -p "$target" "$tmp_bin"
    codesign -f -s "$SIGNER_NAME" "$tmp_bin" >/dev/null
    mv -f "$tmp_bin" "$target"
    chmod +x "$target"
}

patch_app() {
    local name="$1"
    local exec_path="$2"
    local orig_path="${exec_path}.orig"
    local real_path="${exec_path}.real"

    if [[ ! -f "$exec_path" ]]; then
        warn "未检测到 ${name} (${exec_path})，跳过"
        return 0
    fi

    info "正在适配 ${name}..."

    if is_our_wrapper "$exec_path"; then
        # 当前入口已是新版 Wrapper
        if [[ ! -f "$real_path" ]]; then
            error "${name} 入口为 Wrapper 但缺少 ${real_path}，请先检查或重装应用"
            return 1
        fi
    elif [[ -f "$real_path" ]]; then
        # .real 已存在，判断当前入口是“旧版 Wrapper”还是“应用更新覆盖后的官方新二进制”
        local cur_size
        cur_size="$(stat -f%z "$exec_path")"
        if [[ "$cur_size" -lt 200000 && "$name" == "Antigravity IDE" ]]; then
            info "检测到 ${name} 使用的是旧版 Wrapper，将保留 ${real_path} 并升级为统一 Wrapper"
        else
            info "检测到 ${name} 可能已更新，正在备份新版本并更新 .real..."
            cp -p "$exec_path" "$orig_path"
            mv -f "$exec_path" "$real_path"
        fi
    else
        # 首次适配：若尚无 .orig 则先备份原始文件，再移为 .real
        if [[ ! -f "$orig_path" ]]; then
            cp -p "$exec_path" "$orig_path"
            info "已备份原始文件到: ${orig_path}"
        fi
        mv -f "$exec_path" "$real_path"
    fi

    # 使用固定证书重签真实二进制（移除 Hardened Runtime 限制，同时保留固定签名身份）
    sign_binary "$real_path"

    # 部署原生 Mach-O Wrapper 作为应用主入口，并签名
    cp -f "${APP_SUPPORT_DIR}/app_wrapper" "$exec_path"
    sign_binary "$exec_path"

    ok "${name} 适配完成 ✓（现在可直接点击图标打开，默认走代理）"
}

echo ""
echo -e "${CYAN}=================================================${NC}"
echo -e "${CYAN}  正在为三款应用适配“直接打开走代理 + 固定签名”  ${NC}"
echo -e "${CYAN}=================================================${NC}"
echo ""

for item in "${TARGETS[@]}"; do
    name="${item%%|*}"
    exec_path="${item#*|}"
    patch_app "$name" "$exec_path"
done

echo ""
echo -e "${GREEN}🎉 全部适配完成！${NC}"
echo "提示："
echo "  1. 现在可以直接从 Dock / Spotlight / Finder 点击打开 Antigravity IDE、Antigravity 和 Gemini，均默认走代理。"
echo "  2. 首次启动 Gemini 访问旧钥匙串条目时，若系统弹窗请求钥匙串权限，请点击【始终允许】一次即可永久生效。"
echo "  3. 如需还原任意应用至官方原版，可运行: ./setup_apps.sh restore"
