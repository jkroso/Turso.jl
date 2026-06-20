@use "./capi" => C
@use "./types" check SCALAR_REGISTRY next_key AGG_SPECS AGG_STATES COLLATION_REGISTRY
@use "./db" DB connptr

# Custom scalar functions: register a Julia callable as a SQL function via a
# @cfunction trampoline. State (the callable) lives in `SCALAR_REGISTRY`
# (defined in types.jl) keyed by an integer passed to C as the `context`.
#
# Lifetime/safety contract:
#  - The trampoline never lets a Julia exception unwind across the C boundary
#    (it returns NULL on error).
#  - TEXT/BLOB return values are heap-allocated with Libc.malloc and freed by
#    `value_destructor`, which Turso calls after copying the result out.
#  - `db.scalars` roots the callable for the connection's lifetime; `Base.close`
#    unregisters and drops the registry slot.

# Read one argument value into a Julia value.
function read_arg(v::C.turso_value_t)
  t = v.value_type
  if t == Cint(Int(C.EXT_INTEGER))
    return v.payload
  elseif t == Cint(Int(C.EXT_FLOAT))
    return reinterpret(Float64, v.payload)
  elseif t == Cint(Int(C.EXT_TEXT))
    tp = reinterpret(Ptr{C.turso_extension_text_t}, reinterpret(UInt64, v.payload))
    tx = unsafe_load(tp)
    return unsafe_string(tx.text, Int(tx.len))
  elseif t == Cint(Int(C.EXT_BLOB))
    bp = reinterpret(Ptr{C.turso_extension_blob_t}, reinterpret(UInt64, v.payload))
    bl = unsafe_load(bp)
    out = Vector{UInt8}(undef, Int(bl.size))
    bl.size > 0 && unsafe_copyto!(pointer(out), bl.data, Int(bl.size))
    return out
  else
    return missing
  end
end

# Build a return turso_value_t from a Julia value. TEXT/BLOB are malloc'd and
# freed by `value_destructor` (invoked by Turso after it copies the result).
function make_ret(x)
  if x === nothing || x === missing
    return C.value_null()
  elseif x isa Bool
    return C.value_int(Int64(x))
  elseif x isa Integer
    return C.value_int(Int64(x))
  elseif x isa Real
    return C.value_float(Float64(x))
  elseif x isa AbstractString
    bytes = codeunits(String(x))
    n = length(bytes)
    buf = Ptr{UInt8}(Libc.malloc(max(n, 1)))
    n > 0 && unsafe_copyto!(buf, pointer(bytes), n)
    tptr = Ptr{C.turso_extension_text_t}(Libc.malloc(sizeof(C.turso_extension_text_t)))
    unsafe_store!(tptr, C.turso_extension_text_t(Cint(0), buf, UInt32(n)))
    return C.value_ptr(C.EXT_TEXT, tptr)
  elseif x isa AbstractVector{UInt8}
    n = length(x)
    buf = Ptr{UInt8}(Libc.malloc(max(n, 1)))
    n > 0 && unsafe_copyto!(buf, pointer(x), n)
    bptr = Ptr{C.turso_extension_blob_t}(Libc.malloc(sizeof(C.turso_extension_blob_t)))
    unsafe_store!(bptr, C.turso_extension_blob_t(buf, UInt64(n)))
    return C.value_ptr(C.EXT_BLOB, bptr)
  else
    # Unsupported return → NULL (avoid throwing across the C boundary).
    return C.value_null()
  end
end

# Trampoline matching turso_scalar_function_t. Returns turso_value_t BY VALUE.
function scalar_trampoline(context::Csize_t, argc::Int32, argv::Ptr{C.turso_value_t},
                          ::Ptr{Cvoid}, ::Ptr{Cvoid})::C.turso_value_t
  local result
  try
    f = SCALAR_REGISTRY[Int(context)]
    args = ntuple(i -> read_arg(unsafe_load(argv, i)), Int(argc))
    result = f(args...)
  catch
    return C.value_null()       # never unwind into Rust
  end
  return make_ret(result)
end

# Frees TEXT/BLOB payloads we malloc'd in make_ret, after Turso copied them.
function value_destructor(resultptr::Ptr{C.turso_value_t})::Cvoid
  v = unsafe_load(resultptr)
  t = v.value_type
  if t == Cint(Int(C.EXT_TEXT))
    tp = reinterpret(Ptr{C.turso_extension_text_t}, reinterpret(UInt64, v.payload))
    tx = unsafe_load(tp); Libc.free(tx.text); Libc.free(tp)
  elseif t == Cint(Int(C.EXT_BLOB))
    bp = reinterpret(Ptr{C.turso_extension_blob_t}, reinterpret(UInt64, v.payload))
    bl = unsafe_load(bp); Libc.free(bl.data); Libc.free(bp)
  end
  return nothing
end

"""
    register_scalar_function(db, name, f; nargs=-1, deterministic=false) -> name

Register the Julia callable `f` as a SQL scalar function `name` on `db`. `f`
receives the marshalled SQL arguments (Int64 / Float64 / String / Vector{UInt8} /
missing) and its return value is marshalled back (integers, reals, strings, byte
vectors, and `nothing`/`missing` → SQL NULL). `nargs=-1` accepts any arity. The
callable is rooted for the connection's lifetime and unregistered on `close`.
"""
function register_scalar_function(db::DB, name::AbstractString, f;
                                  nargs::Integer=-1, deterministic::Bool=false)
  key = next_key()
  SCALAR_REGISTRY[key] = f
  db.scalars[key] = name          # so close() can unregister + free the registry slot
  cb = @cfunction(scalar_trampoline, C.turso_value_t,
                  (Csize_t, Int32, Ptr{C.turso_value_t}, Ptr{Cvoid}, Ptr{Cvoid}))
  vd = @cfunction(value_destructor, Cvoid, (Ptr{C.turso_value_t},))
  code, err = C.register_scalar_function(connptr(db), name, Int32(nargs), deterministic,
                                         UInt(key), cb, vd)
  check(code, err)
  return name
end

# Custom aggregate functions: a Julia (init, step, final) triple registered as a
# SQL aggregate via three @cfunction trampolines.
#
#  - `init` mallocs a turso_agg_ctx_t and registers the per-aggregation Julia
#    state in `AGG_STATES` keyed by that ctx POINTER; `step` looks it up and
#    updates it; `final` looks it up, computes the result, deletes the
#    `AGG_STATES` entry, and frees the ctx pointer (each ctx freed exactly once).
#  - User init/step/final never unwind across the C boundary (wrapped in try).

function agg_init_trampoline(context::Csize_t)::Ptr{C.turso_agg_ctx_t}
  box = Ptr{C.turso_agg_ctx_t}(Libc.malloc(sizeof(C.turso_agg_ctx_t)))
  unsafe_store!(box, C.turso_agg_ctx_t(C_NULL))
  try
    spec = AGG_SPECS[Int(context)]
    st = spec.init()
    AGG_STATES[Ptr{Cvoid}(box)] = (spec, Ref{Any}(st))
  catch
    # Couldn't build state — leave no AGG_STATES entry; step/final treat this
    # aggregation as a no-op and still free the ctx in final.
  end
  return box
end

function agg_step_trampoline(context::Csize_t, ctx::Ptr{C.turso_agg_ctx_t},
                             argc::Int32, argv::Ptr{C.turso_value_t})::C.turso_value_t
  st = get(AGG_STATES, Ptr{Cvoid}(ctx), nothing)
  if st !== nothing
    spec, stref = st
    try
      args = ntuple(i -> read_arg(unsafe_load(argv, i)), Int(argc))
      stref[] = spec.step(stref[], args...)
    catch
    end
  end
  return C.value_null()    # step return is ignored by Turso
end

function agg_final_trampoline(context::Csize_t, ctx::Ptr{C.turso_agg_ctx_t})::C.turso_value_t
  key = Ptr{Cvoid}(ctx)
  st = get(AGG_STATES, key, nothing)
  result = nothing
  if st !== nothing
    spec, stref = st
    try
      result = spec.final(stref[])
    catch
      result = nothing      # never unwind into Rust; NULL on error
    end
    delete!(AGG_STATES, key)
  end
  Libc.free(ctx)
  return make_ret(result)
end

"""
    register_aggregate_function(db, name; init, step, final, nargs=-1) -> name

Register a Julia aggregate as a SQL aggregate function `name` on `db`. `init()`
returns a fresh accumulator state; `step(state, args...)` folds one row's
marshalled SQL arguments into the state and returns the new state; `final(state)`
returns the aggregate result, marshalled back like a scalar return. `nargs=-1`
accepts any arity. The triple is rooted for the connection's lifetime and
unregistered on `close`.
"""
function register_aggregate_function(db::DB, name::AbstractString;
                                     init, step, final, nargs::Integer=-1)
  key = next_key()
  AGG_SPECS[key] = (init=init, step=step, final=final)
  db.aggregates[key] = name       # so close() can unregister + drop the spec slot
  initcb  = @cfunction(agg_init_trampoline, Ptr{C.turso_agg_ctx_t}, (Csize_t,))
  stepcb  = @cfunction(agg_step_trampoline, C.turso_value_t,
                       (Csize_t, Ptr{C.turso_agg_ctx_t}, Int32, Ptr{C.turso_value_t}))
  finalcb = @cfunction(agg_final_trampoline, C.turso_value_t,
                       (Csize_t, Ptr{C.turso_agg_ctx_t}))
  vd = @cfunction(value_destructor, Cvoid, (Ptr{C.turso_value_t},))
  code, err = C.register_aggregate_function(connptr(db), name, Int32(nargs), UInt(key),
                                            initcb, stepcb, finalcb, vd)
  check(code, err)
  return name
end

# Custom collations: a Julia comparison callable registered as a SQL COLLATE via
# a @cfunction trampoline. State lives in `COLLATION_REGISTRY` (types.jl).

function collation_trampoline(context::Csize_t, lptr::Ptr{UInt8}, llen::Csize_t,
                              rptr::Ptr{UInt8}, rlen::Csize_t)::Int32
  try
    cmpf  = COLLATION_REGISTRY[Int(context)]
    left  = unsafe_string(lptr, Int(llen))
    right = unsafe_string(rptr, Int(rlen))
    Int32(sign(cmpf(left, right)))
  catch
    Int32(0)   # never unwind a Julia error across the C boundary
  end
end

"""
    register_collation(db, name, cmp) -> name

Register the Julia callable `cmp(a::String, b::String)::Int` as the SQL collation
`name` on `db` (returns `<0/0/>0`). Unregistered on `close`.
"""
function register_collation(db::DB, name::AbstractString, cmp)
  key = next_key()
  COLLATION_REGISTRY[key] = cmp
  db.collations[key] = name
  cb = @cfunction(collation_trampoline, Int32, (Csize_t, Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t))
  code, err = C.register_collation(connptr(db), name, UInt(key), cb)
  check(code, err)
  return name
end

"Enable or disable native extension loading on `db`."
enable_load_extension(db::DB, enabled::Bool=true) = (check(C.enable_load_extension(connptr(db), enabled)...); nothing)

"Load a native extension from `path`. Throws `TursoException` on failure."
load_extension(db::DB, path::AbstractString) = (check(C.load_extension(connptr(db), path)...); nothing)
