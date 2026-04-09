#!/bin/bash
# Patch all SWE-Bench Dockerfiles with OpenHands pre-install and optimizations.
#
# Usage:
#   ./scripts/patch_swebench_dockerfiles.sh <datasets_dir>
#
# Example:
#   ./scripts/patch_swebench_dockerfiles.sh /mnt/harbor-datasets/swebench
#
# This script modifies each task's Dockerfile to:
#   1. Install tmux, git, build-essential (required by OpenHands BashSession)
#   2. Pre-install OpenHands (Python 3.13 + openhands-ai via uv)
#   3. Patch OpenHands internals:
#      - Increase LocalRuntime timeout from 120s to 600s
#      - Disable Jupyter plugin (hangs under concurrency)
#      - Skip chown -R on /testbed (slow on overlay fs)
#      - Inject enable_thinking=false into LLM calls (disable model thinking tokens)

set -euo pipefail

DATASET_DIR="${1:?Usage: $0 <datasets_dir>}"

if [ ! -d "$DATASET_DIR" ]; then
    echo "Error: $DATASET_DIR does not exist"
    exit 1
fi

PATCH_BLOCK='
# Pre-install OpenHands with all patches
ENV PATH="/root/.local/bin:$PATH"
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux git build-essential > /dev/null 2>&1
RUN uv python install 3.13 && \
    uv venv /opt/openhands-venv --python 3.13 && \
    SKIP_VSCODE_BUILD=true uv pip install --python /opt/openhands-venv/bin/python openhands-ai && \
    /opt/openhands-venv/bin/python -c "\
import pathlib; venv = pathlib.Path('"'"'/opt/openhands-venv'"'"'); \
[p.write_text(p.read_text().replace('"'"'stop_after_delay(120)'"'"', '"'"'stop_after_delay(600)'"'"')) for p in venv.rglob('"'"'local_runtime.py'"'"')]; \
[p.write_text(p.read_text().replace('"'"'enable_jupyter: bool = Field(default=True)'"'"', '"'"'enable_jupyter: bool = Field(default=False)'"'"')) for p in venv.rglob('"'"'agent_config.py'"'"')]; \
[p.write_text(p.read_text().replace(\"command = f'"'"'chown -R {username}:{group_id} {initial_cwd}'"'"'\", \"command = f'"'"'echo skip chown {initial_cwd}'"'"'\")) for p in venv.rglob('"'"'runtime_init.py'"'"')]; \
[p.write_text(p.read_text().replace(\"kwargs.pop('"'"'extra_body'"'"', None)\", \"kwargs.setdefault('"'"'extra_body'"'"', {}).setdefault('"'"'chat_template_kwargs'"'"', {})['"'"'enable_thinking'"'"'] = False\")) for p in venv.rglob('"'"'llm.py'"'"') if '"'"'extra_body'"'"' in p.read_text()]; \
print('"'"'All patches applied'"'"')"'

count=0
total=$(ls -d "$DATASET_DIR"/*/environment/Dockerfile 2>/dev/null | wc -l)

for df in "$DATASET_DIR"/*/environment/Dockerfile; do
    # Remove any previous patch block
    sed -i '/^# Pre-install OpenHands/,$d' "$df"
    # Remove any previous standalone tmux line
    sed -i '/^RUN apt-get update -qq.*tmux/d' "$df"
    # Append patch block
    echo "$PATCH_BLOCK" >> "$df"
    count=$((count + 1))
done

echo "Patched $count/$total Dockerfiles in $DATASET_DIR"
