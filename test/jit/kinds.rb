def k_nil(x) = x
def k_bool(x) = x
def k_int(x) = x
def k_big(x) = x
def k_flt(x) = x
def k_str(x) = x
def k_sym(x) = x
def k_ary(x) = x
def k_hash(x) = x
def k_range(x) = x
def k_proc(x) = x
def k_class(x) = x
def k_obj(x) = x
def two(a, b) = a
class Foo; def self.s(a) = a.to_s; def i = 1; end
module Mo; def self.m = :m; end
k_nil(nil); k_bool(true); k_bool(false); k_int(1); k_big(2**70); k_flt(1.5); k_str("s"); k_sym(:s)
k_ary([1]); k_ary([1.0]); k_ary(["a"]); k_ary([:a]); k_ary([1, "a"])
k_hash({"a" => 1}); k_hash({a: 1}); k_hash({1 => 2})
k_range(1..2); k_proc(-> {}); k_class(String); k_obj(Object.new)
3.times { two(1, 2.0) }; two("a", nil)
Foo.s(1); Foo.new.i; Mo.m
def many(a) = a
[1, 1.0, "a", :a, nil, true, [1], {a: 1}, 1..2].each { |v| many(v) }
def t(a) = a
4.times.map { Thread.new { 1000.times { |i| t(i) } } }.each(&:join)
