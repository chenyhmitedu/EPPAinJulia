cd(@__DIR__)    # Set the working directory at where this file is located
using Pkg
Pkg.activate(".")
#Pkg.add(["CSV", "DataFrames", "JLD2", "JuMP", "MPSGE", "PATHSolver", "XLSX"])
#Pkg.add(path="https://github.com/chenyhmitedu/CSVtoDIC")

Pkg.instantiate()
using EPPAinJulia, JuMP, MPSGE, DataFrames, XLSX

import PATHSolver
PATHSolver.c_api_License_SetString("1259252040&Courtesy&&&USR&GEN2035&5_1_2026&1000&PATH&GEN&31_12_2035&0_0_0&6000&0_0")

Prepare_data() = Load_gtap_aggr() |> Load_gtap_disa |> Load_satellite_data
data = Prepare_data()
x = Uno_data(data)
B = (; (Symbol(k) => v for (k, v) in x)...)

# Build is defined in build.jl 
MGE = Build(B, -1)
solve!(MGE, cumulative_iteration_limit = 0)

#df = generate_report(MGE)
#df_filtered = df[(df.margin .> 1e-5) .| (df.margin .< -1e-5), :]

if length(ARGS) == 0
    filename = "refcalib.jl"
    #filename = "ref.jl"
    #filename = "cpq.jl"
else
    filename = ARGS[1]
end

case = joinpath(@__DIR__, "active/", filename)
include(case)
results = Recursive(B, 0; rer = @isdefined(RER) ? RER : nothing, active = ACTIVE, policy = @isdefined(POLICY) ? POLICY : nothing)   

using DataFrames, XLSX

d           = Dict((y, r) => v * 10 for ((y, r), v) in results[3])                                                 
df_rgdp     = DataFrame(year   = [k[1] for k in keys(d)],
                        region = [k[2] for k in keys(d)],
                        value  = collect(values(d)))

d           = results[4]                                                 
df_ftotco2  = DataFrame(year   = [k[1] for k in keys(d)],
                        region = [k[2] for k in keys(d)],
                        value  = collect(values(d)))

d = Dict((y, tech, r) => v * B.eprod0_over_xp0[r] * 1000/3.6 for ((y, tech, r), v) in results[5])
df_bbout    = DataFrame(year   = [k[1] for k in keys(d)],
                        tech   = [k[2] for k in keys(d)],
                        region = [k[3] for k in keys(d)],
                        value  = collect(values(d)))

d           = results[6]
df_pbc      = DataFrame(year   = [k[1] for k in keys(d)],
                        tech   = [k[2] for k in keys(d)],
                        region = [k[3] for k in keys(d)],
                        value  = collect(values(d)))

d           = results[7]
df_cp       = DataFrame(year   = [k[1] for k in keys(d)],
                        region = [k[2] for k in keys(d)],
                        value  = collect(values(d)))

d           = results[8]
df_ct       = DataFrame(year   = [k[1] for k in keys(d)],
                        energy = [k[2] for k in keys(d)],
                        sector = [k[3] for k in keys(d)],
                        region = [k[4] for k in keys(d)],
                        value  = collect(values(d)))

d = Dict{Tuple{Int, Symbol, Symbol, Symbol}, Float64}()
for ((y, e, tech, r), v) in results[9]
    d[(y, e, tech, r)] = if tech == :colcap30
        v * B.ejuse_over_euse[e, :cele, r]
    elseif tech == :colcap95
        v * B.ejuse_over_euse[e, :cele, r]
    elseif tech == :ngcc
        v * B.ejuse_over_euse[e, :gele, r]
    elseif tech == :ngcap
        v * B.ejuse_over_euse[e, :gele, r]
    else
        error("No ejuse_over_euse rule for tech $tech")
    end
end

df_eeib     = DataFrame(year   = [k[1] for k in keys(d)],
                        energy = [k[2] for k in keys(d)],
                        tech   = [k[3] for k in keys(d)],
                        region = [k[4] for k in keys(d)],
                        value  = collect(values(d)))

d           = results[10]
df_pbf      = DataFrame(year   = [k[1] for k in keys(d)],
                        tech   = [k[2] for k in keys(d)],
                        region = [k[3] for k in keys(d)],
                        value  = collect(values(d)))

d           = results[11]
df_tbe      = DataFrame(year   = [k[1] for k in keys(d)],
                        tech   = [k[2] for k in keys(d)],
                        region = [k[3] for k in keys(d)],
                        value  = collect(values(d)))

sort!(df_rgdp, [:year, :region])
sort!(df_ftotco2, [:year, :region])
sort!(df_bbout, [:year, :tech, :region])
sort!(df_pbc, [:year, :tech, :region])
sort!(df_cp, [:year, :region])
sort!(df_ct, [:year, :energy, :sector, :region])
sort!(df_eeib, [:year, :energy, :tech, :region])
sort!(df_pbf, [:year, :tech, :region])
sort!(df_tbe, [:year, :tech, :region])

# multiple tabs at once

outdir = joinpath(@__DIR__, "results")
isdir(outdir) || mkpath(outdir) 
outfile = joinpath(outdir, "results_$(filename[1:end-3]).xlsx")

XLSX.writetable(outfile,
    "rgdp (bnUSD)"      => df_rgdp,
    "ftotco2 (MtCO2)"   => df_ftotco2,
    "bbout (TWh)"       => df_bbout, 
    "pbc"               => df_pbc,
    "cp"                => df_cp,
    "ct"                => df_ct,
    "eeib (EJ)"         => df_eeib,
    "pbf"               => df_pbf,
    "tbe"               => df_tbe,
    overwrite = true)



