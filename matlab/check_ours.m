% Load the file Mate73 wrote, compare it with the same values built here, then save those
% values so that Mate73 can read what MATLAB writes. See roundtrip.jl.

here = fileparts(mfilename('fullpath'));

e = struct();
e.scalar = 2.5;
e.single_ = single([1.5 2.5]);
e.int8_ = int8([-1 2]);   e.int16_ = int16([-1 2]);   e.int32_ = int32([-1 2]);   e.int64_ = int64([-1 2]);
e.uint8_ = uint8([1 2]);  e.uint16_ = uint16([1 2]);  e.uint32_ = uint32([1 2]);  e.uint64_ = uint64([1 2]);
e.flags = [true false; false true];
e.text = ['hello w' char(246) 'rld'];
e.empty = zeros(0, 3);
e.emptytext = '';
e.emptyflags = false(0, 2);
e.emptyint = zeros(3, 0, 'int16');
e.emptysingle = zeros(0, 1, 'single');
e.emptycomplex = zeros(0, 3);
e.emptynd = zeros(2, 0, 4);
e.charsnd = reshape('abcdef', [1 3 2]);
e.emoji = ['a' char([55357 56832]) 'b'];
e.cfg = struct('gain', 2.5, 'mode', 'fast', 'on', true, 'limits', struct('lo', 1, 'hi', 10));
e.runs = {[1 2], 'second', struct('name', 'third', 'ok', true)};
e.big = zeros(1000, 1000);
[i, j] = ndgrid(1:3000, 1:1500);
e.deep = mod(i + 3 * j, 1000);
e.tall = mod((1:200003)', 100);
[i, j, k] = ndgrid(1:60, 1:70, 1:80);
e.cube = int32(mod(i + j .* k, 100));
[i, j] = ndgrid(1:500, 1:301);
e.bigflags = mod(i .* j, 7) == 0;
e.longtext = repmat(['hello w' char(246) 'rld '], 1, 5000);
e.incell = {zeros(200, 200), 'b'};
x = 1;
noise = zeros(100000, 1, 'uint16');
for n = 1:100000
    x = mod(x * 16807, 2147483647);
    noise(n) = mod(x, 65536);
end
e.turns = repmat([double(noise(1:8192)); repmat(double(noise(1:512)), 48, 1)], 3, 1);
e.dict = struct('a', 1, 'b', 'two');
e.nofields = struct();
e.emptydict = struct();
e.nostructs = struct([]);
e.cellnd = reshape({1, 'b', 3, 'd', 5, 'f', 7, 'h'}, [2 2 2]);
e.emptycell = {};
e.chars = ['ab'; 'cd'];
for n = 1:200
    e.manyfields.(sprintf('f%d', n)) = n;
end
% The names of the fields take more than one block of the file.
e.manystructs = arrayfun(@(n) struct('q', n, 'p', 1), 1:3000, 'UniformOutput', false);
e.z = [1+2i, 3-4i];
e.zsingle = single([1+2i; 3-4i]);
e.zint = complex(int16([1 3]), int16([2 -4]));
[i, j] = ndgrid(1:500, 1:300);
e.zbig = complex(mod(i, 100), mod(j, 7));
e.rank10 = reshape(1:16, [1 2 1 1 2 1 2 1 1 2]);
e.zerod = 4;
e.vec_ = [1; 2; 3];
e.vec_empty = zeros(0, 1);
e.vec_long = mod((1:50000)', 100);
e.mixed = [zeros(100000, 1, 'uint16'); noise];

bad = differences(load(fullfile(here, 'ours.mat')), e);
fprintf('MATLAB %s reads %d of %d variables as written\n', version, numel(fieldnames(e)) - bad, numel(fieldnames(e)));

% MATLAB adds to a file, replaces what it holds and writes into the middle of an array.
edited = fullfile(here, 'edited.mat');
copyfile(fullfile(here, 'ours.mat'), edited);
want = e;
want.cfg.extra = 'new';
want.text = 'replaced';
want.added = magic(40);
save(edited, '-struct', 'want', 'cfg', 'text', 'added', '-append');
want.tall(3) = 77;
want.deep(2:3, 5) = [8; 9];
want.scalar = 3;
want.later = {1, 'b'};
m = matfile(edited, 'Writable', true);
m.tall(3, 1) = 77;
m.deep(2:3, 5) = [8; 9];
m.scalar = 3;
m.later = want.later;
clear m
badedits = differences(load(edited), want);
fprintf('after edits by MATLAB, %d of %d variables are right\n', numel(fieldnames(want)) - badedits, numel(fieldnames(want)));

save(fullfile(here, 'theirs.mat'), '-struct', 'e', '-v7.3');

% How this release stores a large array, to compare with what Mate73 writes.
for f = {'theirs.mat', 'ours.mat'}
    i = h5info(fullfile(here, f{1}), '/deep');
    filters = arrayfun(@(x) sprintf('%s(%s)', x.Name, num2str(double(x.Data(:)'))), i.Filters, 'UniformOutput', false);
    fprintf('%s: chunks of %s, %s\n', f{1}, mat2str(i.ChunkSize), strjoin(filters, ' then '));
end

% Names that are longer than some releases take, or that start with an underscore.
try
    n = load(fullfile(here, 'names.mat'));
    fprintf('variables: %s; fields: %s\n', strjoin(fieldnames(n), ', '), strjoin(fieldnames(n.s), ', '));
catch err
    fprintf('names.mat does not load: %s\n', err.message);
end

% Files with values Mate73 does not write, to check how it reads them.
missingtext = ["a" string(missing)];
present = ["a" "b"];
tagged = uint32([3707764736 2 1 1 1 1]);
save(fullfile(here, 'special.mat'), 'missingtext', 'present', 'tagged', '-v7.3');
s = load(fullfile(here, 'special.mat'));
fprintf('MATLAB reads a number list that looks like an object as a %s %s\n', class(s.tagged), mat2str(size(s.tagged)));
u.tagged = tagged;
save(fullfile(here, 'tagged.mat'), '-struct', 'u', '-v7.3');

% Two objects that hold each other.
one = Linked; two = Linked;
one.other = two; two.other = one;
save(fullfile(here, 'linked.mat'), 'one', '-v7.3');

% Whether an array can grow in place, which depends on how it was stored.
for f = {'theirs.mat', 'ours.mat'}
    grown = fullfile(here, 'grown.mat');
    copyfile(fullfile(here, f{1}), grown);
    try
        m = matfile(grown, 'Writable', true);
        m.tall(200004, 1) = 5;
        fprintf('%s: an array grows to %s\n', f{1}, mat2str(size(m, 'tall')));
    catch err
        fprintf('%s: an array does not grow: %s\n', f{1}, err.message);
    end
    clear m
    delete(grown);
end

assert(bad == 0 && badedits == 0, '%d variables differ, and %d after edits', bad, badedits);

% Print each variable that differs, and count them. A difference stops the script only at its
% end, since a run of this job is slow to repeat.
function bad = differences(d, e)
names = fieldnames(e);
assert(isequal(sort(names), sort(fieldnames(d))), 'the file holds different names');
bad = 0;
for n = 1:numel(names)
    want = e.(names{n});
    got = d.(names{n});
    if ~same(got, want)
        bad = bad + 1;
        fprintf('DIFFERS %s: %s %s, not %s %s\n', names{n}, class(got), mat2str(size(got)), class(want), mat2str(size(want)));
    end
end
end

% `isequal` takes 1, true and int32(1) for the same, and does not look at the order of fields, so
% both are compared all the way down.
function tf = same(a, b)
tf = strcmp(class(a), class(b)) && isequal(a, b);
if tf && iscell(a)
    tf = all(cellfun(@same, a(:), b(:)));
elseif tf && isstruct(a)
    tf = isequal(fieldnames(a), fieldnames(b));
    for f = fieldnames(a)'
        tf = tf && all(arrayfun(@(x, y) same(x.(f{1}), y.(f{1})), a(:), b(:)));
    end
end
end
