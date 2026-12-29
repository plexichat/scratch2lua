/*
 * Definition of the WebAssembly exception tag the setjmp/longjmp lowering
 * throws with (WebAssembly/tool-conventions SetjmpLongjmp.md).  LLVM 22 makes
 * the tag an external symbol that the runtime has to define (llvm-project
 * PR 159143); older LLVM emits a weak definition in every object that throws,
 * which this strong definition replaces when both are linked.
 */

__asm__(
    ".globl __c_longjmp\n"
    ".tagtype __c_longjmp i32\n"
    "__c_longjmp:\n");
