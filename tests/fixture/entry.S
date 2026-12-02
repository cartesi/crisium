// Entry of the fixture application: the machine starts here, at the start of RAM, in machine mode.
// Sets the stack and runs main, which never returns.

.section .text.init
.global _start
_start:
    la sp, stack_top
    call main
1:  j 1b
