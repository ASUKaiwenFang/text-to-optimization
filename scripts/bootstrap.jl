#!/usr/bin/env julia
println(stderr, "Starting bootstrap...")

using Pkg
Pkg.activate(joinpath(@__DIR__, ".."))

println(stderr, "Installing dependencies...")
Pkg.instantiate()

println(stderr, "Precompiling packages (this may take 1-2 minutes on first run)...")
using JSON3
using JuMP
using HiGHS

println(stderr, "Warming up solver...")
model = Model(HiGHS.Optimizer)
set_silent(model)
@variable(model, x >= 0)
@objective(model, Min, x)
optimize!(model)

println(stderr, "Bootstrap complete!")

# Optional: build sysimage for near-instant startup
if "--sysimage" in ARGS
    println(stderr, "Building sysimage (this may take several minutes)...")
    include(joinpath(@__DIR__, "create_sysimage.jl"))
else
    println("OK")
end
