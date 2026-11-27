    .text
    .globl extra_sources_answer
    .type extra_sources_answer, @function
extra_sources_answer:
    movq $17, %rax
    ret
    .section .note.GNU-stack,"",@progbits
