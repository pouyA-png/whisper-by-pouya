#!/bin/zsh
# Whisper by Pouya: sets up FnDiktat on an Apple-Silicon Mac. Safe to run again (updates in place).
#   Hold Fn -> record, release -> local Whisper transcript is pasted into the focused app.
set -e
SRC=${0:A:h}
DIR=${FND_DIR:-$HOME/fn-diktat}
APP=${FND_APP:-$HOME/Applications/FnDiktat.app}
CERT_NAME=${FND_CERT_NAME:-FnDiktat Signing}
KC=${FND_KEYCHAIN:-$HOME/Library/Keychains/fndiktat.keychain-db}
step() { print -P "%F{cyan}==>%f $1"; }

# 1. Requirements
[[ $(uname -m) == arm64 ]] || { echo "Braucht einen Mac mit Apple-Chip (M1 oder neuer)." >&2; exit 1; }
command -v swiftc >/dev/null || { echo "Swift fehlt: erst 'xcode-select --install' ausführen." >&2; exit 1; }
command -v uv >/dev/null || { echo "uv fehlt: curl -LsSf https://astral.sh/uv/install.sh | sh" >&2; exit 1; }

# 2. Files (own word list and learned corrections are never overwritten)
step "Dateien nach $DIR"
mkdir -p $DIR/models
cp $SRC/main.swift $SRC/Overlay.swift $SRC/Learner.swift $SRC/worker.py $SRC/cleanup.py $SRC/vad.py \
   $SRC/build.sh $SRC/test.swift $SRC/learntest.swift $DIR/
[[ -f $DIR/woerter.txt ]] || cp $SRC/woerter.txt $DIR/
chmod +x $DIR/build.sh

# 3. Python environment and models (~4 GB download on first run)
step "Python-Umgebung"
[[ -x $DIR/.venv/bin/python ]] || uv venv -q --python 3.13 $DIR/.venv
uv pip install -q --python $DIR/.venv/bin/python mlx-whisper mlx-lm onnxruntime numpy
[[ -f $DIR/models/silero_vad.onnx ]] || curl -fsSL -o $DIR/models/silero_vad.onnx \
  https://raw.githubusercontent.com/snakers4/silero-vad/master/src/silero_vad/data/silero_vad.onnx
step "Modelle laden (Whisper large-v3-turbo + Qwen3 4B)"
$DIR/.venv/bin/python -c "
from huggingface_hub import snapshot_download
for m in ['mlx-community/whisper-large-v3-turbo', 'mlx-community/Qwen3-4B-Instruct-2507-4bit']:
    snapshot_download(m)
print('Modelle bereit')"

# 4. Stable code-signing identity, so macOS keeps the permissions after every rebuild.
#    It lives in its own keychain with a random password: no login-keychain prompts.
if ! security find-identity -p codesigning $KC 2>/dev/null | grep -q "\"$CERT_NAME\""; then
  step "Signatur-Zertifikat \"$CERT_NAME\" anlegen"
  TMP=$(mktemp -d)
  PASS=$(openssl rand -hex 16)
  print -n $PASS > $DIR/.keychain-pass; chmod 600 $DIR/.keychain-pass
  cat > $TMP/cs.cnf <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$CERT_NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
  openssl req -x509 -newkey rsa:2048 -nodes -keyout $TMP/k.pem -out $TMP/c.pem -days 3650 -config $TMP/cs.cnf 2>/dev/null
  openssl pkcs12 -export -legacy -inkey $TMP/k.pem -in $TMP/c.pem -out $TMP/cs.p12 -passout pass:$PASS 2>/dev/null \
    || openssl pkcs12 -export -inkey $TMP/k.pem -in $TMP/c.pem -out $TMP/cs.p12 -passout pass:$PASS
  [[ -f $KC ]] || security create-keychain -p $PASS $KC
  security unlock-keychain -p $PASS $KC
  security set-keychain-settings $KC
  security import $TMP/cs.p12 -k $KC -P $PASS -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple: -s -k $PASS $KC >/dev/null
  rm -rf $TMP
  # add to the user's keychain search list, keeping the existing entries
  existing=(${(f)"$(security list-keychains -d user | tr -d ' "')"})
  (( ${existing[(Ie)$KC]} )) || security list-keychains -d user -s $existing $KC
fi

# 5. Build
step "App bauen"
pkill -f "$APP/Contents/MacOS/FnDiktat" 2>/dev/null || true
FND_APP=$APP FND_CERT_NAME=$CERT_NAME FND_KEYCHAIN=$KC $DIR/build.sh
(cd $DIR && swiftc -O test.swift -o fnd-test 2>/dev/null && swiftc -O learntest.swift -o fnd-learntest 2>/dev/null) || true

# 6. Fn/Globe key: "Do nothing", otherwise macOS opens emoji picker or its own dictation
defaults write com.apple.HIToolbox AppleFnUsageType -int 0

# 7. Start at login
if [[ -z $FND_SKIP_LOGIN ]]; then
  osascript -e "tell application \"System Events\" to if not (exists login item \"FnDiktat\") then make login item at end with properties {path:\"$APP\", hidden:true}" >/dev/null
fi

[[ -n $FND_NO_OPEN ]] || open $APP
step "Fertig. Beim ersten Start erlauben: Mikrofon, Eingabeüberwachung, Bedienungshilfen (jeweils FnDiktat)."
