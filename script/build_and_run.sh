#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mode="${1:-run}"
bundle="$PWD/QuotaBar.app"
case "$mode" in
  run|--debug|--logs|--telemetry|--verify) ;;
  *) echo "Usage: $0 [run|--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac

# Only stop our GUI instance. Leave --once and --self-test processes alone.
pkill -u "$(id -u)" -f '/QuotaBar[.]app/Contents/MacOS/QuotaBar( --show-panel)?$' || true
make test
if [[ "$mode" == --debug ]]; then
    exec lldb -- "$bundle/Contents/MacOS/QuotaBar"
fi

unset http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY
unset SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS REQUESTS_CA_BUNDLE CURL_CA_BUNDLE
if [[ "$mode" == --verify ]]; then
    /usr/bin/open -n "$bundle" --args --show-panel
else
    /usr/bin/open -n "$bundle"
fi
case "$mode" in
  --verify)
    sleep 1
    ps -p "$(pgrep -x -u "$(id -u)" QuotaBar | paste -sd, -)" -o pid,comm | grep -F "$bundle/Contents/MacOS/QuotaBar"
    ;;
  --logs) /usr/bin/log stream --info --style compact --predicate 'process == "QuotaBar"' ;;
  --telemetry) /usr/bin/log stream --info --style compact --predicate 'subsystem == "com.hanzhang.quotabar"' ;;
esac
