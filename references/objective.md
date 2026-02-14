# Objective Reference (IR `objective` + root `sense`)

This document describes how objective definitions are validated and compiled.

## Schema

Source: `assets/ir-schema.json`

- Root `sense` is required and must be `"min"` or `"max"`.
- `objective` is required and has:

| Field | Type | Required | Notes |
|---|---|---|---|
| `expr_ast` | `ExprAST` | yes | Numeric expression tree |
| `meaning` | string | no | Human-readable explanation |

`additionalProperties: false` applies.

## Validation Semantics

Implemented in `scripts/validate_ir.jl`:

- `objective.expr_ast` is required (`MISSING_FIELD`).
- Objective must be numeric; comparison nodes (`<=`, `>=`, `==`) are rejected.
- Objective polynomial degree must be `<= 2` (`NONLINEAR_EXPR` if exceeded).

## Runtime Semantics

Implemented in `scripts/solve_jump.jl`:

- `sense = "min"` maps to `@objective(model, Min, ...)`.
- `sense = "max"` maps to `@objective(model, Max, ...)`.

The exporter in `scripts/export_md_julia.jl` renders both Markdown and deterministic JuMP code from the same objective AST.

## Practical Guidance

- LP/MIP: objective should be linear.
- QP: quadratic objective terms are allowed.
- Keep objective coefficients parametric when they are problem inputs.

## Examples

```json
{
  "sense": "max",
  "objective": {
    "expr_ast": {
      "op": "sum",
      "index": {"sym": "i", "set": "P"},
      "body": {
        "op": "*",
        "args": [
          {"param": "c", "index": ["i"]},
          {"var": "x", "index": ["i"]}
        ]
      }
    },
    "meaning": "Maximize total profit"
  }
}
```
