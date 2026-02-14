#!/usr/bin/env julia
#
# Unified pipeline: validate → export → solve → append results
# Runs in a single Julia process to avoid repeated package-load overhead.
#
# Usage:
#   julia run_pipeline.jl --md-output <path> --jl-output <path> [--skip-validate] < ir.json
#
# `--skip-validate` is allowed only when OPTLLM_TRUSTED_IR=1 is set.
#
# Exit codes: 0 = success, 1 = solve failure, 2 = validation failure

using Pkg
Pkg.activate(joinpath(@__DIR__, ".."))

using JSON3
using JSONSchema
using JuMP
using HiGHS
import MathOptInterface as MOI

# Load shared module once
include(joinpath(@__DIR__, "..", "src", "ModelingIRSolver.jl"))
using .ModelingIRSolver

# Include the four scripts; guards prevent their main() from running and
# prevent re-including the shared module.
include(joinpath(@__DIR__, "validate_ir.jl"))
include(joinpath(@__DIR__, "export_md_julia.jl"))
include(joinpath(@__DIR__, "solve_jump.jl"))
include(joinpath(@__DIR__, "append_results_md.jl"))

function pipeline_parse_args()
    md_output = joinpath("workspace", "model.md")
    jl_output = joinpath("workspace", "model.jl")
    skip_validate = false

    i = 1
    while i <= length(ARGS)
        if ARGS[i] == "--md-output" && i < length(ARGS)
            md_output = ARGS[i + 1]
            i += 2
        elseif ARGS[i] == "--jl-output" && i < length(ARGS)
            jl_output = ARGS[i + 1]
            i += 2
        elseif ARGS[i] == "--skip-validate"
            skip_validate = true
            i += 1
        else
            i += 1
        end
    end

    return md_output, jl_output, skip_validate
end

function pipeline_main()
    md_output, jl_output, skip_validate = pipeline_parse_args()

    base_dir = abspath(pwd())
    md_output = resolve_safe_output_path(md_output, base_dir)
    jl_output = resolve_safe_output_path(jl_output, base_dir)

    if skip_validate && get(ENV, "OPTLLM_TRUSTED_IR", "0") != "1"
        println(stderr, "Refusing --skip-validate without OPTLLM_TRUSTED_IR=1")
        exit(2)
    end

    # 1. Read IR from stdin (once)
    ir = read_ir_from_stdin()

    # 2. Validate (unless --skip-validate)
    if !skip_validate
        errors = Vector{Any}()
        try
            sp = schema_path()
            schema = JSONSchema.Schema(read(sp, String))
            vr = JSONSchema.validate(schema, ir)
            if !isnothing(vr)
                push!(errors, err("SCHEMA_INVALID", "", "Schema validation failed: $(vr)"))
            end
            append!(errors, validate_semantics(ir))
        catch e
            push!(errors, err("VALIDATION_ERROR", "", "Validation failed: $(sprint(showerror, e))"))
        end

        if !isempty(errors)
            println(stderr, "INVALID")
            for e in errors
                code = get(e, "code", "VALIDATION_ERROR")
                path = get(e, "path", "")
                msg = get(e, "message", "")
                println(stderr, "- ", code, " ", path, ": ", msg)
            end
            exit(2)
        end
        println(stderr, "Validation: OK")
    else
        println(stderr, "Validation: skipped")
    end

    # 3. Export → .md + .jl
    sets = collect_sets(ir)
    set_map, param_map = build_name_maps(ir)

    md = render_markdown(ir, set_map, param_map)
    jl = render_julia(ir, sets, set_map, param_map)

    mkpath(dirname(md_output))
    mkpath(dirname(jl_output))
    write(md_output, md)
    write(jl_output, jl)
    println(stderr, "Export: OK → $(md_output), $(jl_output)")

    # 4. Solve
    result = solve_ir(ir)

    result_json = JSON3.write(result)
    ok = get(result, "ok", false)
    println(stderr, "Solve: ", ok ? "OK" : "FAILED", " (", get(result, "termination_status", "error"), ")")

    # 5. Append results to markdown
    block = build_results_block(result_json)
    md_content = read(md_output, String)
    out = replace_or_append_results(md_content, block)
    write(md_output, out)
    println(stderr, "Results appended to $(md_output)")

    # Also print result JSON to stdout (same as solve_jump.jl)
    println(result_json)

    exit(ok ? 0 : 1)
end

if abspath(PROGRAM_FILE) == @__FILE__
    pipeline_main()
end
