# Vectors for backstop technologies

const BKS       = [:colcap30, :colcap95, :ngcc, :ngcap]
const BKSEN     = [:coal, :gas]

function Backstop(MGE, B)

    PD      = MGE[:PD]
    PL      = MGE[:PL]
    PK      = MGE[:PK]
    PA      = MGE[:PA]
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
    CT      = MGE[:CT]

    @parameters(MGE, begin
        bres[i=BKS, r=REGIONS], 0.01,                     (description = "Backstop resource supply")
        bsout[i=BKS, r=REGIONS], B.bout[i, r],            (description = "Backstop output")
    end)

    @sectors(MGE, begin    
        EB[i=BKS, r=REGIONS],                             (description = "Backstop power output")
        ACB[e=BKSEN, g=BKS, r=REGIONS],                   (description = "Activity level for combusted energy used by backstop technologies")
    end)

    @commodities(MGE, begin
        PBF[i=BKS, r=REGIONS],                            (description = "Resource factor price")
        PBC[i=BKS, r=REGIONS],                            (description = "Price index for combusted energy input used only by backstop technologies")
   end)
   
    @auxiliaries(MGE, begin         
        BE[e=BKSEN, g=BKS, r=REGIONS],                    (description = "Combusted energy use by energy, sector, and region in EJ", lower_bound = 0, start = 0)
    end)            

    @production(MGE, EB[i=BKS, r=REGIONS], [t = 0, s = 0.3, s1 => s = 0.0, s2 => s1 = 0.5, s3 => s1 = 0.0, s4 => s3 = 0.5, s5 => s3 = 0.0], begin
        @output(PD[:elec, r], bsout[i, r], t, taxes = [Tax(RA[r], B.td[r, :elec])])
        @input(PL[r], B.binl[i, r] , s4)    
        @input(PK[r], B.bink[i, r] , s4)    
        @input(PL[r], B.bintl[i, r] , s2)    
        @input(PK[r], B.bintk[i, r] , s2)    
        [@input(PBC[i, r], B.binf[i, e, r] , s5, taxes = [Tax(RA[r], B.bintif[i, e, r])]) for e in BKSEN]...    # Backstop power buys its fuel from the backstop-only market PBC (was PAC[:coal, :elec, r])
        @input(PBF[i, r], 0.01, s)  
    end)
    
    # ACB supplies the backstop-only market PBC[g, r], not the regular PAC market, so the backstop no longer shares
    # PAC[e, :elec, r] with the power technologies. It still pays the carbon tax CT[e, :elec, r] on the fuel it buys.
    for e in BKSEN, g in BKS, r in REGIONS
        @production(MGE, ACB[e, g, r], [t=0, s=0], begin
            @output(PBC[g, r],      B.binf[g, e, r], t)
            @input(PA[e, r],        B.binf[g, e, r],       s, taxes=[Tax(RA[r], CT[e, :elec, r] * (1-B.frseq[g]))])
        end)
    end

    for r in REGIONS, g in BKS, e in BKSEN
        expr = if g in [:colcap30, :colcap95]
                    B.ejuse_over_euse[(e, :cele, r)] * B.binf[(g, e, r)] * ACB[e, g, r]
                elseif g in [:ngcc, :ngcap, :ngt, :windgas]
                    B.ejuse_over_euse[(e, :gele, r)] * B.binf[(g, e, r)] * ACB[e, g, r]
                else
                    0.0
                end
        @aux_constraint(MGE, BE[e, g, r], BE[e, g, r] - expr)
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
            [@endowment(PBF[j, r],     bres[j, r]) for j in BKS]...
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

    for i in BKS, r in REGIONS
        set_start_value(EB[i, r], 1e-10)
        set_lower_bound(EB[i, r], 1e-10)
        #set_start_value(PBF[i, r], 1e-10)
        #set_lower_bound(PBF[i, r], 1e-10)
    end

    return MGE

end
