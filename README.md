# text-to-optimization

Agent skill that converts natural-language optimization problems into mathematical formulations (Markdown), and solver-ready Julia/JuMP code.

Built on the open [Agent Skills specification](https://agentskills.io/specification), this skill works with any compatible coding agent.

## Features

- **End-to-end pipeline** — natural language → IR → Markdown formulation + Julia/JuMP code → solve (HiGHS) → results
- **Structured IR** — JSON-based intermediate representation with full schema validation
- **Deterministic output** — reproducible JuMP code and Markdown formulation for every run
- **Parametric modeling** — all numeric data extracted as named parameters for easy modification
- **Linear & quadratic support** — linear constraints with up to quadratic objectives

## Why This Skill?

Asking an LLM to "write a JuMP model" directly often produces **non-deterministic, unreproducible** results — variable names change between runs, constraints may be silently dropped, and there is no guarantee the generated code even matches the mathematical formulation.

This skill solves that by enforcing a **structured, schema-validated pipeline**:

| | Direct LLM prompting | With this skill |
|---|---|---|
| **Reproducibility** | Different code each run | Deterministic output from the same IR |
| **Correctness** | No validation; silent errors | IR schema validation before code generation |
| **Formulation ↔ Code consistency** | Markdown and code may diverge | Both generated from the same IR, guaranteed consistent |
| **Parametric modeling** | Hard-coded numbers scattered in code | All data extracted as named parameters |
| **Naming conventions** | Inconsistent, verbose variable names | Standard mathematical notation (`x`, `y`, `c`, `b`) |

## Installation

### Manually

#### Claude Code

Clone or copy this repo into `/.claude/skills/text-to-optimization` at the root of your project. Claude Code will automatically discover it on the next session. For details, see the [Claude Skills documentation](https://platform.claude.com/docs/en/agents-and-tools/agent-skills/overview).

#### Codex CLI

Place this directory under your Codex skills path (typically `~/.codex/skills/text-to-optimization`). Any agent that implements the [Agent Skills spec](https://agentskills.io/specification) can pick it up the same way.

## Usage

Give the agent a natural-language optimization problem:

> "Maximize weekly profit given limited labor and machine hours."

The skill will:

1. Parse the problem into a structured IR (JSON)
2. Validate the IR against `assets/ir-schema.json`
3. Export a Markdown formulation and a Julia/JuMP model
4. Solve using HiGHS and append results to the Markdown

### Output files

| File | Description |
|------|-------------|
| `workspace/<name>.md` | Model formulation + solver results |
| `workspace/<name>.jl` | Deterministic JuMP + HiGHS code |


## Quick Start

After installing the skill, simply describe your optimization problem to the agent:

> A factory produces two products A and B. Product A yields $50 profit and requires 2 hours of labor and 1 hour of machine time. Product B yields $40 profit and requires 1 hour of labor and 3 hours of machine time. The factory has 100 labor hours and 90 machine hours available per week. How many of each product should be produced to maximize profit?

The agent will automatically handle modeling, solving, and output the results to the `workspace/` directory.

## Future Work

This skill currently handles **single-pass, well-defined** optimization problems. For more complex, real-world scenarios — such as iterative reformulation, decomposition strategies, or multi-stage modeling — a single skill is not enough.

I am actively developing an **agent-based system** built on top of this skill, with two tracks:

- 🎓 **Academic track** — designed for researchers and students to explore formulations, compare models, and generate reproducible benchmarks. Plans to extend beyond LP/MILP to support QP, conic, nonlinear, stochastic, and constraint programming, leveraging Julia's rich optimization ecosystem.
- 🏭 **Industry track** — designed for practitioners to handle large-scale, production-grade optimization workflows with data integration, scenario analysis, sensitivity analysis, infeasibility diagnostics, and automated reporting

## License

[MIT](LICENSE)
