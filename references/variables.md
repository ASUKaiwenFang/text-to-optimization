# Variables Reference (IR `variables`)

This document is the canonical variable spec for this skill. It matches current implementation exactly.

Lifecycle covered here:
1. Variable declaration in IR (`variables`)
2. Semantic checks in `scripts/validate_ir.jl`
3. JuMP variable construction in `scripts/solve_jump.jl` and `scripts/export_md_julia.jl`
4. Solver output serialization

## Schema (`definitions.VarDef`)

Source: `assets/ir-schema.json`

`variables` is a non-empty array. Each item is:

| Field | Type | Required | Default | Notes |
|---|---|---|---|---|
| `name` | string | yes | - | Must match `^[A-Za-z][A-Za-z0-9_]*$` |
| `index` | array[string] | no | `[]` | Ordered list of set names (rank = length) |
| `domain` | enum | no | `Reals` | One of: `Reals`, `Nonnegative`, `Nonpositive`, `ZeroOne`, `Integer` |
| `vartype` | enum | yes (skill policy) | none | One of: `Continuous`, `Integer`, `Binary` |
| `lower` | number | no | unset | Explicit lower bound |
| `upper` | number | no | unset | Explicit upper bound |
| `description` | string | no | unset | Human-readable description |

`additionalProperties: false` applies. Fields outside this list are not supported.

Note: schema-level defaults exist for compatibility, but this skill requires explicit `vartype` on every variable and treats omission as validation error.

## Validation Semantics

Current validator behavior (`scripts/validate_ir.jl`):

- Variable names must be unique.
- Every variable must declare `vartype` explicitly.
- Variable `index` entries must reference defined sets.
- Every variable reference in expressions must use a defined variable name.
- Variable reference arity must match declared rank:
  - declared rank = length of variable `index`
  - reference rank = length of expression node `{"var": "...", "index": [...]}`
- Referenced indices must be valid:
  - bound sum symbols are accepted
  - literal indices must be members of the corresponding set

Not currently enforced by validator (runtime/solver may still fail or become infeasible):

- `lower <= upper`
- consistency between `domain` and `vartype`
- consistency between explicit bounds and binary/integer intent

## Indexing Model

- Scalar variable: omit `index` or use `[]`.
- Indexed variable: `index` lists set names in dimension order.
- Multiple sets produce Cartesian-product indexing.

Example declaration:

```json
{
  "name": "x",
  "index": ["P", "F"],
  "domain": "Nonnegative",
  "vartype": "Continuous"
}
```

Example expression references:

```json
{"var": "x", "index": ["i", "j"]}
```

`"i"` and `"j"` can be bound by `sum` index specs, or replaced with literal set elements.

## Runtime Semantics

The runtime resolves each variable with this precedence:

1. Start defaults: `lb=-Inf`, `ub=Inf`, `integer=false`, `binary=false`
2. Apply `domain`
3. Apply explicit `vartype` (required by validator/policy)
4. Apply explicit `lower`/`upper` (final override)

Domain effect:

| `domain` | Effect |
|---|---|
| `Reals` | no change |
| `Nonnegative` | `lb = 0.0` |
| `Nonpositive` | `ub = 0.0` |
| `ZeroOne` | `lb = 0.0`, `ub = 1.0`, `binary = true` |
| `Integer` | `integer = true` |

Vartype effect:

| `vartype` | Effect |
|---|---|
| `Continuous` | no change |
| `Integer` | `integer = true` |
| `Binary` | `binary = true`, `integer = false`, `lb = 0.0`, `ub = 1.0` |

Final explicit bounds:

- If `lower` exists, it replaces computed `lb`.
- If `upper` exists, it replaces computed `ub`.

## Output Semantics

Solver output variable keys (`scripts/solve_jump.jl`):

- Scalar: `"x": 12.0`
- Indexed rank-1: `"x[A]": 5.0`
- Indexed rank-2+: `"x[A,1]": 3.0`

This key format is also what gets appended into the generated Markdown results.

## Examples

Continuous nonnegative scalar:

```json
{"name": "f", "domain": "Nonnegative", "vartype": "Continuous", "description": "Total flow"}
```

Integer nonnegative indexed:

```json
{"name": "n", "index": ["R"], "domain": "Nonnegative", "vartype": "Integer", "description": "Number of trips on each route"}
```

Binary decision:

```json
{"name": "y", "index": ["F"], "vartype": "Binary", "description": "Whether to open each facility"}
```

## Practical Guidance

- Use `vartype: "Integer"` for countable decisions (trips, units, workers).
- Use `vartype: "Binary"` for yes/no decisions.
- Always set `vartype` explicitly for every variable; do not rely on defaults.
- Use `domain: "Nonnegative"` for quantities that cannot be negative.
- Prefer `sets` + `index` for repeated structure; keep one-off values in parameters/constants.
