#!/bin/bash
# Exercises the production sync engine against a disposable Altus instance.
set -euo pipefail
cd "$(dirname "$0")/../../.."
fixture=$(mktemp -d)
trap 'if [[ -n ${server_pid:-} ]]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi; rm -rf "$fixture"' EXIT
mkdir -p "$fixture"/{logs,storage,local,sessions,public}
cp -R public/{app,ohcrud,vendor,index.php,routes.php,settings.docker.sample.php} "$fixture/public/"
python3 - "$fixture" <<'PY'
import pathlib,re,sys
root=pathlib.Path(sys.argv[1])
settings=root/'public/settings.php'
text=(root/'public/settings.docker.sample.php').read_text()
text=re.sub(r"define\('__ALTUS_STORAGE_PATH__', .*?;","define('__ALTUS_STORAGE_PATH__', '"+str(root)+"/storage/');",text)
text=text.replace('/data/data.sqlite3',str(root/'database.sqlite3'))
text=re.sub(r"define\('__OHCRUD_DEBUG_MODE__', (false|true)\);","define('__OHCRUD_DEBUG_MODE__', true);",text)
text=text.replace("'/logs/'",repr(str(root/'logs')+'/')).replace('CHANGE_ME_WITH_SETUP', 'A'*32)
settings.write_text(text)
assert str(root/'database.sqlite3') in text
PY
port=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
php -d "session.save_path=$fixture/sessions" -S "127.0.0.1:$port" -t "$fixture/public" "$fixture/public/index.php" >"$fixture/server.log" 2>&1 &
server_pid=$!
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
xcrun swiftc clients/macos/Altus/{Cloud,State,SyncEngine}.swift clients/macos/Tests/Integration.swift -o "$fixture/tests"
"$fixture/tests" "$fixture" "$port"
