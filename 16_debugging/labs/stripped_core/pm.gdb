set pagination off
bt
info frame
print o
print *o
print c
info locals
frame 1
info locals
print i
print orders[i]
print $_siginfo._sifields._sigfault.si_addr
x/i $pc
frame 0
x/i $pc
info registers rax rdx
x/s stdout->_IO_buf_base
