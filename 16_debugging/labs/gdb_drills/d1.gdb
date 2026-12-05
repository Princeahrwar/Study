set pagination off
info threads
thread apply all bt
thread 2
frame 3
print a
print a.__data.__owner
print b.__data.__owner
detach
