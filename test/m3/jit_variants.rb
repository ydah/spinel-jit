# One def called with arguments of several kinds: a variant for each kind
# that the profile saw, and the interpreter for the others

def double(x) = x * 2
def pick(flag, a, b) = flag ? a : b
def label(s, n) = "#{s}-#{n}"
def sym_name(s) = s.to_s.upcase

p double(21), double(1.25), double("ab"), double([1, 2])
p pick(true, 1, 2), pick(false, "a", "b"), pick(nil, 1.0, 2.0)
p label("x", 3), label("y", 2.5)
p sym_name(:abc)
p double(2**64)

# a String that the variant changes is the String of the caller
def shout!(s) = s << "!"
t = +"hey"
shout!(t)
p t

# an exception of a variant reaches a rescue of the program
def div(a, b) = a / b
begin
  div(1, 0)
rescue ZeroDivisionError => e
  p e.class, e.message
end
