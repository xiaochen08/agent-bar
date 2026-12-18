#!/usr/bin/env bash
# 一键生成本机持久代码签名证书 (AgentBarSign)
# 作用：生成后，无论是本地重新编译还是从 GitHub 自动更新版本，都会使用固定证书签名，
#       macOS 辅助功能 (TCC) 权限永久有效，再也不需要每次更新后重新开关权限！

set -euo pipefail

CERT_NAME="AgentBarSign"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep -q "\"$CERT_NAME\""; then
  echo "✓ 本机钥匙串中已存在代码签名证书：$CERT_NAME"
else
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT

  cat > "$TMP_DIR/cert.cnf" <<EOF
[ req ]
distinguished_name = req_dn
x509_extensions = codesign_ext
prompt = no

[ req_dn ]
CN = $CERT_NAME
O = AgentBar Local Code Signing

[ codesign_ext ]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:FALSE
EOF

  echo "==> 正在生成 10 年期本机自签名代码签名证书 ($CERT_NAME)..."
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_DIR/key.pem" \
    -out "$TMP_DIR/cert.pem" \
    -days 3650 \
    -config "$TMP_DIR/cert.cnf" >/dev/null 2>&1

  openssl pkcs12 -export -legacy \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -out "$TMP_DIR/cert.p12" \
    -passout pass:agentbar 2>/dev/null || \
  openssl pkcs12 -export \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -out "$TMP_DIR/cert.p12" \
    -passout pass:agentbar >/dev/null 2>&1

  echo "==> 正在导入到登录钥匙串（如弹出系统认证框，请输入本机密码确认信任）..."
  security import "$TMP_DIR/cert.p12" -k "$KEYCHAIN" -P "agentbar" -T /usr/bin/codesign -A
  security add-trusted-cert -d -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"
  echo "✓ 证书 $CERT_NAME 创建并信任成功！"
fi

if [ -d "/Applications/AgentBar.app" ]; then
  echo "==> 正在用 $CERT_NAME 重新签名 /Applications/AgentBar.app ..."
  pkill -x AgentBar 2>/dev/null || true
  sleep 0.3
  codesign --force --deep --sign "$CERT_NAME" --identifier "com.local.agent-bar" "/Applications/AgentBar.app"
  tccutil reset Accessibility com.local.agent-bar 2>/dev/null || true
  open "/Applications/AgentBar.app"
  echo "✓ 完成！请最后一次在「系统设置 → 辅助功能」勾选 AgentBar，此后升级永久免重复授权！"
fi
