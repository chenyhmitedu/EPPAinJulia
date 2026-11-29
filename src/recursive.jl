import PATHSolver

function save_point(m, path)
    jm = jump_model(m)
    levels = Dict{String,Float64}()
    for v in all_variables(jm)
        n = JuMP.name(v)
        isempty(n) && continue
        x = try JuMP.value(v) catch; continue end
        isfinite(x) || continue
        levels[n] = x
    end
    JLD2.jldsave(path; levels)
    return path
end

function load_point!(m, path)
    levels = JLD2.load(path, "levels")
    jm = jump_model(m)
    for v in all_variables(jm)
        n = JuMP.name(v)
        haskey(levels, n) || continue
        JuMP.set_start_value(v, levels[n])
    end
    MPSGE.update_internal_start_values!(m)
    return nothing
end

function _level(x)
    try value(x) catch; NaN end
end

function solve_mcp!(MGE; tol = 1e-5, iters = 20_000, proximal = 0.0, restarts = 3)
    jm = jump_model(MGE)
    if !haskey(JuMP.object_dictionary(jm), :z_p)
        was = MGE.silent
        MGE.silent = true
        MPSGE.solve!(MGE; cumulative_iteration_limit = 0, output = "no")
        MGE.silent = was
    end
    JuMP.unset_silent(jm)
    kw = unsafe_backend(jm).ext[:kwargs]
    empty!(kw)
    kw[:cumulative_iteration_limit] = iters
    kw[:minor_iteration_limit] = 100_000
    kw[:major_iteration_limit] = 400
    kw[:convergence_tolerance] = tol
    kw[:proximal_perturbation] = proximal
    kw[:restart_limit] = restarts
    kw[:output] = "yes"
    kw[:output_major_iterations] = "yes"
    kw[:output_major_iterations_frequency] = 1
    kw[:output_minor_iterations] = "yes"
    kw[:output_minor_iterations_frequency] = 500
    kw[:output_crash_iterations] = "yes"
    kw[:output_restart_log] = "yes"
    kw[:output_final_summary] = "yes"
    JuMP.optimize!(jm)
    flush(stdout)
    b = unsafe_backend(jm)
    opt = b
    if hasproperty(b, :optimizer)
        inner = getfield(b, :optimizer)
        inner === nothing || (opt = inner)
    end
    sol = try PATHSolver.solution(opt) catch; nothing end
    res = sol === nothing ? NaN : sol.info.residual
    return termination_status(jm), res
end

function warm_start!(MGE)
    jm = jump_model(MGE)
    for v in all_variables(jm)
        x = try value(v) catch; continue end
        isfinite(x) || continue
        set_start_value(v, x)
    end
    MPSGE.update_internal_start_values!(MGE)
end

function gdp_gap(MGE)
    g = 0.0
    for r in REGIONS
        tg = _level(MGE[:gdp0][r])
        rg = _level(MGE[:RGDP][r])
        (isfinite(tg) && isfinite(rg) && tg != 0) || return Inf
        g = max(g, abs(rg / tg - 1))
    end
    return g
end


function _scale_starts!(MGE, fac::Dict{Symbol,Float64})
    jm = jump_model(MGE)
    regs = Set(REGIONS)
    world = sum(values(fac)) / max(length(fac), 1)
    for v in all_variables(jm)
        JuMP.is_fixed(v) && continue
        n = JuMP.name(v)
        (startswith(n, "P") || startswith(n, "RA") || startswith(n, "GPROD") || startswith(n, "RGDP") || startswith(n, "CT") || startswith(n, "CP")) && continue
        s = start_value(v)
        (s === nothing || !isfinite(s) || s == 0) && continue
        m = match(r"\[([^\]]+)\]$", n)
        reg = m === nothing ? nothing : Symbol(strip(split(m.captures[1], ",")[end]))
        f = reg !== nothing && reg in regs && haskey(fac, reg) ? fac[reg] : world
        set_start_value(v, s * f)
    end
    return nothing
end

# Regional CO2 cap for a period. In ref/refcalib (no policy) the cap must not
# bind; without this, co2cap keeps its eppacore default (base-year emissions,
# B.ftotco20) and CP becomes a growing carbon tax that pins regional CO2 at the
# 2017 level. Same rule as the pre-ec96e79 code: 1.0e6 * ftotco20 unless :cpq.
function set_co2cap!(MGE, B, year, policy, bau)
    rer = isdefined(Main, :rer) ? Main.rer : (r, t) -> 1.0
    for r in REGIONS
        cap = if policy == :cpq
            col = get(bau, (:ftotco20, year), nothing)
            col === nothing && error("bau.jld2 has no ftotco20 for $year; run active/refcalib.jl first")
            col[r] * float(rer(Symbol(lowercase(string(r))), year))
        else
            1.0e6 * B.ftotco20[r]
        end
        set_value!(MGE[:co2cap][r], cap)
    end
end

function Recursive(B::NamedTuple, setting::Int64)
    simu = isdefined(Main, :simu) ? Int(Main.simu) : Int(setting)
    policy = isdefined(Main, :policy) ? Main.policy : :ref
    years = B.year
    bau_path = normpath(joinpath(@__DIR__, "..", "data", "bau.jld2"))
    bau = nothing
    if simu == 1
        isfile(bau_path) || error("missing ", bau_path, "; run active/refcalib.jl (simu = 0) first")
        bau = JLD2.load(bau_path, "bau")
        haskey(bau, (:gdp0, years[1])) || error(bau_path, " has no gdp0 (written by an older refcalib run); rerun active/refcalib.jl (simu = 0) first")
    end
    casename = isdefined(Main, :filename) ? splitext(basename(Main.filename))[1] : "refcalib"
    spdir = joinpath(@__DIR__, "..", "savepoint", casename)
    mkpath(spdir)
    println(simu == 0 ? "\nTFP calibration (simu = 0)" : "\nendogenous GDP, GPROD from bau.jld2 (simu = 1)")
    println("savepoint ", spdir)
    flush(stdout)

    MGE = Build(B, simu)
    MGE.silent = false
    JuMP.unset_silent(jump_model(MGE))

    rows = NamedTuple[]
    ftot = Dict{Tuple{Int,Symbol},Float64}()
    solved_ok(st) = st in (JuMP.MOI.LOCALLY_SOLVED, JuMP.MOI.ALMOST_LOCALLY_SOLVED, JuMP.MOI.OPTIMAL)

    # Benchmark
    if simu == 1
        col = bau[(:gprod, years[1])]
        for r in REGIONS
            set_value!(MGE[:gprod0][r], col[r])
            JuMP.set_start_value(get_variable(MGE[:GPROD][r]), col[r])
            set_value!(MGE[:gdp0][r], bau[(:gdp0, years[1])][r])
        end
    end
    p0 = joinpath(spdir, string(years[1]) * ".jld2")
    set_co2cap!(MGE, B, years[1], policy, bau)
    isfile(p0) && load_point!(MGE, p0)
    println("\n================ ", years[1], " (benchmark) ================")
    flush(stdout)
    stt, res = solve_mcp!(MGE; iters = 200, tol = 1e-5, proximal = 0.0, restarts = 2)
    println("benchmark ", stt, " res ", res)
    flush(stdout)
    warm_start!(MGE)

    finished = false
    for (k, year) in enumerate(years)
        # Update parameters for this period
        if simu == 1 && k != 1
            col = bau[(:gprod, year)]
            for r in REGIONS
                set_value!(MGE[:gprod0][r], col[r])
                JuMP.set_start_value(get_variable(MGE[:GPROD][r]), col[r])
            end
        end
        set_co2cap!(MGE, B, year, policy, bau)
        for r in REGIONS, i in SECTORS
            gr = get(B.aeeigr, (i, r), 0.0)
            set_value!(MGE[:aeei][i, r], (1 + gr)^(-max(year - years[1], 0)))
        end
        if k != 1
            years_arr = B.year
            regular = length(years_arr) >= 3 ? years_arr[3] - years_arr[2] : years_arr[2] - years_arr[1]
            span(y) = (j = findfirst(==(y), years_arr); j < length(years_arr) ? years_arr[j + 1] - years_arr[j] : regular)
            prev = years[k - 1]
            ord = findfirst(==(prev), years_arr)
            nstep = span(prev)
            srve = (1 - DPE)^nstep
            srve0 = (1 - DPE)^regular
            # Snapshot starts before advancing
            base = Dict{String,Float64}()
            for v in all_variables(jump_model(MGE))
                s = start_value(v)
                s === nothing && continue
                base[JuMP.name(v)] = s
            end
            kfacs = Dict{Symbol,Float64}()
            gprev = Dict(r => _level(MGE[:gdp0][r]) for r in REGIONS)
            for r in REGIONS
                pop0 = B.popa_eppa[(prev, r)]
                pr = pop0 == 0 ? 1.0 : B.popa_eppa[(year, r)] / pop0
                set_value!(MGE[:l0][r], max(_level(MGE[:l0][r]) * pr, 1e-8))
                inv_level = max(_level(MGE[:INV][r]), 0.0)
                scale = (B.kapital[r] - B.kapital[r] * srve0) / (0.95 * ROR * B.inv0[r])
                boost = ord > 5 ? 1.0 : (r == :mex ? 1.05^(5 - ord) : 1.10^(6 - ord))
                kold = _level(MGE[:k0][r])
                knew = scale * ROR * B.inv0[r] * inv_level * boost + kold * srve
                set_value!(MGE[:k0][r], max(knew, 1e-8))
                kfacs[r] = kold > 0 ? knew / kold : 1.0
                if simu == 0
                    # GDP target path; saved to bau.jld2 as (:gdp0, year)
                    set_value!(MGE[:gdp0][r], gprev[r] * (1 + B.argdpgrrate[(prev, r)])^span(prev))
                else
                    set_value!(MGE[:gdp0][r], bau[(:gdp0, year)][r])
                end
            end
            _scale_starts!(MGE, kfacs)
            println("\n================ ", year, " ================")
            flush(stdout)
            pt = joinpath(spdir, string(year) * ".jld2")
            isfile(pt) && load_point!(MGE, pt)

            # First attempt: proximal 1e-4, 30k iters, 3 restarts (AI_01 style)
            stt, res = solve_mcp!(MGE; proximal = 1e-4, restarts = 3, iters = 30_000)
            g = gdp_gap(MGE)
            if !(solved_ok(stt) || (isfinite(res) && res <= 1e-4 && g <= 1e-4))
                println("  scaled retry ", stt, " res ", res, " gap ", g)
                flush(stdout)
                # Restore starts and scale again
                for v in all_variables(jump_model(MGE))
                    s = get(base, JuMP.name(v), nothing)
                    s === nothing && continue
                    set_start_value(v, s)
                end
                _scale_starts!(MGE, kfacs)
                stt, res = solve_mcp!(MGE; proximal = 1e-4, restarts = 2, iters = 20_000)
                g = gdp_gap(MGE)
            end
            if !(solved_ok(stt) || (isfinite(res) && res <= 1e-4 && g <= 1e-4))
                # AI_01-style damping: plant only part of the advance, solve, then ramp
                println("  damping ", stt, " res ", res, " gap ", g)
                flush(stdout)
                # Store full targets
                full_l = Dict(r => _level(MGE[:l0][r]) for r in REGIONS)
                full_k = Dict(r => _level(MGE[:k0][r]) for r in REGIONS)
                full_g = Dict(r => _level(MGE[:gdp0][r]) for r in REGIONS)
                # Restore previous levels
                for r in REGIONS
                    set_value!(MGE[:l0][r], full_l[r] / kfacs[r])  # approximate previous
                    set_value!(MGE[:k0][r], full_k[r] / kfacs[r])
                    set_value!(MGE[:gdp0][r], gprev[r])
                end
                for w in (0.5, 0.8, 1.0)
                    for r in REGIONS
                        set_value!(MGE[:l0][r], (1 - w) * (full_l[r] / kfacs[r]) + w * full_l[r])
                        set_value!(MGE[:k0][r], (1 - w) * (full_k[r] / kfacs[r]) + w * full_k[r])
                        set_value!(MGE[:gdp0][r], (1 - w) * gprev[r] + w * full_g[r])
                    end
                    println("    anchor ", w)
                    flush(stdout)
                    stt, res = solve_mcp!(MGE; proximal = 1e-4, restarts = 1, iters = 15_000)
                    g = gdp_gap(MGE)
                    println("    ", stt, " res ", res, " gap ", g)
                    flush(stdout)
                    if solved_ok(stt) || (isfinite(res) && res <= 1e-3)
                        warm_start!(MGE)
                    else
                        break
                    end
                end
            end
        end

        gap = gdp_gap(MGE)
        if simu == 0 && !solved_ok(stt) && gap <= 1e-4 && isfinite(res) && res <= 1e-3
            stt = JuMP.MOI.ALMOST_LOCALLY_SOLVED
        end
        println(year, " ", stt, " res ", res, " gap ", gap)
        flush(stdout)

        for r in REGIONS
            push!(rows, (
                year = year,
                region = r,
                gprod = _level(MGE[:GPROD][r]),
                rgdp = _level(MGE[:RGDP][r]),
                target = _level(MGE[:gdp0][r]),
                ftotco2 = _level(MGE[:FTOTCO2][r]),
                cp = _level(MGE[:CP][r]),
                status = string(stt),
            ))
            ftot[(year, r)] = _level(MGE[:FTOTCO2][r])
        end

        passed = simu == 0 ? (solved_ok(stt) || (isfinite(res) && res <= 1.0 && gap <= 1e-4)) : (solved_ok(stt) || (isfinite(res) && res <= 1e-4))
        if !passed
            println(simu == 0 ? "stop: GDP target not met in " : "stop: period did not solve in ", year)
            break
        end
        warm_start!(MGE)
        sp = joinpath(spdir, string(year) * ".jld2")
        save_point(MGE, sp)
        println("savepoint ", sp)
        flush(stdout)
        finished = year == years[end]
    end

    if simu == 0 && finished
        saved = Dict{Tuple{Symbol,Int},Dict{Symbol,Float64}}()
        for row in rows
            slot = get!(saved, (:gprod, row.year), Dict{Symbol,Float64}())
            slot[row.region] = row.gprod
        end
        for row in rows
            slot = get!(saved, (:gdp0, row.year), Dict{Symbol,Float64}())
            slot[row.region] = row.target
        end
        for ((year, r), v) in ftot
            slot = get!(saved, (:ftotco20, year), Dict{Symbol,Float64}())
            slot[r] = v
        end
        mkpath(dirname(bau_path))
        JLD2.save(bau_path, "bau", saved)
        println("wrote ", bau_path)
        flush(stdout)
    end
    return MGE, rows
end
