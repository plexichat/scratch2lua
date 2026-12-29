/*
 * Definition of the WebAssembly exception tag the setjmp/longjmp lowering
 * throws with (WebAssembly/tool-conventions SetjmpLongjmp.md).  LLVM 22 makes
 * the tag an external symbol that the runtime has to define (llvm-project
 * PR 159143); older LLVM emits a weak definition in every object that throws,
 * which this strong definition replaces when both are linked.
 *
 * Clang 20 (Zig 0.15) emits that weak tag into every translation unit compiled
 * with these flags, including this one, so defining the strong tag here fails
 * with "symbol '__c_longjmp' is already defined".  Only emit it for LLVM 22+.
 */

#if __clang_major__ >= 22
__asm__(
    ".globl __c_longjmp\n"
    ".tagtype __c_longjmp i32\n"
    "__c_longjmp:\n");
#endif
