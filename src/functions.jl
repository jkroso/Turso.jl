# Custom scalar functions: register a Julia callable as a SQL function via a
# @cfunction trampoline. State (the callable) lives in `_SCALAR_REGISTRY`
# (defined in types.jl) keyed by an integer passed to C as the `context`.
#
# Lifetime/safety contract:
#  - The trampoline never lets a Julia exception unwind across the C boundary
#    (it returns NULL on error).
#  - TEXT/BLOB return values are heap-allocated with Libc.malloc and freed by
#    `_value_destructor`, which Turso calls after copying the result out.
#  - `db.scalars` roots the callable for the connection's lifetime; `Base.close`
#    unregisters and drops the registry slot.

# Read one argument value into a Julia value.
function _read_arg(v::C.turso_value_t)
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
# freed by `_value_destructor` (invoked by Turso after it copies the result).
function _make_ret(x)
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
function _scalar_trampoline(context::Csize_t, argc::Int32, argv::Ptr{C.turso_value_t},
                           ::Ptr{Cvoid}, ::Ptr{Cvoid})::C.turso_value_t
  local result
  try
    f = _SCALAR_REGISTRY[Int(context)]
    args = ntuple(i -> _read_arg(unsafe_load(argv, i)), Int(argc))
    result = f(args...)
  catch
    return C.value_null()       # never unwind into Rust
  end
  return _make_ret(result)
end

# Frees TEXT/BLOB payloads we malloc'd in _make_ret, after Turso copied them.
function _value_destructor(resultptr::Ptr{C.turso_value_t})::Cvoid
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
    register_scalar_function(db::DB, name, f; nargs=-1, deterministic=false) -> name

Register the Julia callable `f` as a SQL scalar function `name` on `db`. `f`
receives the marshalled SQL arguments (Int64 / Float64 / String / Vector{UInt8} /
missing) and its return value is marshalled back (integers, reals, strings, byte
vectors, and `nothing`/`missing` → SQL NULL). `nargs=-1` accepts any arity.

The callable is rooted for the connection's lifetime and unregistered on `close`.
"""
function register_scalar_function(db::DB, name::AbstractString, f;
                                  nargs::Integer=-1, deterministic::Bool=false)
  key = _next_key()
  _SCALAR_REGISTRY[key] = f
  db.scalars[key] = name          # so close() can unregister + free the registry slot
  cb = @cfunction(_scalar_trampoline, C.turso_value_t,
                  (Csize_t, Int32, Ptr{C.turso_value_t}, Ptr{Cvoid}, Ptr{Cvoid}))
  vd = @cfunction(_value_destructor, Cvoid, (Ptr{C.turso_value_t},))
  code, err = C.register_scalar_function(_conn(db), name, Int32(nargs), deterministic,
                                         UInt(key), cb, vd)
  check(code, err)
  return name
end
