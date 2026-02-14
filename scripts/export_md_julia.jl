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

if !@isdefined(validate_semantics) || !@isdefined(schema_path) || !@isdefined(err)
    include(joinpath(@__DIR__, "validate_ir.jl"))
end

function parse_args()
    md_output = joinpath("workspace", "model.md")
    jl_output = joinpath("workspace", "model.jl")

    i = 1
    while i <= length(ARGS)
        if ARGS[i] == "--md-output" && i < length(ARGS)
            md_output = ARGS[i + 1]
            i += 2
        elseif ARGS[i] == "--jl-output" && i < length(ARGS)
            jl_output = ARGS[i + 1]
            i += 2
        else
            i += 1
        end
    end

    return md_output, jl_output
end

function validate_ir_for_export(ir)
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
end

function is_valid_ident(s::String)
    if isempty(s)
        return false
    end
    c0 = first(s)
    if !(isletter(c0) || c0 == '_')
        return false
    end
    for c in s
        if !(isletter(c) || isdigit(c) || c == '_')
            return false
        end
    end
    return true
end

function sanitize_ident(s::String)
    buf = IOBuffer()
    for c in s
        if isletter(c) || isdigit(c) || c == '_'
            print(buf, c)
        else
            print(buf, '_')
        end
    end
    t = String(take!(buf))
    if isempty(t)
        return "_"
    end
    c0 = first(t)
    if !(isletter(c0) || c0 == '_')
        t = string('_', t)
    end
    return t
end

function assign_unique!(out::Dict{String, String}, used::Set{String}, key::String, base::String)
    cand = base
    n = 2
    while cand in used
        cand = string(base, "_", n)
        n += 1
    end
    out[key] = cand
    push!(used, cand)
end

function build_name_maps(ir)
    used = Set{String}()
    set_map = Dict{String, String}()
    param_map = Dict{String, String}()

    # Reserve variable names to avoid local binding collisions in generated Julia.
    vars = get_obj(ir, :variables, [])
    if vars isa AbstractVector
        for v in vars
            if v isa JSON3.Object && haskey(v, :name)
                push!(used, String(v[:name]))
            end
        end
    end

    sets = get_obj(ir, :sets, Dict())
    if sets isa JSON3.Object
        for k in sort(String.(collect(keys(sets))))
            base = sanitize_ident(k)
            # Prefer mathematical names (I, J, K, ...) when safe.
            if base in used
                base = string("set_", sanitize_ident(k))
            end
            assign_unique!(set_map, used, k, base)
        end
    end

    params = get_obj(ir, :parameters, Dict())
    if params isa JSON3.Object
        for k in sort(String.(collect(keys(params))))
            base = sanitize_ident(k)
            # Keep symbols like c, d, f by default; only prefix on collision.
            if base in used
                base = string("param_", sanitize_ident(k))
            end
            assign_unique!(param_map, used, k, base)
        end
    end

    return set_map, param_map
end

function set_is_integer(sets::Dict{String, Vector{Any}}, setname::String)
    elems = get(sets, setname, nothing)
    if isnothing(elems)
        return false
    end
    if isempty(elems)
        return false
    end
    for el in elems
        if !(el isa Integer)
            return false
        end
    end
    return true
end

function to_float(x)
    if x isa Integer
        return float(x)
    end
    if x isa AbstractFloat
        return float(x)
    end
    return x
end

function convert_param_values(values, idx_sets::Vector{String}, sets::Dict{String, Vector{Any}})
    if isempty(idx_sets)
        if !(values isa Number)
            error("Scalar parameter values must be numeric")
        end
        return to_float(values)
    end

    setname = idx_sets[1]
    rest = idx_sets[2:end]
    int_keys = set_is_integer(sets, setname)

    if values isa JSON3.Object
        out = Dict{Any, Any}()
        for kk in sort(String.(collect(keys(values))))
            k2::Any = kk
            if int_keys
                try
                    k2 = parse(Int, kk)
                catch
                    error("Indexed parameter key '$kk' must be an integer for set '$setname'")
                end
            end
            out[k2] = convert_param_values(values[Symbol(kk)], rest, sets)
        end
        return out
    end

    if values isa AbstractVector
        return Any[convert_param_values(v, rest, sets) for v in values]
    end

    error("Indexed parameter values must be object or array containers")
end

function escape_latex_text(s::String)
    # Intended for simple identifiers inside math mode (e.g. \mathrm{...}).
    # Keep this conservative; avoid introducing package-dependent commands.
    out = replace(s, "\\" => "\\\\")
    out = replace(out, "_" => "\\_")
    out = replace(out, "{" => "\\{")
    out = replace(out, "}" => "\\}")
    out = replace(out, "#" => "\\#")
    out = replace(out, "%" => "\\%")
    out = replace(out, "&" => "\\&")
    out = replace(out, "^" => "\\^{}")
    out = replace(out, "~" => "\\~{}")
    out = replace(out, '\$' => "\\\$")
    return out
end

function display_index_symbols(n::Int)
    base = ["i", "j", "k", "l", "m", "n"]
    if n <= length(base)
        return base[1:n]
    end
    syms = copy(base)
    for d in (length(base) + 1):n
        push!(syms, string("i", d))
    end
    return syms
end

function base_symbol_for_set(setname::String)
    if isempty(setname)
        return "i"
    end
    head = split(setname, "_"; limit=2)[1]
    if isempty(head)
        return "i"
    end
    c = lowercase(first(head))
    if !isletter(c)
        return "i"
    end
    return string(c)
end

function index_symbols_for_sets(idx_sets::Vector{String})
    used = Set{String}()
    out = String[]
    for (k, sname) in enumerate(idx_sets)
        base = base_symbol_for_set(sname)
        cand = base
        n = 2
        if cand in used
            cand = string(base, k)
        end
        while cand in used
            cand = string(base, "_", n)
            n += 1
        end
        push!(used, cand)
        push!(out, cand)
    end
    return out
end

const GREEK_LETTERS = Set([
    "alpha","beta","gamma","delta","epsilon","varepsilon","zeta","eta","theta",
    "vartheta","iota","kappa","lambda","mu","nu","xi","pi","varpi","rho",
    "varrho","sigma","varsigma","tau","upsilon","phi","varphi","chi","psi","omega",
    "Gamma","Delta","Theta","Lambda","Xi","Pi","Sigma","Upsilon","Phi","Psi","Omega"
])

function latex_base(name::String)
    name in GREEK_LETTERS && return "\\" * name
    all(isletter, name) && return name
    return "\\mathrm{" * escape_latex_text(name) * "}"
end

"""Return (base_tex, subscript_string_or_nothing) so callers can merge subscripts."""
function latex_symbol_parts(name::String)
    if !occursin('_', name)
        return (latex_base(name), nothing)
    end
    parts = split(name, '_'; limit=2)
    if length(parts) == 2 && !isempty(parts[1]) && !isempty(parts[2])
        base = latex_base(String(parts[1]))
        sub = String(parts[2])
        if all(c -> isletter(c) || isdigit(c), sub)
            return (base, sub)
        end
    end
    return ("\\mathrm{" * escape_latex_text(name) * "}", nothing)
end

function latex_symbol(name::String)
    base, sub = latex_symbol_parts(name)
    isnothing(sub) && return base
    return base * "_{" * sub * "}"
end

function latex_set(name::String)
    !occursin('_', name) && return "\\mathcal{" * escape_latex_text(name) * "}"

    # Handle S_1, S_2 style
    parts = split(name, '_'; limit=2)
    if length(parts) == 2 && !isempty(parts[1]) && !isempty(parts[2])
        base = "\\mathcal{" * escape_latex_text(String(parts[1])) * "}"
        sub = String(parts[2])
        if all(c -> isletter(c) || isdigit(c), sub)
            return base * "_{" * sub * "}"
        end
    end

    return "\\mathcal{" * escape_latex_text(name) * "}"
end

function idx_item_to_latex(item, env_latex::Dict{String, String})
    if item isa AbstractString && haskey(env_latex, String(item))
        return env_latex[String(item)]
    end
    if item isa AbstractString
        return latex_symbol(String(item))
    end
    return string(item)
end

# Precedence levels for LaTeX parenthesization
const LATEX_PREC_CMP  = 10   # <=, >=, ==
const LATEX_PREC_ADD  = 20   # +, -
const LATEX_PREC_NEG  = 35   # unary -
const LATEX_PREC_MUL  = 40   # *, /
const LATEX_PREC_SUM  = 60   # sum (prefix, binds body tightly)
const LATEX_PREC_ATOM = 100  # const, param, var

function latex_prec(expr)
    if is_const_expr(expr)
        return expr[:const] < 0 ? LATEX_PREC_NEG : LATEX_PREC_ATOM
    end
    (is_param_expr(expr) || is_var_expr(expr)) && return LATEX_PREC_ATOM
    is_unary_neg(expr) && return LATEX_PREC_NEG
    is_sum_expr(expr)  && return LATEX_PREC_SUM
    if is_binary_op(expr)
        op = String(expr[:op])
        return (op == "*" || op == "/") ? LATEX_PREC_MUL : LATEX_PREC_ADD
    end
    is_compare_expr(expr) && return LATEX_PREC_CMP
    return 0
end

function expr_to_latex(expr, set_map::Dict{String, String}, param_map::Dict{String, String}, env_latex::Dict{String, String})
    if is_const_expr(expr)
        return string(expr[:const])
    end
    if is_param_expr(expr)
        pname = String(expr[:param])
        idx_any = get_obj(expr, :index, [])
        idxs = Any[idx_any...]
        base, name_sub = latex_symbol_parts(pname)
        sub_parts = String[]
        !isnothing(name_sub) && push!(sub_parts, name_sub)
        for i in idxs
            push!(sub_parts, idx_item_to_latex(i, env_latex))
        end
        isempty(sub_parts) && return base
        return base * "_{" * join(sub_parts, ",") * "}"
    end
    if is_var_expr(expr)
        vname = String(expr[:var])
        idx_any = get_obj(expr, :index, [])
        idxs = Any[idx_any...]
        base, name_sub = latex_symbol_parts(vname)
        sub_parts = String[]
        !isnothing(name_sub) && push!(sub_parts, name_sub)
        for i in idxs
            push!(sub_parts, idx_item_to_latex(i, env_latex))
        end
        isempty(sub_parts) && return base
        return base * "_{" * join(sub_parts, ",") * "}"
    end
    if is_unary_neg(expr)
        child = expr_to_latex(expr[:arg], set_map, param_map, env_latex)
        if latex_prec(expr[:arg]) <= LATEX_PREC_ADD
            return "-(" * child * ")"
        end
        return "-" * child
    end
    if is_sum_expr(expr)
        specs = normalize_index_specs(expr[:index])
        body = expr[:body]
        acc = ""
        env2 = copy(env_latex)
        for spec in specs
            sym = String(spec[:sym])
            setname = String(spec[:set])
            sym_tex = latex_symbol(sym)
            env2[sym] = sym_tex
            acc *= "\\sum_{" * sym_tex * " \\in " * latex_set(setname) * "}"
        end
        body_latex = expr_to_latex(body, set_map, param_map, env2)
        if latex_prec(body) <= LATEX_PREC_ADD
            return acc * " (" * body_latex * ")"
        end
        return acc * " " * body_latex
    end
    if is_binary_op(expr)
        op = String(expr[:op])
        args = expr[:args]
        if op == "*"
            joiner = " \\cdot "
        elseif op == "+"
            joiner = " + "
        elseif op == "-"
            joiner = " - "
        elseif op == "/"
            # Render division as a fraction
            if length(args) == 2
                numer = expr_to_latex(args[1], set_map, param_map, env_latex)
                denom = expr_to_latex(args[2], set_map, param_map, env_latex)
                return "\\frac{" * numer * "}{" * denom * "}"
            end
            joiner = " / "
        else
            joiner = " " * op * " "
        end
        my_prec = latex_prec(expr)
        parts = String[]
        for (pos, a) in enumerate(args)
            child_latex = expr_to_latex(a, set_map, param_map, env_latex)
            child_prec = latex_prec(a)
            # Right operand of "-" needs wrapping at same precedence (non-commutative)
            needs_wrap = (op == "-" && pos > 1) ? (child_prec <= my_prec) : (child_prec < my_prec)
            push!(parts, needs_wrap ? "(" * child_latex * ")" : child_latex)
        end
        return join(parts, joiner)
    end
    if is_compare_expr(expr)
        op = String(expr[:op])
        lhs = expr_to_latex(expr[:lhs], set_map, param_map, env_latex)
        rhs = expr_to_latex(expr[:rhs], set_map, param_map, env_latex)
        if op == "<="
            return lhs * " \\leq " * rhs
        elseif op == ">="
            return lhs * " \\geq " * rhs
        else
            return lhs * " = " * rhs
        end
    end

    error("Unsupported expression node")
end

function julia_string_literal(s::String)
    return repr(s)
end

function julia_literal(x)
    if x isa Nothing
        return "nothing"
    end
    if x isa Bool
        return x ? "true" : "false"
    end
    if x isa Integer
        return string(Int(x))
    end
    if x isa AbstractFloat
        return string(float(x))
    end
    if x isa AbstractString
        return julia_string_literal(String(x))
    end
    if x isa Dict
        keys_sorted = sort(collect(keys(x)); by=k -> string(k))
        parts = String[]
        for k in keys_sorted
            push!(parts, string(julia_literal(k), " => ", julia_literal(x[k])))
        end
        return "Dict(" * join(parts, ", ") * ")"
    end
    if x isa AbstractVector
        return "[" * join([julia_literal(v) for v in x], ", ") * "]"
    end
    return julia_string_literal(string(x))
end

function idx_item_to_julia(item, env_julia::AbstractDict{String, <:Any})
    if item isa Symbol
        return String(item)
    end
    if item isa AbstractString && haskey(env_julia, String(item))
        return string(env_julia[String(item)])
    end
    return julia_literal(item)
end

function param_access(base::String, idxs::Vector{Any}, env_julia::AbstractDict{String, <:Any})
    if isempty(idxs)
        return base
    end
    acc = base
    for it in idxs
        acc *= "[" * idx_item_to_julia(it, env_julia) * "]"
    end
    return acc
end

function var_access(base::String, idxs::Vector{Any}, env_julia::AbstractDict{String, <:Any})
    if isempty(idxs)
        return base
    end
    # JuMP containers support multi-index access with comma-separated indices.
    args = join([idx_item_to_julia(it, env_julia) for it in idxs], ", ")
    return base * "[" * args * "]"
end

function pick_index_sym(sym::String, used::Set{String})
    if is_valid_ident(sym) && !(sym in used)
        push!(used, sym)
        return sym
    end
    n = 1
    while true
        cand = string("i", n)
        if !(cand in used)
            push!(used, cand)
            return cand
        end
        n += 1
    end
end

struct CodeFrag
    code::String
    prec::Int
end

const PREC_CMP = 10
const PREC_ADD = 20
const PREC_MUL = 30
const PREC_UNARY = 40
const PREC_ATOM = 50

function _startswith_minus(s::String)
    t = strip(s)
    return !isempty(t) && first(t) == '-'
end

function _maybe_parens(f::CodeFrag, need::Bool)
    return need ? "(" * f.code * ")" : f.code
end

function sum_to_julia(specs::Vector{Any}, spec_i::Int, body, set_map::Dict{String, String}, env_julia::AbstractDict{String, <:Any}, used_syms::Set{String}, recurse::Function)
    if spec_i > length(specs)
        return recurse(body, env_julia)
    end

    spec = specs[spec_i]
    ir_sym = String(spec[:sym])
    setname = String(spec[:set])
    out_sym = pick_index_sym(ir_sym, used_syms)
    env2 = copy(env_julia)
    env2[ir_sym] = Symbol(out_sym)
    inner = sum_to_julia(specs, spec_i + 1, body, set_map, env2, used_syms, recurse)
    set_ident = get(set_map, setname, string("set_", sanitize_ident(setname)))
    return CodeFrag("sum(" * inner.code * " for " * out_sym * " in " * set_ident * ")", PREC_ATOM)
end

function expr_to_julia(expr, set_map::Dict{String, String}, env_julia::AbstractDict{String, <:Any}, used_syms::Set{String}; param_ident::Function=nothing)
    frag = transform_expr(
        expr,
        env_julia;
        on_const=(value, _node, _env) -> CodeFrag(julia_literal(to_float(value)), PREC_ATOM),
        on_param=function(pname, idx, _node, cur_env)
            base = isnothing(param_ident) ? sanitize_ident(pname) : param_ident(pname)
            return CodeFrag(param_access(base, idx, cur_env), PREC_ATOM)
        end,
        on_var=(vname, idx, _node, cur_env) -> CodeFrag(var_access(vname, idx, cur_env), PREC_ATOM),
        on_unary=function(arg, _node, _env)
            need = (arg.prec < PREC_UNARY) || _startswith_minus(arg.code)
            return CodeFrag("-" * _maybe_parens(arg, need), PREC_UNARY)
        end,
        on_binary=function(op, vals, _node, _env)
            if op == "+"
                parts = [_maybe_parens(v, v.prec < PREC_ADD) for v in vals]
                return CodeFrag(join(parts, " + "), PREC_ADD)
            elseif op == "-"
                if isempty(vals)
                    return CodeFrag("0.0", PREC_ATOM)
                end
                parts = String[]
                push!(parts, _maybe_parens(vals[1], vals[1].prec < PREC_ADD))
                for v in vals[2:end]
                    need = (v.prec <= PREC_ADD) || _startswith_minus(v.code)
                    push!(parts, _maybe_parens(v, need))
                end
                return CodeFrag(join(parts, " - "), PREC_ADD)
            elseif op == "*"
                parts = [_maybe_parens(v, v.prec < PREC_MUL) for v in vals]
                return CodeFrag(join(parts, " * "), PREC_MUL)
            elseif op == "/"
                if length(vals) != 2
                    parts = [_maybe_parens(v, true) for v in vals]
                    return CodeFrag(join(parts, " / "), PREC_MUL)
                end
                a = vals[1]
                b = vals[2]
                left = _maybe_parens(a, a.prec < PREC_MUL)
                right = _maybe_parens(b, (b.prec <= PREC_MUL) || _startswith_minus(b.code))
                return CodeFrag(left * " / " * right, PREC_MUL)
            end
            parts = [_maybe_parens(v, true) for v in vals]
            return CodeFrag(join(parts, " " * op * " "), 0)
        end,
        on_sum=function(specs, body, cur_env, recurse, _node)
            return sum_to_julia(specs, 1, body, set_map, cur_env, used_syms, recurse)
        end,
        on_compare=(op, lhs, rhs, _node, _env) -> CodeFrag(lhs.code * " " * op * " " * rhs.code, PREC_CMP)
    )
    return frag.code
end

function var_bounds_and_type(v)
    domain = String(get_obj(v, :domain, "Reals"))
    if !haskey(v, :vartype)
        vname = haskey(v, :name) ? String(v[:name]) : "(unnamed)"
        error("Variable '$vname' must set vartype explicitly (Continuous, Integer, or Binary)")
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

    return lb, ub, integer, binary
end

function var_domain_latex(v)
    vname = String(v[:name])
    idx_sets_any = get_obj(v, :index, [])
    idx_sets = String[String(x) for x in idx_sets_any if x isa AbstractString]
    lb, ub, integer, binary = var_bounds_and_type(v)

    v_base, v_name_sub = latex_symbol_parts(vname)
    sub_parts = String[]
    !isnothing(v_name_sub) && push!(sub_parts, v_name_sub)

    forall = ""
    if !isempty(idx_sets)
        idx_syms = index_symbols_for_sets(idx_sets)
        append!(sub_parts, idx_syms)
        fparts = [idx_syms[d] * " \\in " * latex_set(sname) for (d, sname) in enumerate(idx_sets)]
        forall = ", \\quad \\forall " * join(fparts, ", ")
    end

    v_sub = isempty(sub_parts) ? "" : "_{" * join(sub_parts, ",") * "}"
    v_tex = v_base * v_sub

    # Binary shorthand
    binary && return v_tex * " \\in \\{0, 1\\}" * forall

    # Integer nonneg shorthand
    if integer && lb == 0.0 && ub == Inf
        return v_tex * " \\in \\mathbb{Z}_{\\geq 0}" * forall
    end

    parts = String[]
    integer && push!(parts, v_tex * " \\in \\mathbb{Z}")

    if lb != -Inf && ub != Inf
        push!(parts, string(lb) * " \\leq " * v_tex * " \\leq " * string(ub))
    elseif lb != -Inf
        push!(parts, v_tex * " \\geq " * string(lb))
    elseif ub != Inf
        push!(parts, v_tex * " \\leq " * string(ub))
    end

    isempty(parts) && return ""
    return join(parts, ", \\; ") * forall
end

function quantifier_clause(forall_specs::Vector{Tuple{String, String}})
    if isempty(forall_specs)
        return ""
    end
    parts = [latex_symbol(sym) * " \\in " * latex_set(setname) for (sym, setname) in forall_specs]
    return ", \\quad \\forall " * join(parts, ", ")
end

function parse_constraint_expr_for_export(expr)
    try
        cmp, specs = parse_quantified_constraint(expr)
        return (expr_ast=cmp, forall_specs=specs)
    catch
        return nothing
    end
end

function build_constraint_entries(ir, cons_raw)
    entries = Vector{NamedTuple{(:name, :expr_ast, :meaning, :forall_specs), Tuple{String, Any, String, Vector{Tuple{String, String}}}}}()
    if !(cons_raw isa AbstractVector)
        return entries
    end
    for c in cons_raw
        cname = String(c[:name])
        meaning = get_obj(c, :meaning, "")
        parsed_expr = parse_constraint_expr_for_export(c[:expr_ast])
        if isnothing(parsed_expr)
            push!(entries, (name=cname, expr_ast=c[:expr_ast], meaning=String(meaning), forall_specs=Tuple{String, String}[]))
        else
            push!(entries, (name=cname, expr_ast=parsed_expr.expr_ast, meaning=String(meaning), forall_specs=parsed_expr.forall_specs))
        end
    end

    return entries
end

function render_markdown(ir, set_map::Dict{String, String}, param_map::Dict{String, String})
    lines = String[]

    push!(lines, "# Optimization Model")
    push!(lines, "")

    # Keep a copy of the original user question/problem statement.
    # Render it as Markdown (not a code block) so tables remain readable.
    q_any = get_obj(ir, :question, "")
    q = q_any isa AbstractString ? String(q_any) : ""

    push!(lines, "## Question")
    if !isempty(strip(q))
        q_norm = replace(q, "\r\n" => "\n")
        q_norm = replace(q_norm, "\r" => "\n")
        for ln0 in split(q_norm, '\n'; keepempty=true)
            ln = ln0

            # Demote headings so the question does not introduce new top-level sections.
            m = match(r"^(#{1,6})\s+(.*)$", ln)
            if !isnothing(m)
                level = length(m.captures[1])
                new_level = max(3, min(6, level + 1))
                ln = repeat("#", new_level) * " " * String(m.captures[2])
            end

            # Avoid accidental collisions with the results block markers.
            if ln == "<!-- OPTLLM_RESULTS_BEGIN -->"
                ln = "<!-- OPTLLM_RESULTS_BEGIN (in question) -->"
            elseif ln == "<!-- OPTLLM_RESULTS_END -->"
                ln = "<!-- OPTLLM_RESULTS_END (in question) -->"
            end

            push!(lines, ln)
        end
    else
        push!(lines, "- (none)")
    end
    push!(lines, "")

    push!(lines, "## Model")
    push!(lines, "")

    # Sets
    push!(lines, "### Sets")
    push!(lines, "This section defines index sets used in the model.")
    sets = get_obj(ir, :sets, Dict())
    if sets isa JSON3.Object
        for k in sort(String.(collect(keys(sets))))
            def = sets[Symbol(k)]
            desc = get_obj(def, :description, "")
            elems = get_obj(def, :elements, [])
            set_tex = latex_set(k)
            extra = isempty(desc) ? "" : ": " * String(desc)
            push!(lines, "- \$" * set_tex * "\$" * extra * " (" * string(length(elems)) * " elements)")
        end
    else
        push!(lines, "- (none)")
    end
    push!(lines, "")

    # Parameters
    push!(lines, "### Parameters")
    push!(lines, "This section lists model parameters and their meanings.")
    params = get_obj(ir, :parameters, Dict())
    if params isa JSON3.Object
        for pname in sort(String.(collect(keys(params))))
            pdef = params[Symbol(pname)]
            idx_sets_any = get_obj(pdef, :index, [])
            idx_sets = String[String(x) for x in idx_sets_any if x isa AbstractString]
            unit = get_obj(pdef, :unit, "")
            desc = get_obj(pdef, :description, "")
            p_base, p_name_sub = latex_symbol_parts(pname)
            sub_parts = String[]
            !isnothing(p_name_sub) && push!(sub_parts, p_name_sub)
            dom_part = ""
            if !isempty(idx_sets)
                idx_syms = index_symbols_for_sets(idx_sets)
                for s in idx_syms
                    push!(sub_parts, s)
                end
                dom_parts = String[]
                for (d, sname) in enumerate(idx_sets)
                    push!(dom_parts, idx_syms[d] * " \\in " * latex_set(sname))
                end
                dom_tex = join(dom_parts, ", ")
                dom_part = " for \$" * dom_tex * "\$"
            end
            subscript = isempty(sub_parts) ? "" : "_{" * join(sub_parts, ",") * "}"
            desc_str = isempty(desc) ? "" : String(desc)
            unit_str = isempty(unit) ? "" : " [" * String(unit) * "]"
            meta = isempty(desc_str) ? unit_str : ": " * desc_str * unit_str
            push!(lines, "- \$" * p_base * subscript * "\$" * dom_part * meta)
        end
    else
        push!(lines, "- (none)")
    end
    push!(lines, "")

    # Variables
    push!(lines, "### Variables")
    push!(lines, "This section defines the decision variables.")
    vars = get_obj(ir, :variables, [])
    if vars isa AbstractVector
        for v in vars
            vname = String(v[:name])
            idx_sets_any = get_obj(v, :index, [])
            idx_sets = String[String(x) for x in idx_sets_any if x isa AbstractString]
            lb, ub, integer, binary = var_bounds_and_type(v)
            domain_parts = String[]
            if lb != -Inf
                push!(domain_parts, "\\geq " * string(lb))
            end
            if ub != Inf
                push!(domain_parts, "\\leq " * string(ub))
            end
            typ = binary ? "binary" : (integer ? "integer" : "continuous")
            desc = get_obj(v, :description, "")
            v_base, v_name_sub = latex_symbol_parts(vname)
            bound_part = ""
            if !isempty(domain_parts)
                bound_part = ", " * join(["\$" * p * "\$" for p in domain_parts], ", ")
            end
            v_sub_parts = String[]
            !isnothing(v_name_sub) && push!(v_sub_parts, v_name_sub)
            dom_part = ""
            if !isempty(idx_sets)
                idx_syms = index_symbols_for_sets(idx_sets)
                for s in idx_syms
                    push!(v_sub_parts, s)
                end
                dom_parts = String[]
                for (d, sname) in enumerate(idx_sets)
                    push!(dom_parts, idx_syms[d] * " \\in " * latex_set(sname))
                end
                dom_tex = join(dom_parts, ", ")
                dom_part = " for \$" * dom_tex * "\$"
            end
            v_subscript = isempty(v_sub_parts) ? "" : "_{" * join(v_sub_parts, ",") * "}"
            extra = " (" * typ * bound_part * ")"
            meta = isempty(desc) ? "" : ": " * String(desc)
            push!(lines, "- \$" * v_base * v_subscript * "\$" * extra * dom_part * meta)
        end
    else
        push!(lines, "- (none)")
    end
    push!(lines, "")

    # Constraints
    push!(lines, "### Constraints")
    push!(lines, "This section lists all constraints.")
    cons_raw = get_obj(ir, :constraints, [])
    cons = build_constraint_entries(ir, cons_raw)
    if !isempty(cons)
        for (i, c) in enumerate(cons)
            cname = c.name
            tex = expr_to_latex(c.expr_ast, set_map, param_map, Dict{String, String}())
            tex *= quantifier_clause(c.forall_specs)
            extra = isempty(c.meaning) ? "" : " - " * c.meaning
            push!(lines, string(i, ". ", cname, ": \$", tex, "\$", extra))
        end
    else
        push!(lines, "1. (none)")
    end
    push!(lines, "")

    # Objective
    push!(lines, "### Objective Function")
    sense = String(ir[:sense])
    push!(lines, "This section defines the objective to be optimized.")
    obj_tex = expr_to_latex(ir[:objective][:expr_ast], set_map, param_map, Dict{String, String}())
    obj_meaning = get_obj(ir[:objective], :meaning, "")
    if sense == "min"
        push!(lines, "- Minimize: \$" * obj_tex * "\$")
    else
        push!(lines, "- Maximize: \$" * obj_tex * "\$")
    end
    if !isempty(obj_meaning)
        push!(lines, "- Meaning: " * String(obj_meaning))
    end
    push!(lines, "")

    # Formulation
    push!(lines, "### Formulation")
    push!(lines, "This section provides the full model in compact form.")
    model_lines = String[]
    push!(model_lines, sense == "min" ? "\\min \\quad " * obj_tex : "\\max \\quad " * obj_tex)
    if !isempty(cons)
        first_c = true
        for c in cons
            c_tex = expr_to_latex(c.expr_ast, set_map, param_map, Dict{String, String}())
            c_tex *= quantifier_clause(c.forall_specs)
            if first_c
                push!(model_lines, "\\mathrm{s.t.}\\quad " * c_tex)
                first_c = false
            else
                push!(model_lines, "\\quad " * c_tex)
            end
        end
    end
    # Variable domain lines
    if vars isa AbstractVector
        for v in vars
            dom_line = var_domain_latex(v)
            if !isempty(dom_line)
                push!(model_lines, "\\quad " * dom_line)
            end
        end
    end
    push!(lines, "\$\$")
    for (j, ml) in enumerate(model_lines)
        tail = j < length(model_lines) ? " \\\\" : ""
        push!(lines, ml * tail)
    end
    push!(lines, "\$\$")
    push!(lines, "")

    # Assumptions
    push!(lines, "### Assumptions (confirm / edit)")
    push!(lines, "This section lists assumptions and open questions to confirm.")
    assumptions = get_obj(ir, :assumptions, [])
    if assumptions isa AbstractVector && !isempty(assumptions)
        for a in assumptions
            push!(lines, "- [ ] " * String(a))
        end
    end
    missing = get_obj(ir, :missing_info, [])
    if missing isa AbstractVector && !isempty(missing)
        for m in missing
            q = get_obj(m, :question, "")
            if !isempty(q)
                push!(lines, "- [ ] " * String(q))
            end
        end
    end
    if (assumptions isa AbstractVector && isempty(assumptions)) && (missing isa AbstractVector && isempty(missing))
        push!(lines, "- [ ] (none)")
    end
    push!(lines, "")

    push!(lines, "## Result")
    push!(lines, "")

    return join(lines, "\n")
end

function render_julia(ir, sets::Dict{String, Vector{Any}}, set_map::Dict{String, String}, param_map::Dict{String, String})
    # Build DEFAULT_DATA from IR (sets + parameters).
    function sanitize_comment(x)
        if !(x isa AbstractString)
            return ""
        end
        s = strip(String(x))
        if isempty(s)
            return ""
        end
        s = replace(s, "\r\n" => "\n")
        s = replace(s, "\r" => "\n")
        s = replace(s, "\n" => " ")
        return s
    end

    # Create a typed-ish data container (struct) so the exported model can use
    # `data.<field>` instead of `data["name"]`, without additional local aliases.
    used_fields = Set{String}()
    set_field_map = Dict{String, String}()
    param_field_map = Dict{String, String}()

    for sname in sort(collect(keys(sets)))
        base = sanitize_ident(sname)
        assign_unique!(set_field_map, used_fields, sname, base)
    end

    params = get_obj(ir, :parameters, Dict())
    if params isa JSON3.Object
        for pname in sort(String.(collect(keys(params))))
            base = sanitize_ident(pname)
            if base in used_fields
                base = string("param_", base)
            end
            assign_unique!(param_field_map, used_fields, pname, base)
        end
    end

    set_ref_map = Dict{String, String}()
    for sname in keys(set_field_map)
        set_ref_map[sname] = "data." * set_field_map[sname]
    end
    param_ref_map = Dict{String, String}()
    for pname in keys(param_field_map)
        param_ref_map[pname] = "data." * param_field_map[pname]
    end

    data_fields = Vector{NamedTuple{(:orig, :field, :value, :comment), Tuple{String, String, String, String}}}()
    set_defs = get_obj(ir, :sets, Dict())
    for sname in sort(collect(keys(sets)))
        desc = ""
        if set_defs isa JSON3.Object && haskey(set_defs, Symbol(sname))
            sdef = set_defs[Symbol(sname)]
            desc = sanitize_comment(get_obj(sdef, :description, ""))
        end
        field = get(set_field_map, sname, sanitize_ident(sname))
        push!(data_fields, (orig=sname, field=field, value=julia_literal(sets[sname]), comment=desc))
    end

    if params isa JSON3.Object
        for pname in sort(String.(collect(keys(params))))
            pdef = params[Symbol(pname)]
            idx_sets_any = get_obj(pdef, :index, [])
            idx_sets = String[String(x) for x in idx_sets_any if x isa AbstractString]
            vals = get_obj(pdef, :values, nothing)
            converted = convert_param_values(vals, idx_sets, sets)
            desc = sanitize_comment(get_obj(pdef, :description, ""))
            field = get(param_field_map, pname, sanitize_ident(pname))
            push!(data_fields, (orig=pname, field=field, value=julia_literal(converted), comment=desc))
        end
    end

    sense = String(ir[:sense])
    obj_expr = ir[:objective][:expr_ast]
    used_syms = Set{String}()
    env_julia = Dict{String, Any}()

    # Helper for mapping parameter names to `data.<field>` references.
    function pident(pname::String)
        return get(param_ref_map, pname, string("data.", sanitize_ident(pname)))
    end

    obj_code = expr_to_julia(obj_expr, set_ref_map, env_julia, used_syms; param_ident=pident)
    cons_raw = get_obj(ir, :constraints, [])
    cons = build_constraint_entries(ir, cons_raw)

    lines = String[]
    push!(lines, "using JuMP")
    push!(lines, "using HiGHS")
    push!(lines, "import MathOptInterface as MOI")
    push!(lines, "")

    push!(lines, "struct ModelData")
    for df in data_fields
        cmt = df.comment
        line = "    " * df.field * "::Any"
        if !isempty(cmt)
            line *= " # " * cmt
        end
        push!(lines, line)
    end
    push!(lines, "end")
    push!(lines, "")

    push!(lines, "const DEFAULT_DATA = ModelData(")
    for (i, df) in enumerate(data_fields)
        tail = i < length(data_fields) ? "," : ""
        cmt = df.comment
        label = df.orig
        arg_line = "    " * df.value * tail
        if !isempty(cmt)
            arg_line *= " # " * label * ": " * cmt
        else
            arg_line *= " # " * label
        end
        push!(lines, arg_line)
    end
    push!(lines, ")")
    push!(lines, "")

    push!(lines, "function build_model(data::ModelData=DEFAULT_DATA)")
    push!(lines, "    model = Model(HiGHS.Optimizer)")
    push!(lines, "    set_silent(model)")
    push!(lines, "")

    # Variables
    var_defs = get_obj(ir, :variables, [])
    if var_defs isa AbstractVector
        for v in var_defs
            vname = String(v[:name])
            idx_sets_any = get_obj(v, :index, [])
            idx_sets = String[String(x) for x in idx_sets_any if x isa AbstractString]
            lb, ub, integer, binary = var_bounds_and_type(v)

            idx_part = ""
            if !isempty(idx_sets)
                idx_idents = [get(set_ref_map, s, string("data.", sanitize_ident(s))) for s in idx_sets]
                idx_part = "[" * join(idx_idents, ", ") * "]"
            end

            bound_part = ""
            if lb != -Inf && ub != Inf
                bound_part = string(lb) * " <= " * vname * idx_part * " <= " * string(ub)
            elseif lb != -Inf
                bound_part = vname * idx_part * " >= " * string(lb)
            elseif ub != Inf
                bound_part = vname * idx_part * " <= " * string(ub)
            else
                bound_part = vname * idx_part
            end

            type_part = binary ? ", Bin" : (integer ? ", Int" : "")
            desc = sanitize_comment(get_obj(v, :description, ""))
            line = "    @variable(model, " * bound_part * type_part * ")"
            if !isempty(desc)
                line *= " # " * desc
            end
            push!(lines, line)
        end
        push!(lines, "")
    end

    # Objective
    obj_meaning = sanitize_comment(get_obj(ir[:objective], :meaning, ""))
    line = sense == "min" ? "    @objective(model, Min, " * obj_code * ")" : "    @objective(model, Max, " * obj_code * ")"
    if !isempty(obj_meaning)
        line *= " # " * obj_meaning
    end
    push!(lines, line)
    push!(lines, "")

    # Constraints
    for c in cons
        cname = c.name
        e = c.expr_ast
        if !(e isa JSON3.Object) || !haskey(e, :op)
            error("Constraint expr_ast must be an object")
        end

        # Use named constraints (JuMP macro form) instead of a Dict.
        c_ident = sanitize_ident(cname)
        c_meaning = sanitize_comment(c.meaning)

        forall_specs = c.forall_specs
        if isempty(forall_specs)
            c_code = expr_to_julia(e, set_ref_map, Dict{String, Any}(), Set{String}(); param_ident=pident)
            line = "    @constraint(model, " * c_ident * ", " * c_code * ")"
            if !isempty(c_meaning)
                line *= " # " * c_meaning
            end
            push!(lines, line)
            continue
        end

        # Build JuMP indexed-constraint clause, e.g. [j in J, i in I].
        env_forall = Dict{String, Any}()
        used_forall = Set{String}()
        iter_parts = String[]
        for (ir_sym, setname) in forall_specs
            base_sym = is_valid_ident(ir_sym) ? ir_sym : base_symbol_for_set(setname)
            out_sym = base_sym
            n = 2
            while out_sym in used_forall
                out_sym = string(base_sym, "_", n)
                n += 1
            end
            push!(used_forall, out_sym)
            env_forall[ir_sym] = Symbol(out_sym)
            set_ident = get(set_ref_map, setname, string("data.", sanitize_ident(setname)))
            push!(iter_parts, out_sym * " in " * set_ident)
        end
        c_code = expr_to_julia(e, set_ref_map, env_forall, copy(used_forall); param_ident=pident)
        line = "    @constraint(model, " * c_ident * "[" * join(iter_parts, ", ") * "], " * c_code * ")"
        if !isempty(c_meaning)
            line *= " # " * c_meaning
        end
        push!(lines, line)
    end
    push!(lines, "")

    push!(lines, "    return model")
    push!(lines, "end")
    push!(lines, "")

    # Solve + extract outside build_model
    push!(lines, "if abspath(PROGRAM_FILE) == @__FILE__")
    push!(lines, "    data = DEFAULT_DATA")
    push!(lines, "    model = build_model(data)")
    push!(lines, "    optimize!(model)")
    push!(lines, "")
    push!(lines, "    ts = string(termination_status(model))")
    push!(lines, "    obj = has_values(model) ? objective_value(model) : nothing")
    push!(lines, "")
    push!(lines, "    vars_out = Dict{String, Any}()")
    push!(lines, "    if has_values(model)")

    if var_defs isa AbstractVector
        for v in var_defs
            vname = String(v[:name])
            push!(lines, "        " * vname * " = model[:" * vname * "]")
        end

        for v in var_defs
            vname = String(v[:name])
            idx_sets_any = get_obj(v, :index, [])
            idx_sets = String[String(x) for x in idx_sets_any if x isa AbstractString]
            if isempty(idx_sets)
                push!(lines, "        vars_out[" * julia_literal(vname) * "] = value(" * vname * ")")
            else
                idx_syms = ["i" * string(d) for d in 1:length(idx_sets)]
                idx_sets_id = [get(set_ref_map, s, string("data.", sanitize_ident(s))) for s in idx_sets]
                loop_clause = join([idx_syms[d] * " in " * idx_sets_id[d] for d in 1:length(idx_sets)], ", ")
                key_parts = String[]
                push!(key_parts, julia_literal(vname * "["))
                for d in 1:length(idx_syms)
                    if d > 1
                        push!(key_parts, julia_literal(","))
                    end
                    push!(key_parts, idx_syms[d])
                end
                push!(key_parts, julia_literal("]"))
                key_expr = "string(" * join(key_parts, ", ") * ")"
                idx_expr = join(idx_syms, ", ")
                push!(lines, "        for " * loop_clause)
                push!(lines, "            vars_out[" * key_expr * "] = value(" * vname * "[" * idx_expr * "]) ")
                push!(lines, "        end")
            end
        end
    end

    push!(lines, "    end")
    push!(lines, "")

    push!(lines, "    result = Dict{String, Any}(")
    push!(lines, "        \"termination_status\" => ts,")
    push!(lines, "        \"objective_value\" => obj,")
    push!(lines, "        \"variables\" => vars_out,")
    push!(lines, "    )")
    push!(lines, "    println(result)")
    push!(lines, "end")
    push!(lines, "")

    return join(lines, "\n")
end

function main()
    md_output, jl_output = parse_args()

    base_dir = abspath(pwd())
    md_output = resolve_safe_output_path(md_output, base_dir)
    jl_output = resolve_safe_output_path(jl_output, base_dir)

    ir = read_ir_from_stdin()
    validate_ir_for_export(ir)
    sets = collect_sets(ir)
    set_map, param_map = build_name_maps(ir)

    md = render_markdown(ir, set_map, param_map)
    jl = render_julia(ir, sets, set_map, param_map)

    mkpath(dirname(md_output))
    mkpath(dirname(jl_output))
    write(md_output, md)
    write(jl_output, jl)
    println("OK")
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
