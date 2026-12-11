# Defs that take objects of the classes of the kernel (test/kernel/app.rb).
# In the JIT-forced run of make test-host, their variants use the
# interface of the kernel: a call of a method of the kernel on such an
# object, or on its class, is a call of the kernel in C.

def bump_twice(c, k)
  c.bump(k)
  c.bump(k)
end
c = FxKernel.make("j")
p bump_twice(c, 2), c.n

def grown(s) = s.grow + 1
p grown(FxKernel.shape("q", 3))

def fresh(k) = FxKernel.make("m").bump(k)
p fresh(5)

# a method of the kernel that the interface does not have goes to the
# interpreter
def named(c) = c.name * 2
p named(c)

def same?(a, b) = a.equal?(b)
p same?(c, c), same?(c, FxKernel.make("j"))
