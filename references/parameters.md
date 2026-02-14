# Parameters Reference (IR `parameters`)

This document describes parameter schema and runtime interpretation.

## Schema (`definitions.ParamDef`)

Source: `assets/ir-schema.json`

`parameters` is an object keyed by parameter name. Each value is:

| Field | Type | Required | Default | Notes |
|---|---|---|---|---|
| `index` | array[string] | no | `[]` | Ordered set names (parameter rank) |
| `values` | number \| object \| array | yes | - | Scalar or indexed container |
| `unit` | string | no | unset | Optional dimension label |
| `description` | string | no | unset | Human-readable meaning |

`additionalProperties: false` applies.

## Indexed Value Encoding

- Scalar parameter (`index: []` or omitted): `values` must be numeric.
- Indexed parameter (`index` non-empty):
  - `values` can be nested objects, arrays, or mixed containers.
  - Object keys represent index elements.
  - For sets with integer elements, object keys are parsed to integers in export code (`scripts/export_md_julia.jl`).

## Validation Semantics

Implemented in `scripts/validate_ir.jl`:

- `index` set names must exist (`UNDEFINED_SET`).
- Every parameter reference in expressions must exist (`UNDEFINED_PARAM`).
- Reference index arity must match declared rank (`DIMENSION_MISMATCH`).
- Literal referenced indices must belong to corresponding sets (`INDEX_OUT_OF_SET`).

## Runtime Semantics

Implemented in `scripts/solve_jump.jl` + `src/ModelingIRSolver.jl`:

- Parameter access is recursive through nested containers.
- Missing key/index triggers a runtime error.
- Array containers require integer index values.

## Practical Guidance

- Use symbolic names (`c`, `a`, `b`, `d`) and clear descriptions.
- Put problem-input numbers in parameters rather than inlined constants.
- Use `unit` only when it improves clarity.

## Examples

Scalar:

```json
"T": {
  "values": 100,
  "description": "Machine-hour capacity"
}
```

Indexed:

```json
"c": {
  "index": ["P"],
  "values": {"A": 40, "B": 30},
  "description": "Profit per product"
}
```
