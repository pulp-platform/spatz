#define __INT8__     0
#define __INT16__    1
#define __INT32__    2
#define __FP8__      4
#define __FP16__     5
#define __FP32__     6
#define __UINT8__    8
#define __UINT16__   9
#define __UINT32__  10
#define __FP8ALT__  12
#define __FP16ALT__ 13
#define __FP32ALT__ 14
#define CMUL_1 0
#define RMUL_1 0
#define CMUL_2 1
#define RMUL_2 1
#define CMUL_4 3
#define RMUL_4 3


//=============================================//
//           MATRIX MULTIPLICATIONS            //
//=============================================//
// Operand layouts: A rw = MxK, A cw = KxM, B rw = KxN, B cw = NxK, C rw = MxN, C cw = NxM
#define A_ROW_MAJOR    Arw
#define A_COLUMN_MAJOR Acw
#define B_ROW_MAJOR    Brw
#define B_COLUMN_MAJOR Bcw
#define C_ROW_MAJOR    Crw
#define C_COLUMN_MAJOR Ccw

// Function name: matmul_<SHAPE>_<Axw>_<Bxw>_<Cxw>_<DTA>_<DTB>_<DTC>
// (two levels so that the layout tokens are macro-expanded before being pasted)
#define MATMUL_NAME_(SHAPE,AL,BL,CL,DTA,DTB,DTC) \
    matmul_##SHAPE##_##AL##_##BL##_##CL##_##DTA##_##DTB##_##DTC
#define MATMUL_NAME(SHAPE,AL,BL,CL,DTA,DTB,DTC) \
    MATMUL_NAME_(SHAPE,AL,BL,CL,DTA,DTB,DTC)

#define matmul(SHAPE,A_LAYOUT,B_LAYOUT,C_LAYOUT,DTA,DTB,DTC,A,B,C,K,N,M,widening) \
    MATMUL_NAME(SHAPE,A_LAYOUT,B_LAYOUT,C_LAYOUT,DTA,DTB,DTC)(A,B,C,K,N,M,widening)

// X-macro list of the 24 (shape, layout) variants; X(shape,Axw,Bxw,Cxw,...) with the
// extra arguments forwarded unchanged. Keep in sync with the headers listed in
// kernels/matmul_layouts.inc (one header per entry here).
#define MATMUL_VARIANTS(X,...) \
    X(1x4,Acw,Brw,Crw,__VA_ARGS__) X(1x4,Arw,Bcw,Crw,__VA_ARGS__) \
    X(1x4,Acw,Brw,Ccw,__VA_ARGS__) X(1x4,Arw,Bcw,Ccw,__VA_ARGS__) \
    X(1x4,Acw,Bcw,Crw,__VA_ARGS__) X(1x4,Arw,Brw,Crw,__VA_ARGS__) \
    X(1x4,Arw,Brw,Ccw,__VA_ARGS__) X(1x4,Acw,Bcw,Ccw,__VA_ARGS__) \
    X(2x2,Acw,Brw,Crw,__VA_ARGS__) X(2x2,Arw,Bcw,Crw,__VA_ARGS__) \
    X(2x2,Acw,Brw,Ccw,__VA_ARGS__) X(2x2,Arw,Bcw,Ccw,__VA_ARGS__) \
    X(2x2,Acw,Bcw,Crw,__VA_ARGS__) X(2x2,Arw,Brw,Crw,__VA_ARGS__) \
    X(2x2,Arw,Brw,Ccw,__VA_ARGS__) X(2x2,Acw,Bcw,Ccw,__VA_ARGS__) \
    X(4x1,Acw,Brw,Crw,__VA_ARGS__) X(4x1,Arw,Bcw,Crw,__VA_ARGS__) \
    X(4x1,Acw,Brw,Ccw,__VA_ARGS__) X(4x1,Arw,Bcw,Ccw,__VA_ARGS__) \
    X(4x1,Acw,Bcw,Crw,__VA_ARGS__) X(4x1,Arw,Brw,Crw,__VA_ARGS__) \
    X(4x1,Arw,Brw,Ccw,__VA_ARGS__) X(4x1,Acw,Bcw,Ccw,__VA_ARGS__)

// X-macro list of the 11 datatype triples (DTA, DTB, DTC)
#define MATMUL_DTYPES(X) \
    X(INT8,INT8,INT32)     X(INT16,INT16,INT32)   X(INT32,INT32,INT32) \
    X(FP8,FP8,FP32)        X(FP16,FP16,FP32)      X(FP32,FP32,FP32) \
    X(FP8ALT,FP8ALT,FP32)  X(BF16,BF16,FP32) \
    X(UINT8,UINT8,UINT32)  X(UINT16,UINT16,UINT32) X(UINT32,UINT32,UINT32)

#define MATMUL_PROTO(SHAPE,AL,BL,CL,DTA,DTB,DTC) \
    void __attribute__ ((noinline)) MATMUL_NAME(SHAPE,AL,BL,CL,DTA,DTB,DTC)( \
        void* addrA, void* addrB, void* addrC, int K, int N, int M, int widening);
#define MATMUL_PROTO_DT(DTA,DTB,DTC) MATMUL_VARIANTS(MATMUL_PROTO,DTA,DTB,DTC)

// Declares all 3 shapes x 8 layouts x 11 datatypes = 264 prototypes
MATMUL_DTYPES(MATMUL_PROTO_DT)
