"""
Reference calibration. GDP stays on the exogenous path and `gprod` adjusts.
`simu = 1` would take productivity as given; that run is not the TFP calibration.

Solve periods come from the `other_period` sheet of `data/satellite.xlsx`.
"""

simu        = 0
RER         = nothing
POLICY      = nothing
ACTIVE      = Dict{Tuple{Symbol, Symbol}, Tuple{Int, Int}}()

for r in [:USA, :CAN, :MEX, :JPN, :ANZ, :EUR, :ROE, :RUS, :ASI, :CHN, :IND, :BRA, :AFR, :MES, :LAM, :REA, :KOR, :IDZ],
    i in [:colcap30, :colcap95, :ngcc, :ngcap]
        ACTIVE[i, r]    = (2030, 2100)
end
