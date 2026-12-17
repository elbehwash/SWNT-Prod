#!/usr/bin/env bash
# Builds the phone web demo: the combined SWNTQ Demo app (customer + shop switch) for the web, installable on an
# iPhone or Android home screen. Output: build/phone-demo (static files; no .bin/.frag, no service worker).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/build/phone-demo"
(cd "$ROOT/apps/demo" && flutter build web --release --no-web-resources-cdn --csp --no-wasm-dry-run --dart-define=DEMO=true)
web="$ROOT/apps/demo/build/web"
rm -rf "$OUT"; mkdir -p "$OUT/canvaskit/chromium"
cp -r "$web/assets" "$web/icons" "$web/favicon.png" "$web/flutter.js" "$web/flutter_bootstrap.js" "$web/index.html" "$web/main.dart.js" "$web/manifest.json" "$OUT/"
cp "$web/canvaskit/canvaskit."{js,wasm} "$OUT/canvaskit/"
cp "$web/canvaskit/chromium/canvaskit."{js,wasm} "$OUT/canvaskit/chromium/"
find "$OUT/assets" \( -name "*.bin" -o -name "*.frag" -o -name NOTICES \) -delete
sed -i 's#<base href="/">##' "$OUT/index.html"
python3 - "$OUT/flutter_bootstrap.js" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
open(p, 'w').write(re.sub(r'_flutter\.loader\.load\(\{.*?\}\);\s*$', '_flutter.loader.load({});\n', s, flags=re.S))
PY
echo "Phone demo built in $OUT"
