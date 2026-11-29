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

function Recursive(B::NamedTuple, setting::Int64)
    simu = isdefined(Main, :simu) ? Int(Main.simu) : Int(setting)
    policy = isdefined(Main, :policy) ? Main.policy : :ref
    years = B.year
    bau_path = normpath(joinpath(@__DIR__, "..", "data", "bau.jld2"))
    bau = nothing
    if simu == 1
        isfile(bau_path) || error("missing ", bau_path, "; run active/refcalib.jl (simu = 0) first")
        bau = JLD2.load(bau_path, "bau")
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
        end
    end
    p0 = joinpath(spdir, string(years[1]) * ".jld2")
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
        for r in REGIONS, i in SECTORS
            gr = get(B.aeeigr, (i, r), 0.0)
            set_value!(MGE[:aeei][i, r], (1 + gr)^(-max(year - years[1], 0)))
        end
        if k != 1
            # Advance GDP targets
            years_arr = B.year
            regular = length(years_arr) >= 3 ? years_arr[3] - years_arr[2] : years_arr[2] - years_arr[1]
            span(y) = (j = findfirst(==(y), years_arr); j < length(years_arr) ? years_arr[j + 1] - years_arr[j] : regular)
            prev = years[k - 1]
            for r in REGIONS
                grow = (1 + B.argdpgrrate[(prev, r)])^span(prev)
                Gn = _level(MGE[:gdp0][r]) * grow
                set_value!(MGE[:gdp0][r], Gn)
            end
            println("\n================ ", year, " ================")
            flush(stdout)
            pt = joinpath(spdir, string(year) * ".jld2")
            isfile(pt) && load_point!(MGE, pt)

            # Progressive solve: proximal on first attempt for non-benchmark
            prox = 1e-4
            stt, res = solve_mcp!(MGE; proximal = prox, restarts = 3, iters = 30_000)
            g = gdp_gap(MGE)
            if !(solved_ok(stt) || (isfinite(res) && res <= 1e-4 && g <= 1e-4))
                println("  retry ", stt, " res ", res, " gap ", g)
                flush(stdout)
                warm_start!(MGE)
                stt, res = solve_mcp!(MGE; proximal = 1e-3, restarts = 2, iters = 20_000)
                g = gdp_gap(MGE)
            end
            if !(solved_ok(stt) || (isfinite(res) && res <= 1e-4 && g <= 1e-4))
                println("  final ", stt, " res ", res, " gap ", g)
                flush(stdout)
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
