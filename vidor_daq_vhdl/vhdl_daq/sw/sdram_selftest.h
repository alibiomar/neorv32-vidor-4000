// SDRAM self-test for the XBUS window (MKR Vidor 4000, 8 MB @ 0xC0000000).
// Not compiled/run yet (no RISC-V toolchain / board access in the authoring session).
// Usage: call sdram_selftest() once from main() after UART init.
#ifndef SDRAM_SELFTEST_H
#define SDRAM_SELFTEST_H

#include <neorv32.h>
#include <stdint.h>

#define SDRAM_BASE   0xC0000000UL
#define SDRAM_SIZE   0x00800000UL          // 8 MB
#define SDRAM_WORDS  (SDRAM_SIZE / 4UL)

// returns number of errors (0 = pass)
static inline uint32_t sdram_selftest(void) {
  volatile uint32_t *w = (volatile uint32_t *)SDRAM_BASE;
  volatile uint8_t  *b = (volatile uint8_t  *)SDRAM_BASE;
  volatile uint16_t *h = (volatile uint16_t *)SDRAM_BASE;
  uint32_t err = 0, i, x;

  // SDRAM init takes ~200 us after reset; early access = bus error. Wait ~1 ms.
  neorv32_aux_delay_ms(neorv32_sysinfo_get_clk(), 1);

  // 1. walking address / data-bus test on first 4 KB
  for (i = 0; i < 1024; i++) { w[i] = 0xA5A50000UL ^ (i * 0x9E3779B1UL); }
  for (i = 0; i < 1024; i++) { if (w[i] != (0xA5A50000UL ^ (i * 0x9E3779B1UL))) { err++; } }

  // 2. byte / halfword lanes
  w[0] = 0x11223344UL;
  b[0] = 0xAA; if (w[0] != 0x112233AAUL) err++;
  b[3] = 0xBB; if (w[0] != 0xBB2233AAUL) err++;
  h[1] = 0xCCDD; if (w[0] != 0xCCDD33AAUL) err++;

  // 3. address-line test: one word per power of two
  for (x = 4; x < SDRAM_SIZE; x <<= 1) { w[x / 4] = (uint32_t)x ^ 0x5A5A5A5AUL; }
  for (x = 4; x < SDRAM_SIZE; x <<= 1) { if (w[x / 4] != ((uint32_t)x ^ 0x5A5A5A5AUL)) err++; }

  // 4. full 8 MB fill + verify (xorshift pattern)
  x = 0x1234ABCDUL;
  for (i = 0; i < SDRAM_WORDS; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; w[i] = x; }
  x = 0x1234ABCDUL;
  for (i = 0; i < SDRAM_WORDS; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; if (w[i] != x) err++; }

  neorv32_uart_printf(NEORV32_UART0, "SDRAM selftest: %u errors\n", err);
  return err;
}

#endif
