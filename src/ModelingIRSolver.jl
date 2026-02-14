module ModelingIRSolver

using JSON3

export read_ir_from_stdin, get_obj, get_obj_key, collect_sets, normalize_index_specs
export is_const_expr, is_var_expr, is_param_expr, is_unary_neg
export is_binary_op, is_sum_expr, is_compare_expr, idx_value
export param_value_nd, transform_expr, parse_solver_hints, resolve_safe_output_path
export parse_quantified_constraint, quantified_index_env

"""
    read_ir_from_stdin()

Read and parse IR JSON from stdin.
"""
function read_ir_from_stdin()
    return JSON3.read(read(stdin, String))
end

"""
    get_obj(o, key::Symbol, default)

Safely get a value from a JSON3.Object, returning default on error.
"""
function get_obj(o, key::Symbol, default)
    try
        return get(o, key, default)
    catch
        return default
    end
end

"""
    get_obj_key(obj::JSON3.Object, key)

Get a key from a JSON object using either string or symbol access.
"""
function get_obj_key(obj::JSON3.Object, key)
    v = get(obj, key, nothing)
    if isnothing(v)
        v = get(obj, Symbol(string(key)), nothing)
    end
    return v
end

"""
    resolve_safe_output_path(path, base_dir=pwd())

Resolve a user-provided output path to an absolute path under `base_dir`.
Disallows absolute paths and traversal outside `base_dir`.
"""
function resolve_safe_output_path(path::AbstractString, base_dir::AbstractString=pwd())
    raw = strip(String(path))
    if isempty(raw)
        error("Output path cannot be empty")
    end
    if isabspath(raw)
        error("Absolute output paths are not allowed")
    end

    base = normpath(abspath(String(base_dir)))
    out = normpath(abspath(joinpath(base, raw)))

    rel = try
        relpath(out, base)
    catch
        error("Output path must be inside the allowed base directory")
    end

    sep = string(Base.Filesystem.path_separator)
    if rel == ".." || startswith(rel, ".." * sep)
        error("Output path escapes the allowed base directory")
    end

    return out
end

"""
    param_value_nd(values, idxs::Vector{Any})

Resolve nested parameter values by index path.
"""
function param_value_nd(values, idxs::Vector{Any})
    if isempty(idxs)
        if values isa Number
            return float(values)
        end
        error("Parameter expected scalar number")
    end

    if values isa JSON3.Object
        key = idxs[1]
        child = get_obj_key(values, key)
        if isnothing(child)
            error("Parameter missing value for index '$(key)'")
        end
        return param_value_nd(child, idxs[2:end])
    end

    if values isa AbstractVector
        key = idxs[1]
        if !(key isa Integer)
            error("Array-valued parameter requires integer index")
        end
        j = Int(key)
        if j < 1 || j > length(values)
            error("Array index out of bounds")
        end
        return param_value_nd(values[j], idxs[2:end])
    end

    error("Unsupported parameter values container")
end

"""
    parse_solver_hints(ir)

Parse and validate solver hints from IR.
Returns `(time_limit_sec, mip_gap, binding_tol)`.
"""
function parse_solver_hints(ir)
    sh = get_obj(ir, :solver_hints, Dict())
    time_limit_sec = 60
    mip_gap = nothing
    binding_tol = 1e-6

    if sh isa JSON3.Object
        if haskey(sh, :preferred)
            preferred = String(sh[:preferred])
            if preferred != "highs"
                error("solver_hints.preferred must be 'highs'")
            end
        end

        if haskey(sh, :time_limit_sec)
            raw = sh[:time_limit_sec]
            if !(raw isa Integer)
                error("solver_hints.time_limit_sec must be an integer")
            end
            time_limit_sec = Int(raw)
        end
        if time_limit_sec < 1 || time_limit_sec > 3600
            error("solver_hints.time_limit_sec must be in [1, 3600]")
        end

        if haskey(sh, :mip_gap)
            raw = sh[:mip_gap]
            if !(raw isa Number)
                error("solver_hints.mip_gap must be a number")
            end
            gap = float(raw)
            if gap < 0.0 || gap > 1.0
                error("solver_hints.mip_gap must be in [0, 1]")
            end
            mip_gap = gap
        end

        if haskey(sh, :binding_tolerance)
            raw = sh[:binding_tolerance]
            if !(raw isa Number)
                error("solver_hints.binding_tolerance must be a number")
            end
            bt = float(raw)
            if bt <= 0.0 || bt > 1.0
                error("solver_hints.binding_tolerance must be in (0, 1]")
            end
            binding_tol = bt
        end
    end

    return time_limit_sec, mip_gap, binding_tol
end

"""
    transform_expr(expr, env; on_const, on_param, on_var, on_unary, on_binary, on_sum, on_compare)

Generic AST transformer shared by validation/export/solve pipelines.
Callbacks:
- `on_const(value, node, env)`
- `on_param(name, idx, node, env)`
- `on_var(name, idx, node, env)`
- `on_unary(arg_value, node, env)`
- `on_binary(op, arg_values, node, env)`
- `on_sum(specs, body_node, env, recurse, node)` where recurse is `(node, env) -> value`
- `on_compare(op, lhs_value, rhs_value, node, env)`
"""
function transform_expr(expr, env::AbstractDict{String, <:Any};
    on_const::Function,
    on_param::Function,
    on_var::Function,
    on_unary::Function,
    on_binary::Function,
    on_sum::Function,
    on_compare::Function
)
    function go(node, cur_env::AbstractDict{String, <:Any})
        if is_const_expr(node)
            return on_const(float(node[:const]), node, cur_env)
        end

        if is_param_expr(node)
            pname = String(node[:param])
            raw_idx = Any[]
            if haskey(node, :index)
                raw_idx = Any[node[:index]...]
            end
            idx = Any[idx_value(i, cur_env) for i in raw_idx]
            return on_param(pname, idx, node, cur_env)
        end

        if is_var_expr(node)
            vname = String(node[:var])
            raw_idx = Any[]
            if haskey(node, :index)
                raw_idx = Any[node[:index]...]
            end
            idx = Any[idx_value(i, cur_env) for i in raw_idx]
            return on_var(vname, idx, node, cur_env)
        end

        if is_unary_neg(node)
            return on_unary(go(node[:arg], cur_env), node, cur_env)
        end

        if is_sum_expr(node)
            specs = normalize_index_specs(node[:index])
            return on_sum(specs, node[:body], cur_env, go, node)
        end

        if is_binary_op(node)
            op = String(node[:op])
            args = Any[node[:args]...]
            vals = [go(a, cur_env) for a in args]
            return on_binary(op, vals, node, cur_env)
        end

        if is_compare_expr(node)
            op = String(node[:op])
            lhs = go(node[:lhs], cur_env)
            rhs = go(node[:rhs], cur_env)
            return on_compare(op, lhs, rhs, node, cur_env)
        end

        error("Unsupported expression node")
    end

    return go(expr, env)
end

"""
    collect_sets(ir)

Extract sets from IR into Dict{String, Vector{Any}}.
"""
function collect_sets(ir)
    sets = Dict{String, Vector{Any}}()
    s = get_obj(ir, :sets, Dict())
    if s isa JSON3.Object
        for k in keys(s)
            def = s[k]
            elems = get_obj(def, :elements, [])
            sets[String(k)] = Any[elems...]
        end
    end
    return sets
end

"""
    normalize_index_specs(index_node)

Normalize index specification to always be a vector.
"""
function normalize_index_specs(index_node)
    if index_node isa JSON3.Object
        return Any[index_node]
    elseif index_node isa AbstractVector
        return Any[index_node...]
    end
    return Any[]
end

"""
    parse_quantified_constraint(expr; sets=nothing)

Parse a constraint expression that may be wrapped by one or more quantified `sum`
nodes and return `(cmp_node, specs)` where `cmp_node` is a comparison node and
`specs` is `Vector{Tuple{String,String}}` of `(sym, setname)` in declaration order.
"""
function parse_quantified_constraint(expr; sets=nothing)
    specs = Vector{Tuple{String, String}}()
    seen_syms = Set{String}()
    node = expr

    while is_sum_expr(node)
        raw_specs = normalize_index_specs(node[:index])
        if isempty(raw_specs)
            error("Quantified constraint must declare at least one index spec")
        end

        for spec in raw_specs
            if !(spec isa JSON3.Object) || !haskey(spec, :sym) || !haskey(spec, :set)
                error("Invalid quantified index spec in constraint")
            end

            sym = String(spec[:sym])
            setname = String(spec[:set])

            if !isnothing(sets) && !haskey(sets, setname)
                error("Quantified constraint references undefined set '$setname'")
            end
            if sym in seen_syms
                error("Duplicate quantified index symbol '$sym' in constraint")
            end

            push!(seen_syms, sym)
            push!(specs, (sym, setname))
        end

        node = node[:body]
    end

    if !is_compare_expr(node)
        error("Constraint expr_ast must be a comparison node (<=, >=, ==) or a quantified sum whose body is a comparison")
    end

    return node, specs
end

"""
    quantified_index_env(specs)

Build `(env, env_sets)` dictionaries for quantified symbols where `env[sym] = sym`
and `env_sets[sym] = setname`.
"""
function quantified_index_env(specs::Vector{Tuple{String, String}})
    env = Dict{String, Any}()
    env_sets = Dict{String, String}()
    for (sym, setname) in specs
        env[sym] = sym
        env_sets[sym] = setname
    end
    return env, env_sets
end

"""
    is_const_expr(e)

Check if expression is a constant expression.
"""
function is_const_expr(e)
    return (e isa JSON3.Object) && haskey(e, :const)
end

"""
    is_var_expr(e)

Check if expression is a variable expression.
"""
function is_var_expr(e)
    return (e isa JSON3.Object) && haskey(e, :var)
end

"""
    is_param_expr(e)

Check if expression is a parameter expression.
"""
function is_param_expr(e)
    return (e isa JSON3.Object) && haskey(e, :param)
end

"""
    is_unary_neg(e)

Check if expression is a unary negation.
"""
function is_unary_neg(e)
    return (e isa JSON3.Object) && haskey(e, :op) && e[:op] == "-" && haskey(e, :arg)
end

"""
    is_binary_op(e)

Check if expression is a binary operation.
"""
function is_binary_op(e)
    return (e isa JSON3.Object) && haskey(e, :op) && haskey(e, :args) && (e[:args] isa AbstractVector)
end

"""
    is_sum_expr(e)

Check if expression is a sum expression.
"""
function is_sum_expr(e)
    return (e isa JSON3.Object) && haskey(e, :op) && e[:op] == "sum" && haskey(e, :index) && haskey(e, :body)
end

"""
    is_compare_expr(e)

Check if expression is a comparison expression.
"""
function is_compare_expr(e)
    return (e isa JSON3.Object) && haskey(e, :op) && (e[:op] in ("<=", ">=", "==")) && haskey(e, :lhs) && haskey(e, :rhs)
end

"""
    idx_value(item, env::Dict{String, Any})

Resolve an index item, looking up in environment if it's a bound symbol.
"""
function idx_value(item, env::AbstractDict{String, <:Any})
    if item isa AbstractString && haskey(env, String(item))
        return env[String(item)]
    end
    return item
end

end # module
