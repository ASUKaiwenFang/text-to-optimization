#!/usr/bin/env julia
using Pkg
if abspath(PROGRAM_FILE) == @__FILE__
    Pkg.activate(joinpath(@__DIR__, ".."))
end

using JSON3
using JuMP
using HiGHS
import MathOptInterface as MOI

# Import shared functions from module
if !@isdefined(ModelingIRSolver)
    include(joinpath(@__DIR__, "..", "src", "ModelingIRSolver.jl"))
end
using .ModelingIRSolver

function collect_params(ir)
    params = Dict{String, Any}()
    p = get_obj(ir, :parameters, Dict())
    if p isa JSON3.Object
        for k in keys(p)
            params[String(k)] = p[k]
        end
    end
    return params
end

function param_value(params::Dict{String, Any}, name::String, idx::Vector{Any})
    pdef = get(params, name, nothing)
    if isnothing(pdef)
        error("Undefined parameter: $name")
    end
    vals = get_obj(pdef, :values, nothing)
    return param_value_nd(vals, idx)
end

function tuple_key(idx::Vector{Any})
    return Tuple(idx)
end

function var_ref(vars::Dict{String, Any}, name::String, idx::Vector{Any})
    v = get(vars, name, nothing)
    if isnothing(v)
        error("Undefined variable: $name")
    end
    if isempty(idx)
        return v
    end
    if !(v isa Dict)
        error("Variable '$name' is scalar but indexed reference requested")
    end
    key = tuple_key(idx)
    if !haskey(v, key)
        error("Variable '$name' missing index '$key'")
    end
    return v[key]
end

function sum_over_specs_generic(specs::Vector{Any}, spec_i::Int, env::Dict{String, Any}, sets, body_eval::Function)
    if spec_i > length(specs)
        return body_eval(env)
    end

    spec = specs[spec_i]
    sym = String(spec[:sym])
    setname = String(spec[:set])
    elems = get(sets, setname, nothing)
    if isnothing(elems)
        error("Undefined set: $setname")
    end

    acc = nothing
    for el in elems
        env2 = copy(env)
        env2[sym] = el
        term = sum_over_specs_generic(specs, spec_i + 1, env2, sets, body_eval)
        if isnothing(acc)
            acc = term
        else
            acc += term
        end
    end
    return isnothing(acc) ? 0.0 : acc
end

function compile_expr(model::Model, expr, env::Dict{String, Any}, sets, params, vars)
    return transform_expr(
        expr,
        env;
        on_const=(value, _node, _env) -> value,
        on_param=(pname, idx, _node, _env) -> param_value(params, pname, idx),
        on_var=(vname, idx, _node, _env) -> var_ref(vars, vname, idx),
        on_unary=(arg_value, _node, _env) -> -arg_value,
        on_binary=function(op, vals, _node, _env)
            if op == "+"
                acc = 0.0
                for v in vals
                    acc += v
                end
                return acc
            elseif op == "-"
                if isempty(vals)
                    error("'-' expects at least 1 arg")
                end
                acc = vals[1]
                for j in 2:length(vals)
                    acc -= vals[j]
                end
                return acc
            elseif op == "*"
                if length(vals) != 2
                    error("'*' expects exactly 2 args")
                end
                return vals[1] * vals[2]
            elseif op == "/"
                if length(vals) != 2
                    error("'/' expects exactly 2 args")
                end
                return vals[1] / vals[2]
            end
            error("Unsupported operator: $op")
        end,
        on_sum=function(specs, body, cur_env, recurse, _node)
            return sum_over_specs_generic(specs, 1, cur_env, sets, env2 -> recurse(body, env2))
        end,
        on_compare=(_op, _lhs, _rhs, _node, _env) -> error("Comparison node is not supported in numeric objective/term compilation")
    )
end

function build_variables!(model::Model, ir, sets)
    vars = Dict{String, Any}()
    var_defs = get_obj(ir, :variables, [])

    for v in var_defs
        name = String(v[:name])
        idx_sets_any = get_obj(v, :index, [])
        idx_sets = Vector{String}()
        for x in idx_sets_any
            if x isa AbstractString
                push!(idx_sets, String(x))
            end
        end

        domain = String(get_obj(v, :domain, "Reals"))
        if !haskey(v, :vartype)
            error("Variable '$name' must set vartype explicitly (Continuous, Integer, or Binary)")
        end
        vartype = String(v[:vartype])

        lb = -Inf
        ub = Inf
        integer = false
        binary = false

        if domain == "Nonnegative"
            lb = 0.0
        elseif domain == "Nonpositive"
            ub = 0.0
        elseif domain == "ZeroOne"
            lb = 0.0
            ub = 1.0
            binary = true
        elseif domain == "Integer"
            integer = true
        end

        if vartype == "Integer"
            integer = true
        elseif vartype == "Binary"
            binary = true
            integer = false
            lb = 0.0
            ub = 1.0
        end

        if haskey(v, :lower)
            lb = float(v[:lower])
        end
        if haskey(v, :upper)
            ub = float(v[:upper])
        end

        if isempty(idx_sets)
            vars[name] = @variable(model, lower_bound=lb, upper_bound=ub, integer=integer, binary=binary, base_name=name)
        else
            # N-D indexing
            set_elems = Vector{Vector{Any}}()
            for setname in idx_sets
                elems = get(sets, setname, nothing)
                if isnothing(elems)
                    error("Undefined set '$setname' referenced by variable '$name'")
                end
                push!(set_elems, elems)
            end

            d = Dict{Tuple, VariableRef}()
            function rec_build(pos::Int, cur::Vector{Any})
                if pos > length(set_elems)
                    key = Tuple(cur)
                    label = join(string.(cur), ",")
                    base_name = string(name, "[", label, "]")
                    d[key] = @variable(model, lower_bound=lb, upper_bound=ub, integer=integer, binary=binary, base_name=base_name)
                    return
                end
                for el in set_elems[pos]
                    push!(cur, el)
                    rec_build(pos + 1, cur)
                    pop!(cur)
                end
            end
            rec_build(1, Any[])
            vars[name] = d
        end
    end

    return vars
end

function compile_objective!(model::Model, ir, sets, params, vars)
    sense = String(ir[:sense])
    expr_ast = ir[:objective][:expr_ast]
    env = Dict{String, Any}()
    ex = compile_expr(model, expr_ast, env, sets, params, vars)
    if sense == "min"
        @objective(model, Min, ex)
    elseif sense == "max"
        @objective(model, Max, ex)
    else
        error("Invalid sense: $sense")
    end
end

function for_each_quantified_env(specs::Vector{Tuple{String, String}}, spec_i::Int, env::Dict{String, Any}, sets, f::Function)
    if spec_i > length(specs)
        f(env)
        return
    end

    sym, setname = specs[spec_i]
    elems = get(sets, setname, nothing)
    if isnothing(elems)
        error("Undefined set: $setname")
    end

    for el in elems
        env2 = copy(env)
        env2[sym] = el
        for_each_quantified_env(specs, spec_i + 1, env2, sets, f)
    end
end

function expanded_constraint_name(base::String, specs::Vector{Tuple{String, String}}, env::Dict{String, Any})
    if isempty(specs)
        return base
    end
    vals = Any[]
    for (sym, _setname) in specs
        if !haskey(env, sym)
            error("Missing quantified index '$sym' while naming constraint '$base'")
        end
        push!(vals, env[sym])
    end
    return base * "[" * join(string.(vals), ",") * "]"
end

function compile_constraints!(model::Model, ir, sets, params, vars)
    constraints = Dict{String, Any}()
    cons = get_obj(ir, :constraints, [])

    for c in cons
        cname = String(c[:name])
        cmp, specs = parse_quantified_constraint(c[:expr_ast]; sets=sets)

        function add_one_constraint!(env::Dict{String, Any})
            op = String(cmp[:op])
            lhs = compile_expr(model, cmp[:lhs], env, sets, params, vars)
            rhs = compile_expr(model, cmp[:rhs], env, sets, params, vars)

            # MVP2 constraints must be linear; reject quadratic expressions at runtime as a safety net.
            if lhs isa JuMP.QuadExpr || rhs isa JuMP.QuadExpr
                error("Nonlinear constraint detected at runtime (quadratic). MVP2 constraints must be linear.")
            end

            out_name = expanded_constraint_name(cname, specs, env)
            if op == "<="
                constraints[out_name] = @constraint(model, lhs <= rhs)
            elseif op == ">="
                constraints[out_name] = @constraint(model, lhs >= rhs)
            elseif op == "=="
                constraints[out_name] = @constraint(model, lhs == rhs)
            else
                error("Unsupported constraint operator: $op")
            end
        end

        if isempty(specs)
            add_one_constraint!(Dict{String, Any}())
        else
            for_each_quantified_env(specs, 1, Dict{String, Any}(), sets, add_one_constraint!)
        end
    end

    return constraints
end

function build_var_values_by_name(vars)
    vv = Dict{String, Any}()
    for (name, v) in vars
        if v isa Dict
            d = Dict{Tuple, Float64}()
            for (k, vr) in v
                d[k] = float(value(vr))
            end
            vv[name] = d
        else
            vv[name] = float(value(v))
        end
    end
    return vv
end

function build_var_output(vars)
    out = Dict{String, Any}()
    for (name, v) in vars
        if v isa Dict
            for (k, vr) in v
                label = join(string.(collect(k)), ",")
                out[string(name, "[", label, "]")] = value(vr)
            end
        else
            out[name] = value(v)
        end
    end
    return out
end

function eval_numeric(expr, env::Dict{String, Any}, sets, params, var_values_by_name)
    return transform_expr(
        expr,
        env;
        on_const=(value, _node, _env) -> value,
        on_param=(pname, idx, _node, _env) -> param_value(params, pname, idx),
        on_var=function(vname, idx, _node, _env)
            vv = get(var_values_by_name, vname, nothing)
            if isnothing(vv)
                error("Missing solved variable values for '$vname'")
            end
            if isempty(idx)
                return float(vv)
            end
            if !(vv isa Dict)
                error("Variable '$vname' expected indexed values")
            end
            key = tuple_key(idx)
            if !haskey(vv, key)
                error("Variable '$vname' missing index '$key'")
            end
            return float(vv[key])
        end,
        on_unary=(arg_value, _node, _env) -> -arg_value,
        on_binary=function(op, vals, _node, _env)
            if op == "+"
                acc = 0.0
                for v in vals
                    acc += v
                end
                return acc
            elseif op == "-"
                if isempty(vals)
                    error("'-' expects at least 1 arg")
                end
                acc = vals[1]
                for j in 2:length(vals)
                    acc -= vals[j]
                end
                return acc
            elseif op == "*"
                if length(vals) != 2
                    error("'*' expects exactly 2 args")
                end
                return vals[1] * vals[2]
            elseif op == "/"
                if length(vals) != 2
                    error("'/' expects exactly 2 args")
                end
                return vals[1] / vals[2]
            end
            error("Unsupported operator: $op")
        end,
        on_sum=function(specs, body, cur_env, recurse, _node)
            return sum_over_specs_generic(specs, 1, cur_env, sets, env2 -> recurse(body, env2))
        end,
        on_compare=(_op, _lhs, _rhs, _node, _env) -> error("Comparison node is not supported in numeric expression evaluation")
    )
end

function build_constraint_info(ir, sets, params, var_values_by_name; tol=1e-6)
    info = Dict{String, Any}()
    cons = get_obj(ir, :constraints, [])
    for c in cons
        cname = String(c[:name])
        cmp, specs = parse_quantified_constraint(c[:expr_ast]; sets=sets)

        function add_one_info!(env::Dict{String, Any})
            op = String(cmp[:op])
            lhs_val = eval_numeric(cmp[:lhs], env, sets, params, var_values_by_name)
            rhs_val = eval_numeric(cmp[:rhs], env, sets, params, var_values_by_name)
            slack = 0.0
            if op == "<="
                slack = rhs_val - lhs_val
            elseif op == ">="
                slack = lhs_val - rhs_val
            elseif op == "=="
                slack = abs(lhs_val - rhs_val)
            end
            out_name = expanded_constraint_name(cname, specs, env)
            info[out_name] = Dict(
                "value" => lhs_val,
                "rhs" => rhs_val,
                "slack" => slack,
                "is_binding" => abs(slack) < tol
            )
        end

        if isempty(specs)
            add_one_info!(Dict{String, Any}())
        else
            for_each_quantified_env(specs, 1, Dict{String, Any}(), sets, add_one_info!)
        end
    end
    return info
end

function collect_constraint_duals(model::Model, constraints::Dict{String, Any})
    if !has_duals(model)
        return nothing
    end
    out = Dict{String, Float64}()
    for (name, cref) in constraints
        try
            out[name] = float(dual(cref))
        catch
            # Skip unsupported/invalid dual values per constraint.
        end
    end
    return isempty(out) ? nothing : out
end

function try_conflict_diagnostics!(model::Model, constraints::Dict{String, Any}, diagnostics::Dict{String, Any})
    try
        compute_conflict!(model)
        b = backend(model)
        conflicting = String[]
        for (name, cref) in constraints
            st = MOI.get(b, MOI.ConstraintConflictStatus(), JuMP.index(cref))
            if st == MOI.IN_CONFLICT
                push!(conflicting, name)
            end
        end
        diagnostics["conflicting_constraints"] = conflicting
    catch
        # conflict refinement may be unsupported; keep diagnostics without conflicting_constraints
    end
end

function solve_ir(ir)
    start_time = time()
    result = Dict{String, Any}()

    try
        sets = collect_sets(ir)
        params = collect_params(ir)
        time_limit_sec, mip_gap, binding_tol = parse_solver_hints(ir)

        model = Model(HiGHS.Optimizer)
        set_time_limit_sec(model, time_limit_sec)
        if !isnothing(mip_gap)
            set_optimizer_attribute(model, "mip_rel_gap", mip_gap)
        end
        set_silent(model)

        vars = build_variables!(model, ir, sets)
        compile_objective!(model, ir, sets, params, vars)
        constraints = compile_constraints!(model, ir, sets, params, vars)

        optimize!(model)
        solve_time = time() - start_time
        status = termination_status(model)

        if status == MOI.OPTIMAL
            var_out = build_var_output(vars)
            vv = build_var_values_by_name(vars)
            constraint_info = build_constraint_info(ir, sets, params, vv; tol=binding_tol)
            constraint_duals = collect_constraint_duals(model, constraints)
            notes = String["Solved with HiGHS"]
            if isnothing(constraint_duals)
                push!(notes, "Dual values unavailable for this model/solver status")
            end
            result = Dict(
                "ok" => true,
                "termination_status" => "OPTIMAL",
                "primal_status" => string(primal_status(model)),
                "dual_status" => string(dual_status(model)),
                "objective_value" => objective_value(model),
                "solve_time_sec" => solve_time,
                "variables" => var_out,
                "constraint_info" => constraint_info,
                "constraint_duals" => constraint_duals,
                "diagnostics" => nothing,
                "notes" => notes
            )
        elseif status == MOI.INFEASIBLE || status == MOI.INFEASIBLE_OR_UNBOUNDED
            diagnostics = Dict(
                "type" => "INFEASIBLE",
                "message" => "The problem has no feasible solution",
                "suggestions" => [
                    "Check if constraints are too restrictive",
                    "Verify parameter values are correct",
                    "Consider relaxing some constraints"
                ]
            )
            try_conflict_diagnostics!(model, constraints, diagnostics)
            result = Dict(
                "ok" => false,
                "termination_status" => "INFEASIBLE",
                "solve_time_sec" => solve_time,
                "diagnostics" => diagnostics
            )
        elseif status == MOI.UNBOUNDED
            result = Dict(
                "ok" => false,
                "termination_status" => "UNBOUNDED",
                "solve_time_sec" => solve_time,
                "diagnostics" => Dict(
                    "type" => "UNBOUNDED",
                    "message" => "The objective can be improved indefinitely",
                    "suggestions" => [
                        "Add bounds to decision variables",
                        "Check if constraints are missing",
                        "Verify the optimization direction (min/max)"
                    ]
                )
            )
        else
            result = Dict(
                "ok" => false,
                "termination_status" => string(status),
                "solve_time_sec" => solve_time,
                "diagnostics" => Dict("message" => "Solver terminated with unexpected status")
            )
        end
    catch e
        result = Dict(
            "ok" => false,
            "error" => sprint(showerror, e),
            "solve_time_sec" => time() - start_time
        )
    end

    return result
end

function main()
    start_time = time()
    result = Dict{String, Any}()

    try
        ir = read_ir_from_stdin()
        result = solve_ir(ir)
    catch e
        result = Dict(
            "ok" => false,
            "error" => sprint(showerror, e),
            "solve_time_sec" => time() - start_time
        )
    end

    # Output JSON to stdout for piping
    println(JSON3.write(result))

    ok = get(result, "ok", false)
    exit(ok ? 0 : 1)
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
