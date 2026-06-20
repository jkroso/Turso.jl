let depsjl = joinpath(@__DIR__, "..", "deps", "deps.jl")
    if isfile(depsjl)
        include(depsjl)            # defines `const libturso`
    else
        error("Turso native library not built. Run:\n" *
              "    julia --project deps/build.jl")
    end
end
