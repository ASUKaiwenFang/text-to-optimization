# Constraints Reference (IR `constraints`)

This document is the canonical constraint spec for this skill. It matches current implementation exactly.

Lifecycle covered here:
1. Constraint declaration in IR (`constraints`)
2. Semantic checks in `scripts/validate_ir.jl`
3. Constraint compilation in `scripts/solve_jump.jl` and `scripts/export_md_julia.jl`
4. Solver output serialization (`constraint_info`, optional duals/conflict diagnostics)

## Schema (`constraints` and `definitions.ConstraintDef`)

Source: `assets/ir-schema.json`

- Root `constraints` field:
  - type: array
  - items: `ConstraintDef`
  - default: `[]`

- `ConstraintDef`:

| Field | Type | Required | Notes |
|---|---|---|---|
| `name` | string | yes | Must be unique across all constraints (semantic validation) |
| `expr_ast` | ExprAST | yes | Must be a comparison node for constraints |
| `meaning` | string | no | Human-readable explanation |

`additionalProperties: false` applies.

## Constraint `expr_ast` Contract

At schema level, `expr_ast` is `ExprAST`. At semantic-validation level for constraints, it supports two equivalent forms:

1) Direct comparison:

```json
{"op": "<=|>=|==", "lhs": <ExprAST>, "rhs": <ExprAST>}
```

2) Quantified family (compact indexed constraints):

```json
{
  "op": "sum",
  "index": {"sym":"j","set":"J"} | [{"sym":"i","set":"I"}, ...],
  "body": {"op":"<=|>=|==", "lhs": <ExprAST>, "rhs": <ExprAST>}
}
```

Important: in form (2), outer `sum` means "for all indexed elements" (constraint family), not arithmetic addition.

Supported expression building blocks in `lhs`/`rhs`:

- constant: `{"const": 1.2}`
- variable reference: `{"var": "x", "index": [...]}`
- parameter reference: `{"param": "p", "index": [...]}`
- unary negation: `{"op": "-", "arg": ...}`
- n-ary `+` / `-`: `{"op": "+|-", "args": [ ... ]}`
- binary `*` / `/`: `{"op": "*|/", "args": [a, b]}`
- summation: `{"op": "sum", "index": {"sym":"i","set":"I"}|[...], "body": ...}`

## Validation Semantics (Implemented)

Current validator behavior (`scripts/validate_ir.jl`):

- Constraint objects must exist and include `expr_ast`.
- Constraint names must be unique (`DUPLICATE_NAME` on duplicate names).
- Constraint `expr_ast` must be either:
  - a comparison (`<=`, `>=`, `==`), or
  - a quantified `sum` whose terminal `body` is a comparison.
- Each side of each constraint must be linear (degree `<= 1`).
- `/` denominator must be constant (no variable/parameter-dependent denominator).
- Static divide-by-zero in denominator is rejected.
- Referenced vars/params must exist and use correct index rank.
- Referenced index values must be in the declared sets (or be bound sum symbols).
- Quantified index specs must reference defined sets and cannot reuse index symbols.
- Minimal unit check:
  - if both sides infer non-empty units and differ, emit `UNIT_MISMATCH`.

Not currently enforced by validator:

- Name regex/format beyond "string"
- Duplicate algebraic constraints with different names

## Runtime Semantics

In `scripts/solve_jump.jl`:

- Direct constraints compile to JuMP via:
  - `@constraint(model, lhs <= rhs)`
  - `@constraint(model, lhs >= rhs)`
  - `@constraint(model, lhs == rhs)`
- Quantified constraints are expanded over index sets into scalar JuMP constraints with concrete names (for example `demand[1]`, `demand[2]`, ...).
- Runtime safety net rejects quadratic constraint expressions.
- Unsupported comparison operator triggers runtime error.

In `scripts/export_md_julia.jl`:

- Quantified constraints are rendered compactly using `\\forall` in Markdown and indexed `@constraint(..., [j in J], ...)` in exported Julia.
- Indexed constraint families must be represented explicitly via the quantified `sum` wrapper in IR; the exporter does not attempt to infer a family from expanded scalar constraints.

## Output Semantics

When solver status is `OPTIMAL`, result JSON includes `constraint_info` by constraint name:

```json
{
  "constraint_name": {
    "value": <lhs_value>,
    "rhs": <rhs_value>,
    "slack": <computed_slack>,
    "is_binding": <abs(slack) < binding_tolerance>
  }
}
```

Slack definition:

- `lhs <= rhs`: `slack = rhs - lhs`
- `lhs >= rhs`: `slack = lhs - rhs`
- `lhs == rhs`: `slack = abs(lhs - rhs)`

Possible additional constraint-related outputs:

- `constraint_duals`: if duals are available for this solve status
- `diagnostics.conflicting_constraints`: on infeasibility, if MOI conflict refinement is supported

## Common Patterns

| Pattern | Example | Linear IR form |
|---|---|---|
| Upper bound | "at most 12 boat trips" | `{"op":"<=","lhs":{"var":"x","index":["boat"]},"rhs":{"const":12}}` |
| Lower bound | "at least 300 ducks" | `{"op":">=","lhs":{"op":"sum",...},"rhs":{"const":300}}` |
| Balance equality | "supply equals demand" | `{"op":"==","lhs":...,"rhs":...}` |
| Indexed family (compact) | "for each customer j, demand is met" | `{"op":"sum","index":{"sym":"j","set":"J"},"body":{"op":"==","lhs":...,"rhs":...}}` |
| Share/proportion | ">= 60% by canoe" | Linearize first, then encode (see below) |

## Linearizing Proportions

Example statement: "at least 60% of trips should be by canoe"

1. Raw form: `x_2 / (x_1 + x_2) >= 0.6`
2. Multiply: `x_2 >= 0.6 * x_1 + 0.6 * x_2`
3. Rearrange: `x_2 >= 1.5 * x_1`
4. IR:

```json
{
  "op": ">=",
  "lhs": {"var": "x_2"},
  "rhs": {"op": "*", "args": [{"const": 1.5}, {"var": "x_1"}]}
}
```

## Practical Guidance

- Encode each constraint as either:
  - a comparison node (`<=`, `>=`, `==`), or
  - a quantified `sum` whose body is a comparison.
- Keep both sides linear (no variable-variable products in constraints).
- Avoid variable/parameter-dependent denominators in `/`.
- Use set-indexed sums to keep structure concise and correct.
- Provide clear `name` values because outputs and diagnostics are keyed by constraint name. Keep `name` as a base label with no indices (avoid `[...]`); for families, use the quantified `sum` wrapper and let runtime outputs expand names as `name[<index>]`.
- Use meaningful short English labels for constraint names (e.g. `demand`, `capacity`, `budget`, `ratio`). Avoid generic sequential names like `con_1`. Provide a readable explanation in `meaning`.
