module EPPAinJulia

    using CSV
    using JLD2
    using MPSGE
    using JuMP

    include("smooth.jl")

    include("load_data.jl")
    export Load_gtap_aggr
    export Load_gtap_disa
    export Load_satellite_data
    
    include("uno.jl")
    export Uno_data

    include("eppacore.jl")
    export EPPACore

    include("backstop.jl")
    export Backstop

    include("build.jl")
    export Build

    include("recursive.jl")
    export Recursive

end # module EPPAinJulia
