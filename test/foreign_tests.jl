# Files that other HDF5 tools write or change, and values that only look like MATLAB's own.

@testitem "attributes kept outside the header still count" begin
    using Mate73
    import HDF5

    path = joinpath(mktempdir(), "a.mat")
    matwrite(path, "e" => zeros(0, 3), "b" => [true false], "t" => "héllo", "s" => (z = 1.0, a = 2.0))
    # 200 take more than one index node. One past 4096 bytes is kept by itself in the file.
    for n in (9, 200)
        HDF5.h5open(path, "r+") do h
            for k in ("e", "b", "t", "s"), i in 1:n
                haskey(HDF5.attributes(h[k]), "note$i") || (HDF5.attributes(h[k])["note$i"] = i)
            end
            haskey(HDF5.attributes(h["b"]), "long") || (HDF5.attributes(h["b"])["long"] = zeros(1000))
        end
        d = matread(path)
        @test d["e"] == zeros(0, 3) && size(d["e"]) == (0, 3)
        @test d["b"] == [true false] && eltype(d["b"]) == Bool
        @test d["t"] == "héllo"
        @test collect(keys(d["s"])) == ["z", "a"]
        @test matclass(matopen(path), "b") == Mate73.MAT_LOGICAL
    end
end

@testitem "text stored another way reads right or not at all" begin
    using Mate73
    import HDF5
    using HDF5: API

    path = joinpath(mktempdir(), "t.mat")
    function text(h, name, type, units)
        ds = HDF5.create_dataset(h, name, HDF5.Datatype(API.h5t_copy(type)), HDF5.dataspace(units))
        HDF5.write_dataset(ds, HDF5.datatype(units), units)
        HDF5.attributes(ds)["MATLAB_class"] = "char"
        HDF5.attributes(ds)["MATLAB_int_decode"] = Int32(2)
        return nothing
    end
    HDF5.h5open(path, "w") do h
        text(h, "big", API.H5T_STD_U16BE, UInt16['a' 'b' 'c'])
        text(h, "signed", API.H5T_STD_I16LE, Int16['a' 'b' 'c'])
        text(h, "bytes", API.H5T_STD_U8LE, UInt8[0x68 0xe9 0x6c])
    end
    f = matopen(path)
    for T in (String, Matrix{Char})
        @test_throws "most significant byte first" matread(f, "big", T)
        @test_throws "unsigned" matread(f, "signed", T)
    end
    @test matread(f, "bytes") == "hél"
    @test matread(f, "bytes", Matrix{Char}) == ['h' 'é' 'l']
end

@testitem "only a pair of like numbers is complex" begin
    using Mate73
    import HDF5

    path = joinpath(mktempdir(), "c.mat")
    HDF5.h5open(path, "w") do h
        h["mixed"] = [(r = 1.5f0, i = Int32(7))]
        h["point"] = [(x = 1.5, y = 2.5)]
        h["three"] = [(r = 1.5, i = 2.5, j = 3.5)]
        h["z"] = [1.5 + 2.5im]
        h["zi"] = [(real = Int16(1), imag = Int16(-2))]
    end
    f = matopen(path)
    for (name, T) in ("mixed" => ComplexF32, "point" => ComplexF64)
        @test_throws "does not read" matread(f, name)
        @test_throws "not complex numbers" matread(f, name, Vector{T})
    end
    @test_throws "does not read" matread(f, "three")
    @test matread(f, "z") == [1.5 + 2.5im]
    @test matread(f, "zi") == Complex{Int16}[1 - 2im]
end

@testitem "numbers that start like an object are numbers" begin
    using Mate73

    path = joinpath(mktempdir(), "n.mat")
    x = UInt32[0xdd000000 2 1 1 1 1]
    matwrite(path, "x" => x, "y" => permutedims(x))
    f = matopen(path)
    @test matclass(f, "x") == Mate73.MAT_UINT32
    @test matobjectclass(f, "x") == ""
    @test matread(path) == Dict("x" => x, "y" => permutedims(x))
end

@testitem "text of several pages keeps its shape" begin
    using Mate73

    dir = mktempdir()
    a, b = joinpath(dir, "a.mat"), joinpath(dir, "b.mat")
    pages = reshape(collect("abcdef"), 1, 3, 2)
    row = reshape(collect("abc"), 1, 3, 1)
    matwrite(a, "p" => pages, "r" => row)
    d = matread(a)
    @test d["p"] == pages
    @test d["r"] == "abc"
    @test_throws "not a 1xN char array" matread(matopen(a), "p", String)
    matwrite(b, d)
    @test matread(b)["p"] == pages
end

@testitem "a link to a path is listed, and an error to read" begin
    using Mate73
    import HDF5

    dir = mktempdir()
    # The earliest format keeps links in a local heap, the other in messages.
    for (i, libver) in enumerate((:earliest, :latest))
        path = joinpath(dir, "l$i.mat")
        HDF5.h5open(path, "w"; libver_bounds = (libver, :latest)) do h
            h["x"] = [1.0]
            HDF5.API.h5l_create_soft("/x", h, "soft", HDF5.API.H5P_DEFAULT, HDF5.API.H5P_DEFAULT)
        end
        f = matopen(path)
        @test sort(keys(f)) == ["soft", "x"]
        @test matread(f, "x") == [1.0]
        @test matclass(f, "soft") == Mate73.MAT_UNSUPPORTED
        @test_throws "not followed" matread(f, "soft")
        @test_throws "not followed" matread(path)
    end
end

@testitem "a file of another version is named as one" begin
    using Mate73

    path = joinpath(mktempdir(), "v5.mat")
    write(path, rpad("MATLAB 5.0 MAT-file", 200))
    @test_throws "before 7.3" matopen(path)
    write(path, "")
    @test_throws "empty" matopen(path)
end

@testitem "several tasks can read the objects of one file" begin
    using Mate73

    path = joinpath(@__DIR__, "fixtures", "v7.3", "user_defined_classdefs.mat")
    want = matread(path)
    f = matopen(path)
    got = fetch.([Threads.@spawn(Dict(k => matread(f, k) for k in keys(f))) for _ in 1:8])
    @test all(isequal(want), got)
    @test length(f.mcos) == 1
end

@testitem "values MATLAB has no form for are named on write" begin
    using Mate73
    using OffsetArrays: OffsetArray

    path = joinpath(mktempdir(), "w.mat")
    @test_throws "as a String" matwrite(path, "q" => ['😀'])
    @test_throws "not valid UTF-8" matwrite(path, "q" => "a\xffb")
    @test_throws "a MATLAB name is text" matwrite(path, Dict(1 => 2.0))
    @test_throws "a MATLAB name is text" matwrite(path, "s" => Dict(1 => 2.0))
    @test_throws "too long" matwrite(path, "a"^70_000 => 1.0)
    @test !isfile(path)

    # Half of a pair is no character, but MATLAB can hold it, so it can be written again.
    lone = transcode(String, UInt16[0x61, 0xd83d])
    matwrite(path, "q" => lone)
    @test matread(path)["q"] == lone

    # Arrays with other indices hold the same values.
    matwrite(
        path, "c" => OffsetArray(['a', 'b'], -1:0), "v" => OffsetArray([1.0, 2.0], 5:6),
        "m" => OffsetArray(['a' 'b'; 'c' 'd'], 0:1, 0:1), "w" => view([1, 2, 3], 2:3),
    )
    d = matread(path)
    @test d["c"] == ['a', 'b']
    @test d["v"] == [1.0, 2.0]
    @test d["m"] == ['a' 'b'; 'c' 'd']
    @test d["w"] == [2, 3]
end

@testitem "a value that contains itself is an error" begin
    using Mate73
    import HDF5

    path = joinpath(mktempdir(), "loop.h5")
    HDF5.h5open(path, "w") do h
        g = HDF5.create_group(h, "s")
        g["a"] = [1.0]
        HDF5.API.h5l_create_hard(h, "s", g, "self", HDF5.API.H5P_DEFAULT, HDF5.API.H5P_DEFAULT)
        h["cell"] = [HDF5.Reference(h, "s/a"), HDF5.Reference(h, "s/a")]
    end
    f = matopen(path)
    @test_throws "contains itself" matread(f, "s")
    @test matread(f, "s/self/a") == [1.0]
    # The same value in two places is not a loop.
    @test matread(f, "cell") == [[1.0], [1.0]]
end
