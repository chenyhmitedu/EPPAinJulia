import PATHSolver

function save_point(m, path)

    levels = Dict{String,Float64}()                 # variable name => last solved level
    for v in all_variables(jump_model(m))
        n = JuMP.name(v)
        isempty(n) && continue
        x = try JuMP.value(v) catch; continue end   # skip variables without a value
        isfinite(x) && (levels[n] = x)
    end
    JLD2.jldsave(path; levels)
    return path

end

function load_point!(m, path)

    levels = JLD2.load(path, "levels")
    for v in all_variables(jump_model(m))
        n = JuMP.name(v)
        haskey(levels, n) && JuMP.set_start_value(v, levels[n])
    end
    MPSGE.update_internal_start_values!(m)          # nest unit-cost starts follow the prices
    return nothing

end

function Recursive(B::NamedTuple, setting::Int64)

    simu     = isdefined(Main, :simu) ? Int(Main.simu) : Int(setting)       # 0: TFP calibration (refcalib), 1: GPROD from bau.jld2
    policy   = isdefined(Main, :policy) ? Main.policy : :ref                # :cpq caps CO2 at bau ftotco20 * rer
    rer      = isdefined(Main, :rer) ? Main.rer : (r, t) -> 1.0
    casename = isdefined(Main, :filename) ? splitext(basename(Main.filename))[1] : "refcalib"
    years    = B.year

    bau_path = normpath(joinpath(@__DIR__, "..", "data", "bau.jld2"))
    bau      = nothing
    if simu == 1
        isfile(bau_path) || error("missing ", bau_path, "; run active/refcalib.jl (simu = 0) first")
        bau = JLD2.load(bau_path, "bau")
        haskey(bau, (:gdp0, years[1])) || error(bau_path, " has no gdp0 (written by an older refcalib run); rerun active/refcalib.jl (simu = 0) first")
    end
    spdir = joinpath(@__DIR__, "..", "savepoint", casename)
    mkpath(spdir)       # If spdir already exists as a directory, Julia continues without changing its contents.
    println(simu == 0 ? "\nTFP calibration (simu = 0)" : "\nendogenous GDP, GPROD from bau.jld2 (simu = 1)")
    println("savepoint ", spdir)
    flush(stdout)

    MGE = Build(B, simu)
    MGE.silent = false                              # Set verbosity at the MPSGE level
    jm  = jump_model(MGE)                           
    JuMP.unset_silent(jm)                           # Set verbosity on the underlying JuMP model.

    lv(x)    = try value(x) catch; NaN end          # level of a variable or parameter, NaN if none
    ok(st)   = st in (JuMP.MOI.LOCALLY_SOLVED, JuMP.MOI.ALMOST_LOCALLY_SOLVED, JuMP.MOI.OPTIMAL)
    gap()    = maximum(r -> (tg = lv(MGE[:gdp0][r]); rg = lv(MGE[:RGDP][r]);   # largest |RGDP / gdp0 - 1|
                   isfinite(tg) && isfinite(rg) && tg != 0 ? abs(rg / tg - 1) : Inf), REGIONS)
    starts() = Dict(JuMP.name(v) => s for v in all_variables(jm) for s in (start_value(v),) if s !== nothing)

    function warm!()                                # start := value, for every variable with a finite level
        for v in all_variables(jm)
            x = try value(v) catch; continue end
            isfinite(x) && set_start_value(v, x)
        end
        MPSGE.update_internal_start_values!(MGE)
    end

    function scale!(fac)                            # scale quantity starts by the regional capital growth
        world = sum(values(fac)) / max(length(fac), 1)
        for v in all_variables(jm)
            JuMP.is_fixed(v) && continue
            n = JuMP.name(v)
            any(p -> startswith(n, p), ("P", "RA", "GPROD", "RGDP", "CT", "CP")) && continue
            s = start_value(v)
            (s === nothing || !isfinite(s) || s == 0) && continue
            m = match(r"\[([^\]]+)\]$", n)
            reg = m === nothing ? nothing : Symbol(strip(split(m.captures[1], ",")[end]))
            set_start_value(v, s * (reg !== nothing && haskey(fac, reg) ? fac[reg] : world))
        end
    end

    function solve(; tol = 1e-5, iters = 20_000, prox = 0.0, restarts = 3)     # PATH with explicit options; returns (status, residual)
        if !haskey(JuMP.object_dictionary(jm), :z_p)  # let MPSGE build the MCP once
            MGE.silent = true
            MPSGE.solve!(MGE; cumulative_iteration_limit = 0, output = "no")
            MGE.silent = false
        end
        JuMP.unset_silent(jm)
        kw = unsafe_backend(jm).ext[:kwargs]
        empty!(kw)
        merge!(kw, Dict{Symbol,Any}(
            :cumulative_iteration_limit => iters, :minor_iteration_limit => 100_000, :major_iteration_limit => 400,
            :convergence_tolerance => tol, :proximal_perturbation => prox, :restart_limit => restarts,
            :output => "yes", :output_major_iterations => "yes", :output_major_iterations_frequency => 1,
            :output_minor_iterations => "yes", :output_minor_iterations_frequency => 500,
            :output_crash_iterations => "yes", :output_restart_log => "yes", :output_final_summary => "yes"))
        JuMP.optimize!(jm)
        flush(stdout)
        b   = unsafe_backend(jm)
        opt = hasproperty(b, :optimizer) && getfield(b, :optimizer) !== nothing ? getfield(b, :optimizer) : b
        sol = try PATHSolver.solution(opt) catch; nothing end
        return termination_status(jm), (sol === nothing ? NaN : sol.info.residual)
    end

    rows = NamedTuple[]
    stt, res = JuMP.MOI.OPTIMIZE_NOT_CALLED, NaN
    finished = false

    for (k, year) in enumerate(years)

        # Exogenous parameters for this period
        gprev = Dict(r => lv(MGE[:gdp0][r]) for r in REGIONS)            # previous GDP target (used by damping)
        lprev = Dict(r => lv(MGE[:l0][r]) for r in REGIONS)              # previous labor endowment
        if simu == 1
            for r in REGIONS
                set_value!(MGE[:gprod0][r], bau[(:gprod, year)][r])
                JuMP.set_start_value(get_variable(MGE[:GPROD][r]), bau[(:gprod, year)][r])
                k == 1 && set_value!(MGE[:gdp0][r], bau[(:gdp0, year)][r])
            end
        end
        policy == :cpq && !haskey(bau, (:ftotco20, year)) && error("bau.jld2 has no ftotco20 for $year; run active/refcalib.jl first")
        for r in REGIONS                                                  # CO2 cap: binding only under :cpq
            set_value!(MGE[:co2cap][r], policy == :cpq ? bau[(:ftotco20, year)][r] * float(rer(Symbol(lowercase(string(r))), year)) : 1.0e6 * B.ftotco20[r])
        end

        if k == 1                                                         # Benchmark
            p = joinpath(spdir, string(year) * ".jld2")
            isfile(p) && load_point!(MGE, p)
            println("\n================ ", year, " (benchmark) ================")
            flush(stdout)
            stt, res = solve(iters = 200, tol = 1e-5, prox = 0.0, restarts = 2)
            println("benchmark ", stt, " res ", res)
            flush(stdout)
            warm!()
        end

        for r in REGIONS, i in SECTORS                                    # AEEI relative to the first year
            set_value!(MGE[:aeei][i, r], (1 + get(B.aeeigr, (i, r), 0.0))^(-max(year - years[1], 0)))
        end

        if k > 1
            # Advance labor, capital, and the GDP target from the previous period
            prev = years[k - 1]
            dt   = year - prev
            base = starts()                                               # starts before advancing
            kfac = Dict{Symbol,Float64}()
            kold = Dict{Symbol,Float64}()
            for r in REGIONS
                pop0 = B.popa_eppa[(prev, r)]
                set_value!(MGE[:l0][r], max(lprev[r] * (pop0 == 0 ? 1.0 : B.popa_eppa[(year, r)] / pop0), 1e-8))
                scale = (B.kapital[r] - B.kapital[r] * (1 - DPE)^(years[3] - years[2])) / (0.95 * ROR * B.inv0[r])
                boost = k - 1 > 5 ? 1.0 : (r == :mex ? 1.05^(6 - k) : 1.10^(7 - k))
                kold[r] = lv(MGE[:k0][r])
                knew = scale * ROR * B.inv0[r] * max(lv(MGE[:INV][r]), 0.0) * boost + kold[r] * (1 - DPE)^dt
                set_value!(MGE[:k0][r], max(knew, 1e-8))
                kfac[r] = kold[r] > 0 ? knew / kold[r] : 1.0
                set_value!(MGE[:gdp0][r], simu == 0 ? gprev[r] * (1 + B.argdpgrrate[(prev, r)])^dt : bau[(:gdp0, year)][r])
            end
            scale!(kfac)
            println("\n================ ", year, " ================")
            flush(stdout)
            p = joinpath(spdir, string(year) * ".jld2")
            isfile(p) && load_point!(MGE, p)

            # 1) proximal solve; 2) retry from the pre-solve starts; 3) damping: ramp the advance in
            stt, res = solve(prox = 1e-4, restarts = 3, iters = 30_000)
            if !(ok(stt) || (isfinite(res) && res <= 1e-4 && gap() <= 1e-4))
                println("  scaled retry ", stt, " res ", res, " gap ", gap())
                flush(stdout)
                for v in all_variables(jm)
                    s = get(base, JuMP.name(v), nothing)
                    s === nothing || set_start_value(v, s)
                end
                scale!(kfac)
                stt, res = solve(prox = 1e-4, restarts = 2, iters = 20_000)
            end
            if !(ok(stt) || (isfinite(res) && res <= 1e-4 && gap() <= 1e-4))
                println("  damping ", stt, " res ", res, " gap ", gap())
                flush(stdout)
                full = Dict(r => (lv(MGE[:l0][r]), lv(MGE[:k0][r]), lv(MGE[:gdp0][r])) for r in REGIONS)
                for w in (0.5, 0.8, 1.0)
                    for r in REGIONS
                        (l1, k1, g1) = full[r]
                        set_value!(MGE[:l0][r],   (1 - w) * lprev[r] + w * l1)
                        set_value!(MGE[:k0][r],   (1 - w) * kold[r]  + w * k1)
                        set_value!(MGE[:gdp0][r], (1 - w) * gprev[r] + w * g1)
                    end
                    println("    anchor ", w)
                    flush(stdout)
                    stt, res = solve(prox = 1e-4, restarts = 1, iters = 15_000)
                    println("    ", stt, " res ", res, " gap ", gap())
                    flush(stdout)
                    ok(stt) || (isfinite(res) && res <= 1e-3) || break
                    warm!()
                end
            end
        end

        g = gap()
        if simu == 0 && !ok(stt) && g <= 1e-4 && isfinite(res) && res <= 1e-3
            stt = JuMP.MOI.ALMOST_LOCALLY_SOLVED
        end
        println(year, " ", stt, " res ", res, " gap ", g)
        flush(stdout)

        for r in REGIONS
            push!(rows, (year = year, region = r, gprod = lv(MGE[:GPROD][r]), rgdp = lv(MGE[:RGDP][r]),
                         target = lv(MGE[:gdp0][r]), ftotco2 = lv(MGE[:FTOTCO2][r]), cp = lv(MGE[:CP][r]), status = string(stt)))
        end

        passed = simu == 0 ? (ok(stt) || (isfinite(res) && res <= 1.0 && g <= 1e-4)) : (ok(stt) || (isfinite(res) && res <= 1e-4))
        if !passed
            println(simu == 0 ? "stop: GDP target not met in " : "stop: period did not solve in ", year)
            break
        end
        warm!()
        println("savepoint ", save_point(MGE, joinpath(spdir, string(year) * ".jld2")))
        flush(stdout)
        finished = year == years[end]
    end

    if simu == 0 && finished                       # bau.jld2: (:gprod | :gdp0 | :ftotco20, year) => region => value
        saved = Dict{Tuple{Symbol,Int},Dict{Symbol,Float64}}()
        for row in rows, (key, v) in ((:gprod, row.gprod), (:gdp0, row.target), (:ftotco20, row.ftotco2))
            get!(saved, (key, row.year), Dict{Symbol,Float64}())[row.region] = v
        end
        mkpath(dirname(bau_path))
        JLD2.save(bau_path, "bau", saved)
        println("wrote ", bau_path)
        flush(stdout)
    end
    return MGE, rows

end
