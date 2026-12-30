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

function Recursive(B::NamedTuple, setting::Int64; rer = nothing, active::Dict{Tuple{Symbol, Symbol}, Tuple{Int, Int}}, policy = nothing)   

    simu     = isdefined(Main, :simu) ? Int(Main.simu) : Int(setting)       # 0: TFP calibration (refcalib), 1: GPROD from bau.jld2
    casename = isdefined(Main, :filename) ? splitext(basename(Main.filename))[1] : "refcalib"
    years    = B.year

    gprod0   = Dict{Tuple{Int, Symbol}, Float64}((y, r) => 0.0 for y in years, r in REGIONS)
    gdp0     = Dict{Tuple{Int, Symbol}, Float64}((y, r) => 0.0 for y in years, r in REGIONS)
    ftotco20 = Dict{Tuple{Int, Symbol}, Float64}((y, r) => 0.0 for y in years, r in REGIONS)

    rgdp     = Dict{Tuple{Int, Symbol}, Float64}((y, r) => 0.0 for y in years, r in REGIONS)
    ftotco2  = Dict{Tuple{Int, Symbol}, Float64}((y, r) => 0.0 for y in years, r in REGIONS)
#    eb       = Dict{Tuple{Int, Symbol, Symbol}, Float64}((y, x, r) => 0.0 for y in years, x in BKS, r in REGIONS)
    bbout    = Dict{Tuple{Int, Symbol, Symbol}, Float64}((y, x, r) => 0.0 for y in years, x in BKS, r in REGIONS)
    pbc      = Dict{Tuple{Int, Symbol, Symbol}, Float64}((y, x, r) => 0.0 for y in years, x in BKS, r in REGIONS)
    cp       = Dict{Tuple{Int, Symbol}, Float64}((y, r) => 0.0 for y in years, r in REGIONS)
    ct       = Dict{Tuple{Int, Symbol, Symbol, Symbol}, Float64}((y, e, g, r) => 0.0 for y in years, e=SCO2_ENERGY, g=AC_SECTORS, r=REGIONS) 
    acb      = Dict{Tuple{Int, Symbol, Symbol, Symbol}, Float64}((y, e, g, r) => 0.0 for y in years, e=BKSEN, g=BKS, r=REGIONS) 
    bbres    = Dict{Tuple{Symbol, Symbol, Int}, Float64}()
    pbf      = Dict{Tuple{Int, Symbol, Symbol}, Float64}((y, x, r) => 0.0 for y in years, x in BKS, r in REGIONS)
    tbe      = Dict{Tuple{Int, Symbol, Symbol}, Float64}((y, x, r) => 0.0 for y in years, x in BKS, r in REGIONS)

    bau_path = normpath(joinpath(@__DIR__, "..", "data", "bau.jld2"))
    bau      = nothing
    spdir = joinpath(@__DIR__, "..", "savepoint", casename)
    mkpath(spdir)       # If spdir already exists as a directory, Julia continues without changing its contents.
    println(simu == 0 ? "\nTFP calibration (simu = 0)" : "\nendogenous GDP, GPROD from bau.jld2 (simu != 0)")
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

    #=
    1) The function does not change the actual variable values or solve the model. It only updates their starting 
        values to provide initial guesses for the next model solution. 
    2) fac is an input argument to the function, not a variable created inside scale!
    3) Role: scale quantity starts by the regional capital growth. Without it, cpq works much harder to solve.
    =#

    function scale!(fac)
        world = sum(values(fac)) / max(length(fac), 1)
        for v in all_variables(jm)
            JuMP.is_fixed(v) && continue
            n = JuMP.name(v)
            # any(p -> startswith(n, p), ("P", "RA", "GPROD", "RGDP", "CT", "CP")) && continue. Also scale RA and RGDP with quantities
            any(p -> startswith(n, p), ("P", "GPROD", "CT", "CP")) && continue   
            s = start_value(v)
            (s === nothing || !isfinite(s) || s == 0) && continue
            m = match(r"\[([^\]]+)\]$", n)
            reg = m === nothing ? nothing : Symbol(strip(split(m.captures[1], ",")[end]))
            set_start_value(v, s * (reg !== nothing && haskey(fac, reg) ? fac[reg] : world))    # Rescale the starting value
        end
    end

    # The ; in the function definition makes tol, iters, prox, and restarts keyword arguments. 
    # The function has zero positional arguments. You can override any default by name, in any order.

    function solve(; tol = 1e-5, iters = 20_000, prox = 0.0, restarts = 3)      # PATH with explicit options; returns (status, residual)
        if !haskey(JuMP.object_dictionary(jm), :z_p)    # :z_p is a JuMP object that will be created during MPSGE's model construction
            MGE.silent = true                           # Suppress solver output during the following operation
            MPSGE.solve!(MGE; cumulative_iteration_limit = 0, output = "no")    # A model-initialization step rather than as a normal solve
            MGE.silent = false                          # Restores the original intended output behavior
        end
        JuMP.unset_silent(jm)                           # Tells JuMP to turn off silent mode, allowing solver output to be displayed
        
        kw = unsafe_backend(jm).ext[:kwargs]            # That line gets the dictionary of PATH solver options, so the next solve runs with exactly the settings solve() wants
                                                        # unsafe_backend(jm) returns the PATH optimizer underneath the JuMP model, and 
                                                        # its ext[:kwargs] dict is what PATH receives as keyword options when JuMP.optimize!(jm) runs
                                                        # [:kwargs] retrieves the dictionary entry whose key is the Julia symbol :kwargs
        empty!(kw)                                      # Delete every entry in PATH's options dict, so the solve that follows uses only the options merged in on the next line
        merge!(kw, Dict{Symbol,Any}(
            :cumulative_iteration_limit => iters, :minor_iteration_limit => 1_000, :major_iteration_limit => 400,
            :convergence_tolerance => tol, :proximal_perturbation => prox, :restart_limit => restarts,
            # :crash_method => "none",                   # Skip PATH's crash phase: with Backstop() on, the crash step stalls (e.g. refcalib 2085)   
            :crash_method => "pnewton", :nms_initial_reference_factor => 2,   
                                                        # and PATH then burns the iteration limit; starting Newton steps from the warm start solves directly
            :output => "yes", :output_major_iterations => "yes", :output_major_iterations_frequency => 1,
            :output_minor_iterations => "yes", :output_minor_iterations_frequency => 500,
            :output_crash_iterations => "yes", :output_restart_log => "yes", :output_final_summary => "yes"))
                                                        # Write this solve's PATH options into the dict that was just cleared
            #= 
            empty!(kw) only clears the options you've overridden yourself, and PATH's built-in defaults stay as they are. Those defaults live inside 
            the PATH library, not in kw. When optimize! runs, PATH starts from its own defaults and then applies whatever entries kw has. So an empty kw 
            means "run PATH with stock settings," and the merge! afterward overrides just the 14 options it lists.
            =#

        JuMP.optimize!(jm)

            #=
            JuMP passes the current MCP to PATH, and PATH runs with its defaults plus the options in kw, then writes the solution back into jm. It's called on 
            jm directly instead of through MPSGE.solve!(MGE) because MPSGE.solve! would apply its own keyword options and replace the ones just set in kw. 
            Calling JuMP directly keeps full control over the PATH settings, so the fallback solves can change prox, iters and tol.
            =#

            #=
            opt = ... finds the actual PATH optimizer object so the next line can read PATH's solution info from it. If b has an optimizer field and that field 
            isn't nothing, it takes what's inside. Otherwise it uses b itself. Either way, opt ends up being the PATHSolver.Optimizer.
            =#

        flush(stdout)
        b   = unsafe_backend(jm)
        opt = hasproperty(b, :optimizer) && getfield(b, :optimizer) !== nothing ? getfield(b, :optimizer) : b
        sol = try PATHSolver.solution(opt) catch; nothing end
        return termination_status(jm), (sol === nothing ? NaN : sol.info.residual)
    end

    # Set up the state that the period loop fills in and that the end of Recursive reads.
    stt, res = JuMP.MOI.OPTIMIZE_NOT_CALLED, NaN        # Initialize the solver's termination status and residual in the outer scope before the loop starts.
    finished = false                                    # Track if the run made it through the final period. = true after the last year passes its check and saves (see next finished). 

    for (t, year) in enumerate(years)

        # Exogenous parameters for this period
        gprev = Dict(r => lv(MGE[:gdp0][r]) for r in REGIONS)            # previous GDP target (used by damping)
        lprev = Dict(r => lv(MGE[:l0][r]) for r in REGIONS)              # previous labor endowment
        if simu != 0
            bau = load("./data/bau.jld2")
            for r in REGIONS
                set_value!(MGE[:gprod0][r], bau["gprod0"][year, r])
                JuMP.set_start_value(get_variable(MGE[:GPROD][r]), bau["gprod0"][year, r])
                t == 1 && set_value!(MGE[:gdp0][r], bau["gdp0"][year, r])
            end
        end

        simu == 0 ? rer = nothing : rer

        for r in REGIONS
            for i in BKS
                if (year < active[i, r][1]) || (year > active[i, r][2])
                    set_value!(MGE[:bsout][i, r], 1e-6 * B.bout[i, r])
                else
                    set_value!(MGE[:bsout][i, r], B.bout[i, r])
                end
            end
            # set_value!(MGE[:co2cap][r], rer === nothing ? 1.0e6 * B.ftotco20[r] : bau["ftotco20"][year, r] * rer[r, year])
            if policy === nothing
                set_value!(MGE[:co2cap][r], 1.0e6 * B.ftotco20[r])
            elseif haskey(policy, (:cpq, r))
                if (year < policy[:cpq, r][1]) || (year > policy[:cpq, r][2])
                    set_value!(MGE[:co2cap][r], 1.0e6 * B.ftotco20[r])
                else
                    set_value!(MGE[:co2cap][r], bau["ftotco20"][year, r] * rer[r, year])
                end
            else
                set_value!(MGE[:co2cap][r], 1.0e6 * B.ftotco20[r])
            end   
        end

        if t == 1                                                         # Benchmark
            p = joinpath(spdir, string(year) * ".jld2")
            isfile(p) && load_point!(MGE, p)
            println("\n================ ", year, " (benchmark) ================")
            flush(stdout)
            # stt, res = solve(iters = 2000, tol = 1e-5, prox = 0.0, restarts = 2)   
            stt, res = solve(iters = 2000, tol = 1e-5, prox = 1e-2, restarts = 2)    # Same proximal perturbation 1e-2 as the period solves
            println("benchmark ", stt, " res ", res)
            flush(stdout)
            warm!()
        end

        for r in REGIONS, i in SECTORS                                    # AEEI relative to the first year
            set_value!(MGE[:aeei][i, r], (1 + get(B.aeeigr, (i, r), 0.0))^(-max(year - years[1], 0)))
        end

        if t > 1
            # Advance labor, capital, and the GDP target from the previous period
            prev = years[t - 1]
            dt   = year - prev
            base = starts()                                               # starts before advancing
            kfac = Dict{Symbol,Float64}()
            kold = Dict{Symbol,Float64}()
            for r in REGIONS
                
                # Labor endowment
                pop0 = B.popa_eppa[(prev, r)]
                set_value!(MGE[:l0][r], max(lprev[r] * (pop0 == 0 ? 1.0 : B.popa_eppa[(year, r)] / pop0), 1e-8))
                
                # Capital endowment
                scale = (B.kapital[r] - B.kapital[r] * (1 - DPE)^(years[3] - years[2])) / (0.95 * ROR * B.inv0[r])
                boost = t - 1 > 5 ? 1.0 : (r == :mex ? 1.05^(6 - t) : 1.10^(7 - t))
                kold[r] = lv(MGE[:k0][r])
                knew = scale * ROR * B.inv0[r] * max(lv(MGE[:INV][r]), 0.0) * boost + kold[r] * (1 - DPE)^dt
                set_value!(MGE[:k0][r], max(knew, 1e-8))
                kfac[r] = kold[r] > 0 ? knew / kold[r] : 1.0
    
                # TSF endowment
                for j in BKS 
                    #set_value!(MGE[:bres][j, r], 0.01 * (year-years[1]))
                    if year <= active[j, r][1]
                        bbres[j, r, year] = max(1e-5, 0.01 * 0.014 * B.xat0[r, :elec])
                    else
                        bbres[j, r, year] = 0.01 * (1.064 * (bbout[years[t-1], j, r] - (1-0.05)^(years[t-1] - years[t-2]) * bbout[years[t-2], j, r])) +
                                            (1-0.05)^(years[t-1] - years[t-2]) * bbres[j, r, years[t-1]]
                                            
                    end
                    set_value!(MGE[:bres][j, r], bbres[j, r, year])
                end

                # The only reason recursive.jl still updates gdp0 under simu != 0 is for reporting and diagnostics
                set_value!(MGE[:gdp0][r], simu == 0 ? gprev[r] * (1 + B.argdpgrrate[(prev, r)])^dt : bau["gdp0"][year, r])
            end
            # The first attempt now starts from last period's solution as it is (no scaling). warm!() at the end of
            # the previous period already set every start to its solved level, so nothing needs to be set here. The gfac-scaled
            # start below (quantities * gfac, GPROD * gfac / ef) is still used, but only by the scaled retry further down.
            # Reason: in refcalib 2095 the gfac-scaled start sent PATH cycling on m_c[PK[USA]] / i_b[RA[USA]] until the
            # iteration limit, while the unscaled start solves 2095 in about 20 major iterations. Same rule in every period
            # and scenario. Under simu != 0, GPROD now starts at its bau value set above (it was overwritten by the formula).
            # Default start-value growth is now the GDP-target growth gfac (was the capital growth kfac): the first attempt
            # scales the quantity starts by gfac. gfac is computed here, after gdp0 is advanced, with the same formula the retry
            # below uses; kfac is still computed above and is not used for the starts any more.
            # gfac = Dict(r => gprev[r] > 0 ? lv(MGE[:gdp0][r]) / gprev[r] : 1.0 for r in REGIONS)    # Off for the first attempt
            # scale!(gfac)    # Was: scale!(kfac)                                                      # Off for the first attempt
            # for r in REGIONS    # Also start GPROD at prev * gfac / (factor-endowment growth), as the retry does   # Off
            #     pk = get(base, "PK[$r]", 1.0)
            #     pl = get(base, "PL[$r]", 1.0)
            #     ef = (pk * lv(MGE[:k0][r]) + pl * lv(MGE[:l0][r])) / (pk * kold[r] + pl * lprev[r])
            #     JuMP.set_start_value(get_variable(MGE[:GPROD][r]), get(base, "GPROD[$r]", 1.0) * gfac[r] / ef)
            # end
            gfac = Dict(r => gprev[r] > 0 ? lv(MGE[:gdp0][r]) / gprev[r] : 1.0 for r in REGIONS)   
            scale!(gfac)   
            if simu == 0   
                for r in REGIONS   
                    pk = get(base, "PK[$r]", 1.0)   
                    pl = get(base, "PL[$r]", 1.0)   
                    ef = (pk * lv(MGE[:k0][r]) + pl * lv(MGE[:l0][r])) / (pk * kold[r] + pl * lprev[r])   
                    JuMP.set_start_value(get_variable(MGE[:GPROD][r]), get(base, "GPROD[$r]", 1.0) * gfac[r] / ef)   
                end   
            end   
            MPSGE.update_internal_start_values!(MGE)
            println("\n================ ", year, " ================")
            flush(stdout)
            p = joinpath(spdir, string(year) * ".jld2")
            isfile(p) && load_point!(MGE, p)

            # 1) proximal solve; 2) retry from the pre-solve starts; 3) damping: ramp the advance in
            # stt, res = solve(prox = 1e-4, restarts = 3, iters = 30_000)   
            stt, res = solve(prox = 1e-2, restarts = 3, iters = 30_000)  #  Uniform proximal perturbation 1e-2
            if !(ok(stt) || (isfinite(res) && res <= 1e-4 && (simu != 0 || gap() <= 1e-4)))   # GDP gap only applies under TFP calibration (simu = 0)
                println("  scaled retry ", stt, " res ", res, " gap ", gap())
                flush(stdout)
                for v in all_variables(jm)
                    s = get(base, JuMP.name(v), nothing)
                    s === nothing || set_start_value(v, s)
                end
                # The retry starts from a different point than the first try: quantities scaled by the GDP-target
                # growth (gfac) instead of capital growth (kfac), and, under TFP calibration (simu = 0), GPROD started at the
                # productivity that makes factor-endowment growth match the GDP target. Start values only.
                gfac = Dict(r => gprev[r] > 0 ? lv(MGE[:gdp0][r]) / gprev[r] : 1.0 for r in REGIONS)
                scale!(gfac)
                
                for r in REGIONS
                    pk = get(base, "PK[$r]", 1.0)
                    pl = get(base, "PL[$r]", 1.0)
                    ef = (pk * lv(MGE[:k0][r]) + pl * lv(MGE[:l0][r])) / (pk * kold[r] + pl * lprev[r])    # factor-endowment growth
                    JuMP.set_start_value(get_variable(MGE[:GPROD][r]), get(base, "GPROD[$r]", 1.0) * gfac[r] / ef)
                end

                MPSGE.update_internal_start_values!(MGE)
                stt, res = solve(prox = 1e-4, restarts = 2, iters = 20_000)
            end
            if !(ok(stt) || (isfinite(res) && res <= 1e-4 && (simu != 0 || gap() <= 1e-4)))   # GDP gap only applies under TFP calibration (simu = 0)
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

        passed = simu == 0 ? (ok(stt) || (isfinite(res) && res <= 1.0 && g <= 1e-4)) : (ok(stt) || (isfinite(res) && res <= 1e-4))
        if !passed
            println(simu == 0 ? "stop: GDP target not met in " : "stop: period did not solve in ", year)
            break
        end
        warm!()
        println("savepoint ", save_point(MGE, joinpath(spdir, string(year) * ".jld2")))
        flush(stdout)
        finished = year == years[end]

        for r in REGIONS
            if simu == 0
                gprod0[year, r]     = value(MGE[:GPROD][r])
                gdp0[year, r]       = value(MGE[:gdp0][r])
                ftotco20[year, r]   = value(MGE[:FTOTCO2][r])
                JLD2.@save bau_path gprod0 gdp0 ftotco20
            else
                gprod0[year, r]     = bau["gprod0"][year, r]
                gdp0[year, r]       = bau["gdp0"][year, r]
                ftotco20[year, r]   = bau["ftotco20"][year, r]                
            end
            rgdp[year, r]           = value(MGE[:RGDP][r])
            ftotco2[year, r]        = value(MGE[:FTOTCO2][r])
            cp[year, r]             = value(MGE[:CP][r])
            
            for i in BKS
                bbout[year, i, r]   = value(MGE[:EB][i, r])*B.bout[i, r]
                pbc[year, i, r]     = value(MGE[:PBC][i, r])
                pbf[year, i, r]     = value(MGE[:PBF][i, r])

                # For reporting purposes. See explanation above the auxiliary constraint for TBE in backstop.jl
                if bbout[year, i, r] == 0
                    tbe[year, i, r]     = 0
                else
                    tbe[year, i, r]     = value(MGE[:TBE][i, r])
                end

            end

            for e in SCO2_ENERGY, g in AC_SECTORS
                ct[year, e, g, r]   = value(MGE[:CT][e, g, r])
            end

            for e in BKSEN, g in BKS
                acb[year, e, g, r]   = value(MGE[:ACB][e, g, r])*B.binf[g, e, r]
            end

        end
    end
  
    return gdp0, ftotco20, rgdp, ftotco2, bbout, pbc, cp, ct, acb, pbf, tbe

end
