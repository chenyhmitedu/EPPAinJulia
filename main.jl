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

results = Recursive(B, 0)

using DataFrames, XLSX

df   = DataFrame(identity.(results[2]))   # identity. narrows Vector{NamedTuple} to a concrete type
vars = [:gprod, :rgdp, :target, :ftotco2, :cp]
sheets = [string(v) => rename(select(df, :year, :region, v), v => :value) for v in vars]

outdir = joinpath(@__DIR__, "results")
isdir(outdir) || mkpath(outdir)
outfile = joinpath(outdir, "results_$(filename[1:end-3]).xlsx")
XLSX.writetable(outfile, sheets...; overwrite = true)
