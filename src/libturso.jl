# Resolves the native turso_sdk_kit library path written by deps/build.jl, and
# exposes it as `libturso` for the ccalls in capi.jl.
let f = joinpath(@dirname, "..", "deps", "deps.jl")
  isfile(f) || error("Turso native library not built. Run `julia deps/build.jl` first.")
  include(f)   # defines `const libturso`
end
