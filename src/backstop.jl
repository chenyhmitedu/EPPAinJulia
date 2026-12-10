
function Backstop(MGE, B)

    PD      = MGE[:PD]
    PL      = MGE[:PL]
    PK      = MGE[:PK]
    PAC     = MGE[:PAC]
    PW      = MGE[:PW]
    PF      = MGE[:PF]
    PF_     = MGE[:PF_]
    PU      = MGE[:PU]
    PG      = MGE[:PG]
    PHOM    = MGE[:PHOM]
    PT      = MGE[:PT]
    RA      = MGE[:RA]
    w0      = MGE[:w0]
    k0      = MGE[:k0]
    l0      = MGE[:l0]
    ff0     = MGE[:ff0]
    ffe     = MGE[:ffe]
    GPROD   = MGE[:GPROD]
    fn0     = MGE[:fn0]
    bop     = MGE[:bop]
    grg     = MGE[:grg]

    set_b = [:colcap30]

    @parameters(MGE, begin
        bres[i=set_b, r=REGIONS], 0.01,                     (description = "Backstop resource supply")

    end)

    @sectors(MGE, begin    
        EB[i=set_b, r=REGIONS],                              (description = "Backstop power output")
   end)

    @commodities(MGE, begin
        PBF[i=set_b, r=REGIONS],                            (description = "Resource factor price")
    end)
   
    for i ∈ set_b
        @production(MGE, EB[i, r=REGIONS], [t = 0, s = 0.1, s1 => s = 1], begin
            @output(PD[:elec, r],B.bout[i, r], t, taxes = [Tax(RA[r], B.td[r, :elec])])
            @input(PL[r], B.binl[i, r] , s1)    
            @input(PK[r], B.bink[i, r] , s1)    
            @input(PK[r], B.bint[i, r] , s1)    
            @input(PAC[:coal, r], B.binf[i, r] , s1, taxes = [Tax(RA[r], B.bintif[i, r])])    
            @input(PBF[i, r], 0.005, s)  
        end)
    end

    # Overwrite the demand block in core.jl
    for r in REGIONS
        @demand(MGE, RA[r], begin
            @final_demand(PW[r],       w0[r])
            @endowment(PK[r],          k0[r] * GPROD[r])
            @endowment(PL[r],          l0[r] * GPROD[r])
            [@endowment(PF[i, r],      ff0[i, r] + GPROD[r] * fn0[i, r]) for i in SECTORS]...
            [@endowment(PF_[i_, r],    ffe[i_, r]) for i_ in TECH_NHR]...
            @endowment(PU[:USA],       -bop[r])
            @endowment(PG[r],          -grg[r])
            @endowment(PHOM[r],        B.homadj[r])
            @endowment(PT,             B.trnadj[r])
            [@endowment(PBF[j, r],      bres[j, r]) for j in [:colcap30]]...
        end)

        # MGE.final_demands is a field of the model object, a dictionary where MPSGE collects all of those 
        # declarations, keyed by commodity, with a list of consumers for each. So the code below is to 
        # remove duplicate entries in place from the final-demand list keyed by PW[r].
        # In eppacore, `@demand RA[r]` puts RA[r] on PW[r]'s list once. When `Backstop()` declares `@demand RA[r]` 
        # again to add the backstop resource endowment, MPSGE replaces RA[r]'s demand block, but it adds RA[r] to 
        # PW[r]'s list a second time. PW[r]'s market clearing then counts household welfare demand twice. 
        # Supply can't equal double the demand, so the model fails right away in 2023 without the code below.
        # `unique!` is a standard Julia function that removes repeated elements from a vector. The `!` means it 
        # changes the vector in place, Julia's naming convention for functions that modify their argument. So 
        # `unique!(MGE.final_demands[PW[r]])` turns PW[r]'s list from `[RA[r], RA[r]]` back into `[RA[r]]`, i.e., 
        # RA[r] is counted once. `final_demands` is an MPSGE internal field rather than part of its documented interface. 
        # A future MPSGE version could rename it or fix the duplication itself. If an update ever breaks that line, 
        # check whether the duplication is still there. Source: Grok xAI.	

        unique!(MGE.final_demands[PW[r]])
    end

    #=
    for i in set_b, r in REGIONS
        set_start_value(EB[i, r], 1e-10)
        set_lower_bound(EB[i, r], 1e-10)
        set_start_value(PBF[i, r], 1e-10)
        set_lower_bound(PBF[i, r], 1e-10)
    end
    =#

    return MGE

end
