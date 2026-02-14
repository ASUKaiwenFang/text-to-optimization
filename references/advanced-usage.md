# Advanced Usage

## Sysimage for Faster Startup

Build once after bootstrap to reduce Julia startup from ~10–15s to ~1–2s:

```bash
SKILL_ROOT=.agents/skills/text-to-optimization
julia "$SKILL_ROOT/scripts/bootstrap.jl" --sysimage
```

Then use it for all subsequent runs:

```bash
julia --sysimage="$SKILL_ROOT/sysimage/optllm_modeling.dylib" \
  "$SKILL_ROOT/scripts/run_pipeline.jl" \
  --md-output workspace/<name>.md \
  --jl-output workspace/<name>.jl <<'EOF'
<IR_JSON>
EOF
```

Replace `.dylib` with `.so` on Linux or `.dll` on Windows.

## Step-by-Step Execution

The individual scripts can be run separately instead of `run_pipeline.jl` if needed:

```bash
SKILL_ROOT=.agents/skills/text-to-optimization
```

### 1. Validate IR

Stop on failure; fix and re-run if invalid:

```bash
julia "$SKILL_ROOT/scripts/validate_ir.jl" <<'EOF'
<IR_JSON>
EOF
```

### 2. Export IR → Markdown + Julia

```bash
julia "$SKILL_ROOT/scripts/export_md_julia.jl" \
  --md-output workspace/<name>.md \
  --jl-output workspace/<name>.jl <<'EOF'
<IR_JSON>
EOF
```

### 3. Solve and Append Results

Piped execution:

```bash
julia "$SKILL_ROOT/scripts/solve_jump.jl" <<'EOF' | \
  julia "$SKILL_ROOT/scripts/append_results_md.jl" --md workspace/<name>.md
<IR_JSON>
EOF
```
