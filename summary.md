# SWE-Bench Verified Evaluation with OpenHands Agent via Harbor

## Goal
Evaluate model `qwen35` (served at an OpenAI-compatible endpoint) on **SWE-Bench Verified** (500 tasks) using the **OpenHands agent** via the **Harbor framework**.

## Effective Changes

### 1. Docker-in-Docker mount path mapping
**File:** `harbor/src/harbor/environments/docker/docker.py`

Added `_rewrite_host_path()` function and `HARBOR_DOCKER_HOST_PATH_MAP` env var to translate container paths to Docker host paths. In this dstack DinD environment, container path `/mnt` maps to Docker host path `/dstack/persistent`.

### 2. Docker compose CPU limit removal
**File:** `harbor/src/harbor/environments/docker/docker-compose-base.yaml`

Removed `cpus: ${CPUS}` from deploy resource limits. The Docker daemon in this DinD env reports only 1 CPU for the `--cpus` flag, but containers actually have access to all 24 cores without the flag.

### 3. OpenHands agent install() skip
**File:** `harbor/src/harbor/agents/installed/openhands.py`

Added a check at the start of `install()` to skip the entire installation if OpenHands is already pre-installed in the Docker image (`/opt/openhands-venv/bin/python -m openhands.core.main --version`).

### 4. SWE-Bench Dockerfile modifications (all 500 tasks)
**Files:** `datasets/swebench/*/environment/Dockerfile`

Added to each Dockerfile:
- `apt-get install tmux git build-essential` (OpenHands' BashSession requires tmux)
- Full OpenHands pre-install via uv (Python 3.13 + openhands-ai package)
- Patches baked into the installed OpenHands:
  - **Timeout**: `stop_after_delay(120)` -> `stop_after_delay(600)` in `local_runtime.py` (ActionExecutor init can be slow under concurrency)
  - **Jupyter disabled**: `enable_jupyter: bool = Field(default=False)` in `agent_config.py` (Jupyter plugin hangs during concurrent init)
  - **chown skipped**: `chown -R` replaced with `echo skip chown` in `runtime_init.py` (recursive chown on overlay fs is extremely slow with concurrent containers)
  - **Thinking disabled**: `kwargs.pop('extra_body', None)` replaced with injection of `{"chat_template_kwargs": {"enable_thinking": false}}` in `llm.py` (disables model's native thinking tokens for faster inference)

### 5. SWE-Bench task generation
Used the swebench adapter to generate all 500 SWE-Bench Verified task directories under `datasets/swebench/`.

## Run Command

```bash
cd /workspace/harbo/harbor
HARBOR_DOCKER_HOST_PATH_MAP="/mnt:/dstack/persistent" uv run harbor run \
  -p /mnt/harbor-datasets/swebench \
  -o /mnt/harbor-jobs \
  -a openhands -m "openai/qwen35" \
  --ak 'api_base=https://dc85116b94300e2b362dee96d18a021694282ca9-8000.dstack-pha-in2.phala.network/v1' \
  --ak 'model_info={"max_input_tokens":131072,"max_output_tokens":65536}' \
  --ae "LLM_API_KEY=dummy-key" --ae "LLM_NUM_RETRIES=5" --ae "LLM_DROP_PARAMS=true" \
  -n 4 -r 1 --retry-include NonZeroAgentExitCodeError --retry-include RuntimeError \
  -y --no-force-build --delete
```

## Monitor

```bash
JOB_DIR=$(ls -td /mnt/harbor-jobs/*/ | head -1)
python3 -c "
import json, os, glob
job_dir = '$JOB_DIR'
solved=not_solved=exceptions=running=0
for d in sorted(glob.glob(os.path.join(job_dir, '*/'))):
    rf = os.path.join(d, 'result.json')
    if not os.path.exists(rf): running += 1; continue
    r = json.load(open(rf))
    if r.get('exception_info'): exceptions += 1
    else:
        vr = r.get('verifier_result', {})
        rw = vr.get('rewards', {}).get('reward', vr.get('reward', 0))
        if rw == 1.0: solved += 1
        else: not_solved += 1
f = solved + not_solved + exceptions
print(f'Progress: {f}/500 ({running} running) | Solved: {solved} | Not solved: {not_solved} | Exceptions: {exceptions}')
if solved + not_solved > 0: print(f'Resolve rate: {100*solved/(solved+not_solved):.1f}%')
"
```

## Issues Diagnosed and Fixed

| Issue | Root Cause | Fix |
|-------|-----------|-----|
| Docker volume mount fails | DinD: `/mnt` inside container != `/mnt` on Docker host | `HARBOR_DOCKER_HOST_PATH_MAP` path rewriting |
| OpenHands ConnectError (~70% failure) | tmux not installed in SWE-bench containers | Added tmux to Dockerfiles |
| ActionExecutor init timeout | 120s hardcoded timeout too short under concurrency | Patched to 600s |
| ActionExecutor init hangs | `chown -R /testbed` on overlay fs + concurrent I/O | Patched out chown |
| ActionExecutor init hangs (2) | Jupyter plugin init deadlocks under concurrency | Disabled jupyter |
| Agent loops with empty responses | Blanket `default=True->False` patch disabled all agent tools | Fixed to only patch `enable_jupyter` |
| Slow install per container | OpenHands re-installed on every trial start | Pre-installed in Dockerfile + install() skip |
| Container CPU limit errors | `docker info` reports 1 CPU, compose tries to set `cpus: 1` | Removed CPU limit from compose |
| Model thinking tokens slow inference | Model generates `reasoning_content` by default | Injected `enable_thinking: false` via extra_body |
