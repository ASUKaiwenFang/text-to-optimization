#!/usr/bin/env julia
#
# Build a custom sysimage with pre-compiled packages for fast startup.
# PackageCompiler is installed into the global environment (not the project).
#
# Usage:
#   julia create_sysimage.jl [--output <path>]
#
# Default output:
#   sysimage/optllm_modeling.dll  (Windows)
#   sysimage/optllm_modeling.so   (Linux)
#   sysimage/optllm_modeling.dylib (macOS)

println(stderr, "Preparing to build sysimage...")

# Install PackageCompiler into global environment if missing
import Pkg
let global_env = first(Base.DEPOT_PATH)
    global_project = joinpath(global_env, "environments", "v$(VERSION.major).$(VERSION.minor)")
    Pkg.activate(global_project)
    if !any(p -> p.second.name == "PackageCompiler", Pkg.dependencies())
        println(stderr, "Installing PackageCompiler into global environment...")
        Pkg.add("PackageCompiler")
    end
end

using PackageCompiler

# Activate project environment
project_dir = normpath(joinpath(@__DIR__, ".."))
Pkg.activate(project_dir)

if !@isdefined(ModelingIRSolver)
    include(joinpath(project_dir, "src", "ModelingIRSolver.jl"))
end
using .ModelingIRSolver

# Parse args
output_path = nothing
i = 1
while i <= length(ARGS)
    if ARGS[i] == "--output" && i < length(ARGS)
        output_path = ARGS[i + 1]
        i += 2
    else
        i += 1
    end
end

# Default output path based on platform
if isnothing(output_path)
    if Sys.iswindows()
        output_path = joinpath("sysimage", "optllm_modeling.dll")
    elseif Sys.isapple()
        output_path = joinpath("sysimage", "optllm_modeling.dylib")
    else
        output_path = joinpath("sysimage", "optllm_modeling.so")
    end
end

output_path = resolve_safe_output_path(output_path, project_dir)
mkpath(dirname(output_path))

example_ir = joinpath(project_dir, "assets", "examples", "lp-production.json")

println(stderr, "Building sysimage at: $output_path")
println(stderr, "This may take several minutes...")

mktemp() do workload_file, io
    try
        write(io, """
        using JSON3
        using JSONSchema
        using JuMP
        using HiGHS
        import MathOptInterface as MOI

        # Warm up JSON parsing
        ir_text = read($(repr(example_ir)), String)
        ir = JSON3.read(ir_text)

        # Warm up JSONSchema
        schema_file = joinpath($(repr(project_dir)), "assets", "ir-schema.json")
        schema = JSONSchema.Schema(read(schema_file, String))
        JSONSchema.validate(schema, ir)

        # Warm up JuMP + HiGHS
        model = Model(HiGHS.Optimizer)
        set_silent(model)
        @variable(model, x >= 0)
        @variable(model, y >= 0)
        @objective(model, Max, 5x + 4y)
        @constraint(model, 6x + 4y <= 24)
        @constraint(model, x + 2y <= 6)
        optimize!(model)
        termination_status(model)
        objective_value(model)
        value(x)
        value(y)
        """)
        flush(io)
        close(io)

        create_sysimage(
            [:JSON3, :JSONSchema, :JuMP, :HiGHS, :MathOptInterface];
            sysimage_path=output_path,
            project=project_dir,
            precompile_execution_file=workload_file
        )
    finally
        if isopen(io)
            close(io)
        end
        if isfile(workload_file)
            rm(workload_file; force=true)
        end
    end
end

println(stderr, "Sysimage created: $output_path")
println(stderr, "Usage: julia --sysimage=$(output_path) .agents/skills/text-to-optimization/scripts/run_pipeline.jl ...")
println("OK")
