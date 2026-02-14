# Solver Hints

## Schema

Supported fields under `solver_hints`:

| Field | Type | Range | Notes |
|-------|------|-------|-------|
| `preferred` | string | `"highs"` | Must be `"highs"` |
| `time_limit_sec` | integer | [1, 3600] | |
| `mip_gap` | float | [0, 1] | Mapped to HiGHS `mip_rel_gap`; meaningful for MIP only |
| `binding_tolerance` | float | (0, 1] | Used for `constraint_info.is_binding` classification |

## Validation Semantics

- `preferred` must be `"highs"`.
- `time_limit_sec` must be in `[1, 3600]`.
- `mip_gap` must be in `[0, 1]`.
- `binding_tolerance` must be in `(0, 1]`.

## Runtime Semantics

- `mip_gap` maps to HiGHS `mip_rel_gap`; meaningful for MIP only.
- `binding_tolerance` is used for `constraint_info.is_binding` classification.

## Practical Guidance

- `mip_gap` is meaningful for MIP models; LP/QP runs may ignore it.
- On time limit, solver termination may be non-OPTIMAL; check `termination_status` and diagnostics.
