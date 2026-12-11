#include <stdint.h>
#include "encoding.h"
#include "vector_macros.h"

/* This file covers testing related to VCSR and VNLCR CSRs using CSRRW/CSRRWI, CSRRS/CSRRSI and CSRRC/CSRRCI
 instructions.
 Tests 1 to 11 verify VCSR writes, set and clear and Tests 12 - 22 verify the same for VNLCR
 */

// Test normal write and read
void TEST_CASE1(void) {
  uint32_t expected =
      (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(expected));
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(1, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");
}

// test set
void TEST_CASE2(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t OR_val      = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected    = initial_val | OR_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrs x0, vcsr, %0" :: "r"(OR_val));
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(2, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

// test clear
void TEST_CASE3(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t CLEAR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected    = initial_val & ~CLEAR_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrc x0, vcsr, %0" :: "r"(CLEAR_val));
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(3, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

//check if old value is returned
void TEST_CASE4(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t CLEAR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected    = initial_val; // One can simply delete this but maintain the structure so its easy to follow
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrc %0, vcsr, %1" : "=r"(actual): "r"(CLEAR_val));

  XCMP(4, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

void TEST_CASE5(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t OR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected = initial_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrs %0, vcsr, %1" : "=r"(actual): "r"(OR_val));

  XCMP(5, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

void TEST_CASE6(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t OR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected = initial_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrw %0, vcsr, %1" : "=r"(actual): "r"(OR_val));

  XCMP(6, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

// immedaite vcsr tests
void TEST_CASE7(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t expected = 22u;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrwi x0, vcsr, 22");
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(7, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

void TEST_CASE8(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t new_val = 22u;
  uint32_t expected = initial_val | new_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrsi x0, vcsr, 22");
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(8, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

void TEST_CASE9(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t new_val = 22u;
  uint32_t expected = initial_val & ~new_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrci x0, vcsr, 22");
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(9, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

// this will be true for both csrrci and csrrsi as no write will take place since uimm is 0
void TEST_CASE10(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t expected = initial_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrci x0, vcsr, 0");
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(10, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

void TEST_CASE11(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t expected = 0;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vcsr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrwi x0, vcsr, 0");
  __asm__ volatile("csrrs %0, vcsr, x0" : "=r"(actual));

  XCMP(11, actual, expected);

  __asm__ volatile("csrwi vcsr, 0");

}

// repeat the same tests for vnlcr as done for vcsr
void TEST_CASE12(void) {
  uint32_t expected = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(expected));
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(12, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");
}

void TEST_CASE13(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t OR_val      = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected    = initial_val | OR_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrs x0, vnlcr, %0" :: "r"(OR_val));
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(13, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

void TEST_CASE14(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t CLEAR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected    = initial_val & ~CLEAR_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrc x0, vnlcr, %0" :: "r"(CLEAR_val));
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(14, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

//check if old value is returned
void TEST_CASE15(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t CLEAR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected    = initial_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrc %0, vnlcr, %1" : "=r"(actual): "r"(CLEAR_val));

  XCMP(15, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

void TEST_CASE16(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t OR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected = initial_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrs %0, vnlcr, %1" : "=r"(actual): "r"(OR_val));

  XCMP(16, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

void TEST_CASE17(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t OR_val   = (3u << 13) | (1u << 8) | (9u << 3) | (2u << 1) | 1u;
  uint32_t expected = initial_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrw %0, vnlcr, %1" : "=r"(actual): "r"(OR_val));

  XCMP(17, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

void TEST_CASE18(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t expected = 22u;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrwi x0, vnlcr, 22");
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(18, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

void TEST_CASE19(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t new_val = 22u;
  uint32_t expected = initial_val | new_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrsi x0, vnlcr, 22");
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(19, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

void TEST_CASE20(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t new_val = 22u;
  uint32_t expected = initial_val & ~new_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrci x0, vnlcr, 22");
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(20, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

// this will be true for both csrrci and csrrsi as no write will take place since uimm is 0
void TEST_CASE21(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t expected = initial_val;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrci x0, vnlcr, 0");
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(21, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}

void TEST_CASE22(void) {
  uint32_t initial_val = (5u << 13) | (9u << 8) | (17u << 3) | (2u << 1) | 1u;
  uint32_t expected = 0;
  uint32_t actual;

  __asm__ volatile("csrrw x0, vnlcr, %0" :: "r"(initial_val));
  __asm__ volatile("csrrwi x0, vnlcr, 0");
  __asm__ volatile("csrrs %0, vnlcr, x0" : "=r"(actual));

  XCMP(22, actual, expected);

  __asm__ volatile("csrwi vnlcr, 0");

}


int main(void) {
  INIT_CHECK();
  enable_vec();

  // VCSR extended field tests
  TEST_CASE1();
  TEST_CASE2();
  TEST_CASE3();
  TEST_CASE4();
  TEST_CASE5();
  TEST_CASE6();
  TEST_CASE7();
  TEST_CASE8();
  TEST_CASE9();
  TEST_CASE10();
  TEST_CASE11();

  // VNLCR tests
  TEST_CASE12();
  TEST_CASE13();
  TEST_CASE14();
  TEST_CASE15();
  TEST_CASE16();
  TEST_CASE17();
  TEST_CASE18();
  TEST_CASE19();
  TEST_CASE20();
  TEST_CASE21();
  TEST_CASE22();

  EXIT_CHECK();
}