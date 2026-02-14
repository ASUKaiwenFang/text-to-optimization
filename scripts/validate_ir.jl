#!/usr/bin/env julia
using Pkg
if abspath(PROGRAM_FILE) == @__FILE__
    Pkg.activate(joinpath(@__DIR__, ".."))
end

using JSON3
using JSONSchema

# Import shared functions from module
if !@isdefined(ModelingIRSolver)
    include(joinpath(@__DIR__, "..", "src", "ModelingIRSolver.jl"))
end
using .ModelingIRSolver

const VAR_NAME_RE = r"^[A-Za-z][A-Za-z0-9_]*$"

const NUMERIC_ZERO_TOL = 0.0
const QUESTION_QMARK_MIN_COUNT = 8
const QUESTION_QMARK_RATIO_THRESHOLD = 0.30
const QUESTION_QMARK_RUN_THRESHOLD = 6

function err(code::String, path::String, message::String)
    return Dict("code" => code, "path" => path, "message" => message)
end

function detect_suspect_question_encoding(q::String)
    total_chars = 0
    question_marks = 0
    run_len = 0
    max_run_len = 0

    for c in q
        if isspace(c)
            continue
        end

        total_chars += 1
        if c == '?'
            question_marks += 1
            run_len += 1
            if run_len > max_run_len
                max_run_len = run_len
            end
        else
            run_len = 0
        end
    end

    if total_chars == 0
        return nothing
    end

    ratio = question_marks / total_chars
    if question_marks >= QUESTION_QMARK_MIN_COUNT && (ratio >= QUESTION_QMARK_RATIO_THRESHOLD || max_run_len >= QUESTION_QMARK_RUN_THRESHOLD)
        ratio_pct = round(ratio * 100; digits=1)
        return "Question contains an unusually high number of '?' characters ($(question_marks)/$(total_chars) non-whitespace chars, $(ratio_pct)%). This often indicates encoding loss before IR parsing. Please re-submit the question as UTF-8 text."
    end

    return nothing
end

function schema_path()
    return normpath(joinpath(@__DIR__, "..", "assets", "ir-schema.json"))
end

function collect_var_meta(ir)
    # name => (rank, index_sets)
    meta = Dict{String, Tuple{Int, Vector{String}}}()
    vars = get_obj(ir, :variables, [])
    if vars isa AbstractVector
        for v in vars
            if v isa JSON3.Object && haskey(v, :name)
                name = String(v[:name])
                idx_sets_any = get_obj(v, :index, [])
                idx_sets = Vector{String}()
                for x in idx_sets_any
                    if x isa AbstractString
                        push!(idx_sets, String(x))
                    end
                end
                meta[name] = (length(idx_sets), idx_sets)
            end
        end
    end
    return meta
end

function collect_param_meta(ir)
    # name => (rank, index_sets, unit)
    meta = Dict{String, Tuple{Int, Vector{String}, String}}()
    params = get_obj(ir, :parameters, Dict())
    if params isa JSON3.Object
        for pname in keys(params)
            pdef = params[pname]
            if !(pdef isa JSON3.Object)
                continue
            end
            idx_any = get_obj(pdef, :index, [])
            idx_sets = Vector{String}()
            for x in idx_any
                if x isa AbstractString
                    push!(idx_sets, String(x))
                end
            end
            unit = ""
            if haskey(pdef, :unit) && (pdef[:unit] isa AbstractString)
                unit = String(pdef[:unit])
            end
            meta[String(pname)] = (length(idx_sets), idx_sets, unit)
        end
    end
    return meta
end

function idx_set_for_symbol(sym::String, env_sets::Dict{String, String})
    return get(env_sets, sym, "")
end

function static_number(expr)
    if is_const_expr(expr)
        return float(expr[:const])
    end

    if is_unary_neg(expr)
        v = static_number(expr[:arg])
        return isnothing(v) ? nothing : -v
    end

    if is_binary_op(expr)
        op = String(expr[:op])
        args = expr[:args]
        vals = Float64[]
        for a in args
            v = static_number(a)
            if isnothing(v)
                return nothing
            end
            push!(vals, v)
        end

        if op == "+"
            acc = 0.0
            for v in vals
                acc += v
            end
            return acc
        elseif op == "-"
            if isempty(vals)
                return nothing
            end
            acc = vals[1]
            for j in 2:length(vals)
                acc -= vals[j]
            end
            return acc
        elseif op == "*"
            if length(vals) != 2
                return nothing
            end
            return vals[1] * vals[2]
        elseif op == "/"
            if length(vals) != 2
                return nothing
            end
            if abs(vals[2]) <= NUMERIC_ZERO_TOL
                return nothing
            end
            return vals[1] / vals[2]
        end
    end

    return nothing
end

function expr_degree(expr, sets, var_meta, param_meta, errors::Vector{Any}, path::String, env::Dict{String, Any}, env_sets::Dict{String, String})
    # returns polynomial degree (0 const/param, 1 linear, 2 quadratic, 3+ invalid)
    if is_const_expr(expr)
        return 0
    end
    if is_param_expr(expr)
        pname = String(expr[:param])
        if !haskey(param_meta, pname)
            push!(errors, err("UNDEFINED_PARAM", path, "Undefined parameter '$pname'"))
            return 0
        end
        expected_rank, idx_sets, _unit = param_meta[pname]
        idx_any = get_obj(expr, :index, [])
        idx_vec = Any[idx_any...]
        if length(idx_vec) != expected_rank
            push!(errors, err("DIMENSION_MISMATCH", path * ".index", "Parameter '$pname' expects $expected_rank indices, got $(length(idx_vec))"))
        end
        # best-effort membership checks
        for (i, raw_item) in enumerate(idx_vec)
            item = idx_value(raw_item, env)
            if i <= length(idx_sets)
                setname = idx_sets[i]
                elems = get(sets, setname, nothing)
                if !isnothing(elems)
                    if raw_item isa AbstractString && haskey(env_sets, String(raw_item))
                        # bound index symbol; ok
                    else
                        if !(item in elems)
                            push!(errors, err("INDEX_OUT_OF_SET", path * ".index[$i]", "Index value '$item' not in set '$setname'"))
                        end
                    end
                end
            end
        end
        return 0
    end
    if is_var_expr(expr)
        vname = String(expr[:var])
        if !haskey(var_meta, vname)
            push!(errors, err("UNDEFINED_VAR", path, "Undefined variable '$vname'"))
            return 1
        end
        expected_rank, idx_sets = var_meta[vname]
        idx_any = get_obj(expr, :index, [])
        idx_vec = Any[idx_any...]
        if length(idx_vec) != expected_rank
            push!(errors, err("DIMENSION_MISMATCH", path * ".index", "Variable '$vname' expects $expected_rank indices, got $(length(idx_vec))"))
        end
        for (i, raw_item) in enumerate(idx_vec)
            item = idx_value(raw_item, env)
            if i <= length(idx_sets)
                setname = idx_sets[i]
                elems = get(sets, setname, nothing)
                if !isnothing(elems)
                    if raw_item isa AbstractString && haskey(env_sets, String(raw_item))
                        # bound index symbol; ok
                    else
                        if !(item in elems)
                            push!(errors, err("INDEX_OUT_OF_SET", path * ".index[$i]", "Index value '$item' not in set '$setname'"))
                        end
                    end
                end
            end
        end
        return 1
    end

    if is_unary_neg(expr)
        return expr_degree(expr[:arg], sets, var_meta, param_meta, errors, path * ".arg", env, env_sets)
    end

    if is_sum_expr(expr)
        specs = normalize_index_specs(expr[:index])
        env2 = copy(env)
        env_sets2 = copy(env_sets)
        for (si, spec) in enumerate(specs)
            if !(spec isa JSON3.Object) || !haskey(spec, :sym) || !haskey(spec, :set)
                push!(errors, err("VALIDATION_ERROR", path * ".index[$si]", "Invalid sum index spec"))
                continue
            end
            sym = String(spec[:sym])
            setname = String(spec[:set])
            if !haskey(sets, setname)
                push!(errors, err("UNDEFINED_SET", path * ".index[$si].set", "Sum references undefined set '$setname'"))
            end
            if haskey(env_sets2, sym)
                push!(errors, err("DUPLICATE_INDEX_SYM", path * ".index[$si].sym", "Duplicate sum index symbol '$sym'"))
            end
            env_sets2[sym] = setname
            # placeholder value, only used for membership checks when index used as symbol
            env2[sym] = sym
        end
        return expr_degree(expr[:body], sets, var_meta, param_meta, errors, path * ".body", env2, env_sets2)
    end

    if is_binary_op(expr)
        op = String(expr[:op])
        args = expr[:args]
        if op in ("+", "-")
            d = 0
            for (ai, a) in enumerate(args)
                d = max(d, expr_degree(a, sets, var_meta, param_meta, errors, path * ".args[$ai]", env, env_sets))
            end
            return d
        elseif op == "*"
            if length(args) != 2
                push!(errors, err("INVALID_EXPR", path * ".args", "'*' expects exactly 2 args"))
                return 3
            end
            d1 = expr_degree(args[1], sets, var_meta, param_meta, errors, path * ".args[1]", env, env_sets)
            d2 = expr_degree(args[2], sets, var_meta, param_meta, errors, path * ".args[2]", env, env_sets)
            return d1 + d2
        elseif op == "/"
            # Division: numerator can have any degree, denominator must be constant (degree 0)
            if length(args) != 2
                push!(errors, err("INVALID_EXPR", path * ".args", "'/' expects exactly 2 args"))
                return 3
            end
            d1 = expr_degree(args[1], sets, var_meta, param_meta, errors, path * ".args[1]", env, env_sets)
            d2 = expr_degree(args[2], sets, var_meta, param_meta, errors, path * ".args[2]", env, env_sets)
            if d2 > 0
                push!(errors, err("NONLINEAR_EXPR", path * ".args[2]", "Division denominator must be constant (no variables)"))
                return 3
            end
            den = static_number(args[2])
            if !isnothing(den) && abs(den) <= NUMERIC_ZERO_TOL
                push!(errors, err("DIVIDE_BY_ZERO", path * ".args[2]", "Division denominator must not be zero"))
                return 3
            end
            return d1
        else
            push!(errors, err("INVALID_EXPR", path * ".op", "Unsupported operator '$op'"))
            return 3
        end
    end

    if is_compare_expr(expr)
        push!(errors, err("INVALID_EXPR", path, "Comparison node is only allowed at constraint.expr_ast"))
        return 3
    end

    push!(errors, err("INVALID_EXPR", path, "Unsupported expression node"))
    return 3
end

function expr_unit(expr, param_meta, errors::Vector{Any}, path::String)
    if is_param_expr(expr)
        pname = String(expr[:param])
        if haskey(param_meta, pname)
            _rank, _idx_sets, unit = param_meta[pname]
            return unit
        end
        return ""
    end
    if is_const_expr(expr) || is_var_expr(expr)
        return ""
    end
    if is_unary_neg(expr)
        return expr_unit(expr[:arg], param_meta, errors, path * ".arg")
    end
    if is_sum_expr(expr)
        return expr_unit(expr[:body], param_meta, errors, path * ".body")
    end
    if is_binary_op(expr)
        op = String(expr[:op])
        args = expr[:args]
        if op in ("+", "-")
            u = ""
            for (ai, a) in enumerate(args)
                ua = expr_unit(a, param_meta, errors, path * ".args[$ai]")
                if isempty(ua)
                    continue
                end
                if isempty(u)
                    u = ua
                elseif u != ua
                    push!(errors, err("UNIT_MISMATCH", path, "Unit mismatch in '+'/'-' expression: '$u' vs '$ua'"))
                    return ""
                end
            end
            return u
        elseif op == "*" || op == "/"
            # Do not attempt unit algebra in MVP2 validator.
            return ""
        end
    end
    return ""
end

function parse_constraint_expr(expr, sets, errors::Vector{Any}, path::String)
    try
        cmp, specs = parse_quantified_constraint(expr; sets=sets)
        env, env_sets = quantified_index_env(specs)
        return cmp, specs, env, env_sets
    catch e
        msg = sprint(showerror, e)
        if occursin("Quantified constraint references undefined set", msg)
            push!(errors, err("UNDEFINED_SET", path, msg))
        elseif occursin("Duplicate quantified index symbol", msg)
            push!(errors, err("DUPLICATE_INDEX_SYM", path, msg))
        elseif occursin("Invalid quantified index spec", msg)
            push!(errors, err("VALIDATION_ERROR", path, msg))
        else
            push!(errors, err("INVALID_EXPR", path, msg))
        end
        return nothing, Tuple{String, String}[], Dict{String, Any}(), Dict{String, String}()
    end
end

function validate_exprs(ir, sets, var_meta, param_meta)
    errors = Vector{Any}()
    env = Dict{String, Any}()
    env_sets = Dict{String, String}()

    obj = get_obj(ir, :objective, nothing)
    if !(obj isa JSON3.Object) || !haskey(obj, :expr_ast)
        push!(errors, err("MISSING_FIELD", "objective", "Missing objective.expr_ast"))
    else
        e = obj[:expr_ast]
        if is_compare_expr(e)
            push!(errors, err("INVALID_EXPR", "objective.expr_ast", "Objective expr_ast must be numeric, not a comparison"))
        else
            deg = expr_degree(e, sets, var_meta, param_meta, errors, "objective.expr_ast", env, env_sets)
            if deg > 2
                push!(errors, err("NONLINEAR_EXPR", "objective.expr_ast", "MVP2 supports degree <= 2 in objective (QP). Found degree $deg"))
            end
        end
    end

    cons = get_obj(ir, :constraints, [])
    for (ci, c) in enumerate(cons)
        path_prefix = "constraints[$ci]"
        if !(c isa JSON3.Object)
            push!(errors, err("VALIDATION_ERROR", path_prefix, "Constraint must be an object"))
            continue
        end
        if !haskey(c, :expr_ast)
            push!(errors, err("MISSING_FIELD", path_prefix * ".expr_ast", "Missing constraint expr_ast"))
            continue
        end
        e = c[:expr_ast]
        cmp, _specs, c_env, c_env_sets = parse_constraint_expr(e, sets, errors, path_prefix * ".expr_ast")
        if isnothing(cmp)
            continue
        end

        deg_l = expr_degree(cmp[:lhs], sets, var_meta, param_meta, errors, path_prefix * ".expr_ast.lhs", c_env, c_env_sets)
        deg_r = expr_degree(cmp[:rhs], sets, var_meta, param_meta, errors, path_prefix * ".expr_ast.rhs", c_env, c_env_sets)
        if deg_l > 1
            push!(errors, err("NONLINEAR_EXPR", path_prefix * ".expr_ast.lhs", "MVP2 constraints must be linear (degree <= 1). Found degree $deg_l"))
        end
        if deg_r > 1
            push!(errors, err("NONLINEAR_EXPR", path_prefix * ".expr_ast.rhs", "MVP2 constraints must be linear (degree <= 1). Found degree $deg_r"))
        end

        # Minimal unit compatibility check (only on provable mismatches)
        ul = expr_unit(cmp[:lhs], param_meta, errors, path_prefix * ".expr_ast.lhs")
        ur = expr_unit(cmp[:rhs], param_meta, errors, path_prefix * ".expr_ast.rhs")
        if !isempty(ul) && !isempty(ur) && ul != ur
            push!(errors, err("UNIT_MISMATCH", path_prefix * ".expr_ast", "Constraint unit mismatch: lhs '$ul' vs rhs '$ur'"))
        end
    end

    return errors
end

function validate_semantics(ir)
    errors = Vector{Any}()

    # Solver hints must be HiGHS only (MVP2)
    try
        parse_solver_hints(ir)
    catch e
        msg = sprint(showerror, e)
        if occursin("solver_hints.preferred", msg)
            push!(errors, err("INVALID_SOLVER", "solver_hints.preferred", msg))
        elseif occursin("solver_hints.time_limit_sec", msg)
            push!(errors, err("INVALID_HINT", "solver_hints.time_limit_sec", msg))
        elseif occursin("solver_hints.mip_gap", msg)
            push!(errors, err("INVALID_HINT", "solver_hints.mip_gap", msg))
        elseif occursin("solver_hints.binding_tolerance", msg)
            push!(errors, err("INVALID_HINT", "solver_hints.binding_tolerance", msg))
        else
            push!(errors, err("INVALID_HINT", "solver_hints", msg))
        end
    end

    q_any = get_obj(ir, :question, nothing)
    if q_any isa AbstractString
        q_msg = detect_suspect_question_encoding(String(q_any))
        if !isnothing(q_msg)
            push!(errors, err("QUESTION_ENCODING_SUSPECT", "question", q_msg))
        end
    end

    sets = collect_sets(ir)
    defined_sets = Set(keys(sets))

    # Set elements must be unique
    raw_sets = get_obj(ir, :sets, Dict())
    if raw_sets isa JSON3.Object
        for sname in keys(raw_sets)
            sdef = raw_sets[sname]
            if !(sdef isa JSON3.Object)
                continue
            end
            elems = get_obj(sdef, :elements, [])
            if elems isa AbstractVector
                seen_elems = Dict{Any, Int}()
                for (ei, el) in enumerate(elems)
                    key = el isa AbstractString ? String(el) : el
                    if haskey(seen_elems, key)
                        push!(errors, err("DUPLICATE_SET_ELEMENT", "sets.$(sname).elements[$ei]", "Duplicate element '$(key)' in set '$(sname)'"))
                    else
                        seen_elems[key] = ei
                    end
                end
            end
        end
    end

    # Variable name + index set references
    vars = get_obj(ir, :variables, [])
    if vars isa AbstractVector
        seen_var_names = Set{String}()
        for (vi, v) in enumerate(vars)
            vp = "variables[$vi]"
            if !(v isa JSON3.Object)
                push!(errors, err("VALIDATION_ERROR", vp, "Variable must be an object"))
                continue
            end
            vname = get_obj(v, :name, nothing)
            if !(vname isa AbstractString) || isempty(vname)
                push!(errors, err("MISSING_FIELD", vp * ".name", "Variable missing name"))
            elseif match(VAR_NAME_RE, vname) === nothing
                push!(errors, err("INVALID_NAME", vp * ".name", "Variable name must match ^[A-Za-z][A-Za-z0-9_]*\$"))
            elseif vname in seen_var_names
                push!(errors, err("DUPLICATE_NAME", vp * ".name", "Duplicate variable name '$vname'"))
            else
                push!(seen_var_names, String(vname))
            end

            if !haskey(v, :vartype)
                push!(
                    errors,
                    err(
                        "MISSING_FIELD",
                        vp * ".vartype",
                        "Variable must set vartype explicitly (Continuous, Integer, or Binary); defaults are not allowed"
                    )
                )
            end

            for (ii, idx) in enumerate(get_obj(v, :index, []))
                if !(idx isa AbstractString)
                    continue
                end
                if !(idx in defined_sets)
                    push!(errors, err("UNDEFINED_SET", vp * ".index[$ii]", "Variable references undefined set '$idx'"))
                end
            end
        end
    end

    # Parameter index set references
    params = get_obj(ir, :parameters, Dict())
    if params isa JSON3.Object
        for pname in keys(params)
            pdef = params[pname]
            if pdef isa JSON3.Object
                for (ii, idx) in enumerate(get_obj(pdef, :index, []))
                    if (idx isa AbstractString) && !(idx in defined_sets)
                        push!(errors, err("UNDEFINED_SET", "parameters.$(pname).index[$ii]", "Parameter references undefined set '$idx'"))
                    end
                end
            end
        end
    end

    # Constraint names must be unique
    seen = Set{String}()
    cons = get_obj(ir, :constraints, [])
    if cons isa AbstractVector
        for (ci, c) in enumerate(cons)
            if (c isa JSON3.Object) && haskey(c, :name)
                nm = c[:name]
                if nm isa AbstractString
                    if occursin('[', nm) || occursin(']', nm)
                        push!(
                            errors,
                            err(
                                "INDEXED_CONSTRAINT_NAME",
                                "constraints[$ci].name",
                                "Constraint name must be a base label with no indices (avoid 'demand[1]'/'demand[j]'). Represent indexed families using a quantified sum wrapper in expr_ast instead."
                            )
                        )
                    end
                    if nm in seen
                        push!(errors, err("DUPLICATE_NAME", "constraints[$ci].name", "Duplicate constraint name '$nm'"))
                    else
                        push!(seen, nm)
                    end
                end
            end
        end
    end

    var_meta = collect_var_meta(ir)
    param_meta = collect_param_meta(ir)
    append!(errors, validate_exprs(ir, sets, var_meta, param_meta))
    return errors
end

function main()
    errors = Vector{Any}()

    # Schema validation
    try
        sp = schema_path()
        schema = JSONSchema.Schema(read(sp, String))
        ir = read_ir_from_stdin()
        vr = JSONSchema.validate(schema, ir)
        if !isnothing(vr)
            push!(errors, err("SCHEMA_INVALID", "", "Schema validation failed: $(vr)"))
        end
        append!(errors, validate_semantics(ir))
    catch e
        push!(errors, err("VALIDATION_ERROR", "", "Validation failed: $(sprint(showerror, e))"))
    end

    if isempty(errors)
        println("OK")
        exit(0)
    else
        println("INVALID")
        for e in errors
            code = get(e, "code", "VALIDATION_ERROR")
            path = get(e, "path", "")
            msg = get(e, "message", "")
            println("- ", code, " ", path, ": ", msg)
        end
        exit(2)
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
