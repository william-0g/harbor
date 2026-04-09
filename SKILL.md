# Skill: Run SWE-Bench Verified Evaluation with Harbor + OpenHands

## Overview

Evaluate a model on SWE-Bench Verified (500 software bug-fixing tasks) using the OpenHands agent via the Harbor framework, running in a Docker-in-Docker (dstack) environment.

## Prerequisites

- Docker available (Docker-in-Docker is supported)
- Python 3.12+
- `uv` installed (`curl -LsSf https://astral.sh/uv/install.sh | sh`)
- Model served at an OpenAI-compatible endpoint

## Step-by-Step

### 1. Clone and Install Harbor

```bash
cd /workspace/harbo  # or your working directory
git clone https://github.com/harbor-framework/harbor.git
cd harbor
uv sync --all-extras --dev
```

### 2. Generate SWE-Bench Tasks

```bash
cd adapters/swebench
uv sync
uv run run_adapter.py --all --task-dir /mnt/harbor-datasets/swebench --overwrite
```

This generates 500 task directories under `/mnt/harbor-datasets/swebench/`. Use `/mnt` (not `/workspace`) because Docker volume mounts need a path accessible to the Docker host.

### 3. Patch Dockerfiles

Run the patching script to pre-install OpenHands with optimizations into each task's Dockerfile:

```bash
cd /workspace/harbo/harbor
./scripts/patch_swebench_dockerfiles.sh /mnt/harbor-datasets/swebench
```

This patches all 500 Dockerfiles to:
- Install tmux, git, build-essential (OpenHands dependencies)
- Pre-install OpenHands (Python 3.13 + openhands-ai)
- Increase LocalRuntime timeout (120s -> 600s)
- Disable Jupyter plugin (hangs under concurrency)
- Skip `chown -R /testbed` (extremely slow on overlay fs)
- Inject `enable_thinking=false` into LLM calls

### 4. Docker-in-Docker Path Mapping

If running in a DinD environment (e.g., dstack), set the path mapping so Docker can mount volumes correctly:

```bash
export HARBOR_DOCKER_HOST_PATH_MAP="/mnt:/dstack/persistent"
```

The format is `container_path:docker_host_path`. This rewrites volume mount paths from the container's view to the Docker host's view.

**How to find your mapping:** Create a file at `/mnt/test123` inside your container, then check if Docker can see it:
```bash
mkdir -p /mnt/test123
docker run --rm -v /dstack/persistent/test123:/test alpine ls /test
```

If not DinD, skip this step.

### 5. Apply Harbor Source Code Changes

Three files in Harbor need modification:

**a) `src/harbor/environments/docker/docker.py`** — Add `_rewrite_host_path()` function that uses `HARBOR_DOCKER_HOST_PATH_MAP` to translate container paths to Docker host paths for volume mounts.

**b) `src/harbor/environments/docker/docker-compose-base.yaml`** — Remove `cpus: ${CPUS}` from deploy resource limits (DinD environments may report incorrect CPU counts).

**c) `src/harbor/agents/installed/openhands.py`** — Add install skip: at the top of `install()`, check if `/opt/openhands-venv/bin/python -m openhands.core.main --version` succeeds, and return early if so.

These changes are available at: https://github.com/william-0g/harbor/tree/main

### 6. Run Evaluation

```bash
cd /workspace/harbo/harbor

HARBOR_DOCKER_HOST_PATH_MAP="/mnt:/dstack/persistent" uv run harbor run \
  -p /mnt/harbor-datasets/swebench \
  -o /mnt/harbor-jobs \
  -a openhands \
  -m "openai/<MODEL_NAME>" \
  --ak 'api_base=<YOUR_MODEL_ENDPOINT>/v1' \
  --ak 'model_info={"max_input_tokens":131072,"max_output_tokens":65536}' \
  --ae "LLM_API_KEY=dummy-key" \
  --ae "LLM_NUM_RETRIES=5" \
  --ae "LLM_DROP_PARAMS=true" \
  -n 4 \
  -r 1 \
  --retry-include NonZeroAgentExitCodeError \
  --retry-include RuntimeError \
  -y \
  --no-force-build \
  --delete
```

**Key flags:**
- `-n 4` — 4 parallel trials (adjust based on resources)
- `--no-force-build` — reuse cached Docker images (use `--force-build` on first run or after Dockerfile changes)
- `-r 1` — 1 retry on failure
- `--ak api_base=...` — model endpoint URL
- `--ae KEY=VALUE` — environment variables passed to the agent

### 7. Run on Subsets

**Hard subset (45 tasks):**
```python
from datasets import load_dataset
ds = load_dataset("jatinganhotra/SWE-bench_Verified-discriminative", split="hard")
ids = [row["instance_id"] for row in ds]
```

Then pass `-i <task_id>` for each:
```bash
uv run harbor run ... -i "sphinx-doc__sphinx-8548" -i "django__django-13344" -i ...
```

**Limit to N tasks:**
```bash
uv run harbor run ... -l 10  # only first 10 tasks
```

### 8. Monitor Progress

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
print(f'Progress: {f}/500 ({running} running) | Solved: {solved} | Not solved: {not_solved} | Exc: {exceptions}')
if solved + not_solved > 0: print(f'Resolve rate: {100*solved/(solved+not_solved):.1f}%')
"
```

## Troubleshooting

| Issue | Cause | Fix |
|-------|-------|-----|
| `mkdir /workspace: read-only file system` | DinD path mismatch | Set `HARBOR_DOCKER_HOST_PATH_MAP` |
| `TmuxCommandNotFound` / `ConnectError` | tmux not in container | Run `patch_swebench_dockerfiles.sh` |
| `ActionExecutor` init hangs (>2 min) | `chown -R /testbed` slow on overlay fs | Patch script skips chown |
| Agent loops with empty responses | All agent tools disabled by bad patch | Only patch `enable_jupyter`, not all `default=True` fields |
| Agent loops with `AWAITING_USER_INPUT` | Model returns text-based tool calls but native tool calling enabled | Model must support OpenAI native function calling, or set `--ak disable_tool_calls=true` |
| `could not find non-overlapping IPv4 address pool` | Docker network exhaustion | Run `docker network prune -f` |
| `Range of CPUs is from 0.01 to 1.00` | DinD CPU reporting mismatch | Remove `cpus` from docker-compose-base.yaml |
| Model generates thinking tokens (slow) | Model has native thinking enabled | Patch `llm.py` to inject `enable_thinking=false` (done by patch script) |

## Customization

**Disable thinking tokens:** Already done by the patch script. To re-enable, remove the `extra_body` patch from the Dockerfiles.

**Change concurrency:** Adjust `-n` flag. More parallel = more Docker I/O contention but higher throughput.

**Use different agent:** Replace `-a openhands` with `-a claude-code`, `-a aider`, `-a codex`, etc. The Dockerfile patches are OpenHands-specific — other agents don't need them.

**Use different model:** Change `-m "openai/<MODEL>"` and `--ak api_base=<URL>`. The `openai/` prefix tells LiteLLM to use OpenAI-compatible API format.
