"""
Reference calibration. GDP stays on the exogenous path and `gprod` adjusts.
`simu = 1` would take productivity as given; that run is not the TFP calibration.

Solve periods come from the `other_period` sheet of `data/satellite.xlsx`.
"""

simu        = 0
const rer   = nothing
# [Grok] removed `const rer = nothing`: cpq.jl includes this file, and a `const rer` here made cpq's `function rer(r, t)`
# a method of `nothing`, so rer stayed nothing and the CO2 cap was never applied. Without it, rer is undefined here,
# which recursive.jl treats as no cap (isdefined(Main, :rer) is false), so refcalib and ref are unchanged.
