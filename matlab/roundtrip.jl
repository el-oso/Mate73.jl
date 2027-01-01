# Both directions against MATLAB itself, which is the only reader that can say whether MATLAB
# opens a file.
#
#   julia --project=. matlab/roundtrip.jl write     # writes matlab/ours.mat
#   matlab -batch "addpath('matlab'); check_ours"   # checks it, then writes matlab/theirs.mat
#   julia --project=. matlab/roundtrip.jl read      # all the files must read the same
#
# `check_ours.m` builds the same values, so a variable added here must be added there.

using Mate73

const OURS = joinpath(@__DIR__, "ours.mat")
const THEIRS = joinpath(@__DIR__, "theirs.mat")

"Numbers deflate cannot shrink, from a generator that is exact in MATLAB's doubles too."
function noise(n::Int)
    x = 1
    return UInt16[(x = mod(x * 16807, 2147483647); mod(x, 65536)) for _ in 1:n]
end

function writeours()
    # Names MATLAB may not take; `check_ours.m` prints what becomes of them.
    matwrite(joinpath(@__DIR__, "names.mat"), "a"^64 => 1.0, "s" => Dict("_x" => 1.0, "b"^64 => 2.0))
    return matwrite(
        OURS,
        "scalar" => 2.5,
        "single_" => Float32[1.5 2.5],
        "int8_" => Int8[-1 2], "int16_" => Int16[-1 2], "int32_" => Int32[-1 2], "int64_" => Int64[-1 2],
        "uint8_" => UInt8[1 2], "uint16_" => UInt16[1 2], "uint32_" => UInt32[1 2], "uint64_" => UInt64[1 2],
        "flags" => [true false; false true],
        "text" => "hello wörld",
        "empty" => zeros(0, 3),
        "emptytext" => "",
        "emptyflags" => Matrix{Bool}(undef, 0, 2),
        "emptyint" => Matrix{Int16}(undef, 3, 0),
        "emptysingle" => Matrix{Float32}(undef, 0, 1),
        "emptycomplex" => Matrix{ComplexF64}(undef, 0, 3),
        "emptynd" => Array{Float64}(undef, 2, 0, 4),
        "charsnd" => reshape(collect("abcdef"), 1, 3, 2),
        "emoji" => "a😀b",
        "cfg" => (gain = 2.5, mode = "fast", on = true, limits = (lo = 1.0, hi = 10.0)),
        "runs" => ([1.0 2.0], "second", (name = "third", ok = true)),
        # Large enough to be compressed. `deep` has more chunks than one index node holds.
        "big" => zeros(1000, 1000),
        "deep" => Float64[mod(i + 3j, 1000) for i in 1:3000, j in 1:1500],
        "tall" => Float64[mod(i, 100) for i in 1:200_003, _ in 1:1],
        "cube" => Int32[mod(i + j * k, 100) for i in 1:60, j in 1:70, k in 1:80],
        "bigflags" => [iszero(mod(i * j, 7)) for i in 1:500, j in 1:301],
        "longtext" => repeat("hello wörld ", 5000),
        # Repeats 4096 bytes apart after noise: some chunks skip shuffle and some do not.
        "turns" => repeat([Float64.(noise(8192)); repeat(Float64.(noise(512)), 48)], 3)[:, :],
        "dict" => Dict("a" => 1.0, "b" => "two"),
        "nofields" => (;),
        "emptydict" => Dict{String, Any}(),
        "nostructs" => Matrix{Dict{String, Any}}(undef, 0, 0),
        "cellnd" => reshape(Any[1.0, "b", 3.0, "d", 5.0, "f", 7.0, "h"], 2, 2, 2),
        "emptycell" => Array{Any}(undef, 0, 0),
        "chars" => ['a' 'b'; 'c' 'd'],
        "manyfields" => NamedTuple(Symbol("f", i) => Float64(i) for i in 1:200),
        # The names of the fields take more than one block of the file.
        "manystructs" => Any[(q = Float64(i), p = 1.0) for _ in 1:1, i in 1:3000],
        "z" => [1.0 + 2.0im 3.0 - 4.0im],
        "zsingle" => ComplexF32[1 + 2im; 3 - 4im;;],
        "zint" => Complex{Int16}[1 + 2im 3 - 4im],
        "zbig" => [complex(mod(i, 100), mod(j, 7)) * 1.0 for i in 1:500, j in 1:300],
        "rank10" => reshape(collect(1.0:16.0), 1, 2, 1, 1, 2, 1, 2, 1, 1, 2),
        "zerod" => fill(4.0),
        "vec_" => [1.0, 2.0, 3.0],
        "vec_empty" => Float64[],
        "vec_long" => Float64[mod(i, 100) for i in 1:50_000],
        "incell" => (zeros(200, 200), "b"),
        # Chunks deflate shrinks, then chunks it does not.
        "mixed" => vcat(zeros(UInt16, 100_000), noise(100_000))[:, :],
    )
end

function compare()
    ours, theirs = matread(OURS), matread(THEIRS)
    keys(ours) == keys(theirs) ||
        error("the files hold different names: ", symdiff(keys(ours), keys(theirs)))
    # MATLAB has no arrays of one dimension, so a `Vector` comes back from it as one column.
    shape(k, x) = startswith(k, "vec_") ? vec(x) : x
    # Two dictionaries are equal whatever the order of their keys.
    order(x) = x isa AbstractDict ? [k => order(v) for (k, v) in x] : nothing
    same(a, b) = isequal(a, b) && typeof(a) == typeof(b) && isequal(order(a), order(b))
    bad = [k for k in keys(ours) if !same(shape(k, ours[k]), shape(k, theirs[k]))]
    isempty(bad) || error("these read differently from MATLAB's file: ", bad)
    println("all ", length(ours), " variables agree")
    # Ours after `check_ours.m` has had MATLAB add to it and change it.
    edited = matread(joinpath(@__DIR__, "edited.mat"))
    want = copy(ours)
    want["cfg"] = merge(ours["cfg"], typeof(ours["cfg"])("extra" => "new"))
    want["text"] = "replaced"
    want["scalar"] = [3.0;;]
    want["later"] = reshape(Any[[1.0;;], "b"], 1, 2)
    want["tall"][3] = 77
    want["deep"][2:3, 5] = [8, 9]
    bad = [k for k in keys(want) if !(haskey(edited, k) && same(want[k], edited[k]))]
    isempty(bad) || error("these read wrong after MATLAB edited the file: ", bad)
    size(edited["added"]) == (40, 40) || error("the variable MATLAB added is not there")
    println("and so do they after MATLAB edits the file")
    # Values only MATLAB writes.
    f = matopen(joinpath(@__DIR__, "special.mat"))
    matread(f, "present") == ["a" "b"] || error("a string array reads wrong")
    message = try
        string("the value ", matread(f, "missingtext"))
    catch e
        sprint(showerror, e)
    end
    occursin("<missing>", message) || error("a missing string gives: ", message)
    matread(joinpath(@__DIR__, "tagged.mat"))["tagged"] == UInt32[0xdd000000 2 1 1 1 1] ||
        error("numbers that start like an object read wrong")
    message = try
        string("the value ", typeof(matread(joinpath(@__DIR__, "linked.mat"))))
    catch e
        sprint(showerror, e)
    end
    occursin("contains itself", message) || error("objects that hold each other give: ", message)
    println("file sizes: Mate73 ", filesize(OURS), ", MATLAB ", filesize(THEIRS))
    return nothing
end

if ARGS == ["write"]
    writeours()
elseif ARGS == ["read"]
    compare()
else
    error("usage: roundtrip.jl write|read")
end
