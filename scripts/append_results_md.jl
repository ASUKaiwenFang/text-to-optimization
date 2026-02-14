#!/usr/bin/env julia
using Pkg
if abspath(PROGRAM_FILE) == @__FILE__
    Pkg.activate(joinpath(@__DIR__, ".."))
end

using JSON3

# Import shared functions from module
if !@isdefined(ModelingIRSolver)
    include(joinpath(@__DIR__, "..", "src", "ModelingIRSolver.jl"))
end
using .ModelingIRSolver

function parse_args()
    md_path = joinpath("workspace", "model.md")

    i = 1
    while i <= length(ARGS)
        if ARGS[i] == "--md" && i < length(ARGS)
            md_path = ARGS[i + 1]
            i += 2
        else
            i += 1
        end
    end

    return md_path
end

function build_results_block(raw::String)
    res = JSON3.read(raw)

    ts = get_obj(res, :termination_status, "")
    obj = get_obj(res, :objective_value, nothing)
    solve_time = get_obj(res, :solve_time_sec, nothing)

    lines = String[]
    if !isempty(String(ts))
        push!(lines, "- termination_status: `" * String(ts) * "`")
    end
    if !isnothing(obj)
        push!(lines, "- objective_value: `" * string(obj) * "`")
    end
    if !isnothing(solve_time)
        push!(lines, "- solve_time_sec: `" * string(solve_time) * "`")
    end
    return join(lines, "\n")
end

function replace_or_append_results(md::String, block::String)
    section_heading = "## Result"
    section_content = isempty(strip(block)) ? section_heading : section_heading * "\n\n" * block

    h = findfirst(section_heading, md)
    if !isnothing(h)
        before = first(h) > 1 ? strip(md[1:first(h)-1]) : ""
        after_start = last(h) + 1
        next_h = findnext("\n## ", md, after_start)

        if isnothing(next_h)
            if isempty(before)
                return section_content * "\n"
            end
            return before * "\n\n" * section_content * "\n"
        end

        suffix = md[first(next_h)+1:end]
        if isempty(before)
            return section_content * "\n\n" * lstrip(suffix, ['\r', '\n'])
        end
        return before * "\n\n" * section_content * "\n\n" * lstrip(suffix, ['\r', '\n'])
    end

    # Append as a new section.
    base = chomp(md)
    if isempty(base)
        return section_content * "\n"
    end
    return base * "\n\n" * section_content * "\n"
end

function main()
    md_path = parse_args()
    md_path = resolve_safe_output_path(md_path, abspath(pwd()))
    if !isfile(md_path)
        println(stderr, "Missing markdown file: " * md_path)
        exit(1)
    end

    # Read result JSON from stdin
    raw = read(stdin, String)
    block = build_results_block(raw)
    md = read(md_path, String)
    out = replace_or_append_results(md, block)
    write(md_path, out)
    println("OK")
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
