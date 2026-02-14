# Sets Reference (IR `sets`)

This document describes the canonical set specification used by the skill.

## Schema (`definitions.SetDef`)

Source: `assets/ir-schema.json`

`sets` is an object whose keys are set names. Each value is:

| Field | Type | Required | Notes |
|---|---|---|---|
| `elements` | array[`string`\|`integer`] | yes | Must be unique (`uniqueItems: true`) |
| `description` | string | no | Human-readable meaning |

`additionalProperties: false` applies inside each set definition.

## Validation Semantics

Implemented in `scripts/validate_ir.jl` and shared helpers:

- Set names are used by variable/parameter indices and quantified sums.
- Duplicate set elements are rejected (`DUPLICATE_SET_ELEMENT`).
- Variable/parameter index declarations referencing unknown sets are rejected (`UNDEFINED_SET`).
- Quantified `sum` index specs referencing unknown sets are rejected (`UNDEFINED_SET`).

## Runtime Semantics

Implemented in `scripts/solve_jump.jl`:

- Indexed variables and quantified constraints are expanded over the Cartesian product of referenced set elements.
- Missing set names at runtime cause an error.

## Practical Guidance

- Prefer concise mathematical set names (`I`, `J`, `P`, `K`, `S_1`).
- Keep element domains consistent within a set (all labels or all integer IDs when possible).
- Use integer set elements only when integer indexing is intentional.

## Examples

```json
{
  "sets": {
    "P": {
      "elements": ["A", "B", "C"],
      "description": "Product types"
    },
    "T": {
      "elements": [1, 2, 3],
      "description": "Time periods"
    }
  }
}
```
