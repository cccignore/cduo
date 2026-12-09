#!/bin/bash
# 给菜单栏程序建一个本机自用的代码签名证书「Cduo Local」，以后 Cduo.app 都用它签名。
#   bash sign_setup.sh            建证书（钥匙串里已经有就直接用），之后重装一次 Cduo 生效
#   bash sign_setup.sh --remove   不再用证书签名，并从钥匙串里删掉它
#
# 为什么：macOS 的「辅助功能」授权认的是 App 的签名。没有证书时只能临时签名（ad-hoc），菜单栏程序
# 每更新一次，旧授权就作废，要去系统设置里删掉再加。用固定的证书签名，更新后授权一直有效。
# 证书只放在你自己的登录钥匙串里，只能用来签代码；系统不会因此信任它做别的事。
set -euo pipefail
NAME="Cduo Local"
KC="${CDUO_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
MARK="$HOME/.cduo/sign-identity"
mkdir -p "$HOME/.cduo"

if [ "${1:-}" = "--remove" ]; then
  rm -f "$MARK"
  security delete-identity -c "$NAME" "$KC" >/dev/null 2>&1 \
    || security delete-certificate -c "$NAME" "$KC" >/dev/null 2>&1 || true
  echo "✓ 已删除签名证书「${NAME}」，之后菜单栏程序用临时签名（重装一次 Cduo 生效）"
  exit 0
fi

D="$(mktemp -d)"
chmod 700 "$D"
trap 'rm -rf "$D"' EXIT

if ! security find-certificate -c "$NAME" "$KC" >/dev/null 2>&1; then
  cat > "$D/cfg" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = Cduo Local
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$D/key.pem" -out "$D/cert.pem" -days 3650 \
    -config "$D/cfg" >/dev/null 2>&1
  PW="$(/usr/bin/openssl rand -hex 16)"
  /usr/bin/openssl pkcs12 -export -inkey "$D/key.pem" -in "$D/cert.pem" -name "$NAME" -out "$D/id.p12" \
    -passout "pass:$PW"
  rm -f "$D/key.pem"
  # -T：只允许 codesign 用这把私钥，签名时不弹「允许访问钥匙串」
  security import "$D/id.p12" -k "$KC" -P "$PW" -T /usr/bin/codesign >/dev/null
  unset PW
  echo "✓ 已在钥匙串里建好签名证书「${NAME}」（10 年有效）"
fi

# 试签一次，确认真能用；不能用就不记，菜单栏程序照旧用临时签名
cp /bin/echo "$D/probe"
if codesign --force --sign "$NAME" --keychain "$KC" "$D/probe" >/dev/null 2>&1 \
   && codesign -d -r- "$D/probe" 2>&1 | grep -q "certificate leaf"; then
  echo "$NAME" > "$MARK"
  rm -f "$HOME/.cduo/sign-identity.no"
  echo "✓ 菜单栏程序以后用「${NAME}」签名，更新后「辅助功能」授权不会再失效"
else
  echo "✗ 证书「${NAME}」签不了名，菜单栏程序先照旧用临时签名" >&2
  exit 1
fi
