# ExprAST Reference

This document summarizes the expression AST used across objective and constraints.

## Schema

Defined in `assets/ir-schema.json` (`definitions.ExprAST`):

- Constant: `{"const": <number>}`
- Variable reference: `{"var": "x", "index": [...]}`
- Parameter reference: `{"param": "c", "index": [...]}`
- Unary negation: `{"op": "-", "arg": <ExprAST>}`
- N-ary arithmetic: `{"op": "+"|"-"|"*"|"/", "args": [<ExprAST>, ...]}`
- Summation: `{"op": "sum", "index": <IndexSpec|IndexSpec[]>, "body": <ExprAST>}`
- Comparison: `{"op": "<="|">="|"==", "lhs": <ExprAST>, "rhs": <ExprAST>}`

`IndexSpec` is `{"sym": "i", "set": "I"}`.

## Validation Semantics

Implemented in `scripts/validate_ir.jl`:

- Objective:
  - must be numeric (no comparison node)
  - degree must be `<= 2`
- Constraints:
  - must be comparison nodes, or quantified `sum` wrappers whose terminal `body` is a comparison
  - both sides of comparisons must be linear (degree `<= 1`)
- Division:
  - denominator must be constant (no variable-dependent denominator)
  - static divide-by-zero is rejected
- References:
  - var/param names must exist
  - reference arity must match declarations
  - literal indices must belong to declared sets

## Runtime Semantics

To represent "for each j in J", use a quantified `sum` wrapper around a comparison:

```json
{
  "op": "sum",
  "index": {"sym": "j", "set": "J"},
  "body": {
    "op": "==",
    "lhs": {"var": "x", "index": ["j"]},
    "rhs": {"param": "d", "index": ["j"]}
  }
}
```

In this pattern, outer `sum` acts as a quantified family wrapper.

## Practical Guidance

- Keep problem-input numbers in `parameters`.
- Use `const` for algebraic literals and derived coefficients.
- Prefer compact indexed forms over manually expanded per-index constraints.
