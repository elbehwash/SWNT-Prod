#!/usr/bin/env bash
# Builds the browser demo: both apps for the web with the built-in test backend (DEMO=true),
# side by side on one page. Output: build/demo-site (static files; any web server can host them).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/build/demo-site"
rm -rf "$OUT"; mkdir -p "$OUT/canvaskit/chromium"
for app in customer merchant; do
  (cd "$ROOT/apps/$app" && flutter build web --release --no-web-resources-cdn --csp --no-wasm-dry-run --dart-define=DEMO=true)
  web="$ROOT/apps/$app/build/web"
  mkdir -p "$OUT/$app"
  cp -r "$web/assets" "$web/favicon.png" "$web/splash-logo.png" "$web/flutter.js" "$web/main.dart.js" "$web/index.html" "$OUT/$app/"
  # one shared CanvasKit for both apps, loaded from the page itself (no CDN)
  sed -E 's/_flutter\.loader\.load\(\{[^;]*\}\);/_flutter.loader.load({config:{canvasKitBaseUrl:"..\/canvaskit\/"}});/' \
    <(tr '\n' '\v' < "$web/flutter_bootstrap.js") | tr '\v' '\n' > "$OUT/$app/flutter_bootstrap.js"
  sed -i 's#<base href="/">##' "$OUT/$app/index.html"
done
cp "$ROOT/apps/customer/build/web/canvaskit/canvaskit."{js,wasm} "$OUT/canvaskit/"
cp "$ROOT/apps/customer/build/web/canvaskit/chromium/canvaskit."{js,wasm} "$OUT/canvaskit/chromium/"
# back-office console with its own in-browser test backend
(cd "$ROOT/apps/admin-console" && npm ci --ignore-scripts && npm run build:demo)
cp -r "$ROOT/apps/admin-console/dist-demo" "$OUT/console"
cp "$ROOT/infra/demo/index.html" "$OUT/index.html"
cp "$ROOT/packages/swntq_core/assets/brand/logo.png" "$OUT/logo.png"
echo "Demo built in $OUT. Try it: (cd $OUT && python3 -m http.server 8000), then open http://localhost:8000"
