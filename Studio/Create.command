#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")"
envdir="$HOME/Library/Application Support/AURUM IV Studio/venv"
if ! "$envdir/bin/python" -c 'import reportlab, PIL; from PIL.Image import Resampling' 2>/dev/null; then
    py=""
    for candidate in python3.13 python3.12 python3.11 python3.10 /opt/homebrew/bin/python3.13 /usr/local/bin/python3 python3; do
        if "$candidate" -c 'import sys;sys.exit(sys.version_info < (3,10))' 2>/dev/null; then
            py=$candidate
            break
        fi
    done
    if [[ -z "$py" ]]; then echo "请先安装 Python 3.10 或更高版本。"; exit 1; fi
    "$py" -m venv "$envdir"
    "$envdir/bin/python" -m pip --disable-pip-version-check install --only-binary=:all: -r requirements.txt
fi
brief=${1:-story.json}
if [[ ! -e "$brief" && $# -eq 0 ]]; then
    cp -n example.json story.json
    echo "首次生成虚构样册。编辑 story.json 后再次双击即可生成自己的版本。"
fi
out="$(dirname "$brief")/Keepsake-$(date +%Y%m%d-%H%M%S).pdf"
"$envdir/bin/python" album.py "$brief" "$out"
echo "已在本机生成普通 PDF，请妥善保管。$out"
