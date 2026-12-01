#include <neorv32.h>
#include <stdint.h>

#define XBUS_DAQ_BASE   ((volatile uint32_t*)0xF0000000UL)

// Word indices (byte offset = index * 4). Must match neorv32_daq_xbus.vhd.
enum {
  CAN_STATUS    = 0,
  CAN_ID        = 1,
  CAN_FLAGS     = 2,
  CAN_DATA_HI   = 3,
  CAN_DATA_LO   = 4,
  CAN_POP       = 5,
  CAN_ERR       = 6,
  CAN_CTRL      = 7,
  SPI_TX0       = 8,   // write: start 32-bit transfer with CS n (words 8..15)
  SPI_BUSY      = 8,   // read: bit n = channel n busy
  SPI_DONE      = 9,   // read: bit n = channel n finished
  SPI_RX0       = 16,  // read: last result per channel (words 16..23)
  CAN_BAUD      = 24,
  CAN_TX_ID     = 25,
  CAN_TX_FLAGS  = 26,
  CAN_TX_HI     = 27,
  CAN_TX_LO     = 28,
  CAN_TX_CMD    = 29,
  SPI_CFG       = 30,  // [0] CPOL [1] CPHA [2] CS_HOLD [13:8] NBITS [31:16] DIV
  CAN_RXE       = 31,
  HANDSHAKE     = 34
};

#define CAN_ST_RX_AVAIL  (1UL << 0)
#define CAN_ST_TX_BUSY   (1UL << 2)
#define CAN_TX_START     (1UL << 0)
#define CAN_ERR_ALL      0x1FFUL

// CAN_CTRL: [0] IRQ_RX_EN [1] IRQ_ERR_EN [2] IRQ_TX_EN [3] ACK_EN (must stay 1)
#define CAN_CTRL_IRQ     0x0BUL   // RX irq + ERR irq + ACK_EN

// SCLK = 24 MHz / (2 * (div + 1)). div=3 -> 3 MHz.
#define SPI_CFG_VAL(div, nbits, cpol, cpha, hold) \
  (((uint32_t)(div) << 16) | ((uint32_t)((nbits) & 0x3FU) << 8) | \
   ((uint32_t)(hold) << 2) | ((uint32_t)(cpha) << 1) | (uint32_t)(cpol))

// ---------------------------------------------------------------------------
// SENSOR CONFIG: edit this block for any SPI sensor. Firmware only reads raw words.
// ---------------------------------------------------------------------------
#define SPI_ENABLE         0                                  // 0 = skip SPI (CAN bring-up)
#define SENSOR_CH_COUNT    8                                  // CS lines in use (1..8)
#define SENSOR_INIT_CFG    SPI_CFG_VAL(3, 16, 1, 1, 0)        // SPI format for the init words
#define SENSOR_CFG         SPI_CFG_VAL(3, 32, 1, 1, 0)        // SPI format for reads: div, nbits, cpol, cpha, cs_hold

// Init: words sent once per channel at boot (right-aligned in SENSOR_INIT_CFG nbits).
// A sensor that powers up in standby stays silent until it gets its start command.
#define SENSOR_INIT_COUNT  3
static const uint32_t sensor_init_tx[SENSOR_INIT_COUNT] = { 0x310BUL, 0x2C0DUL, 0x2D08UL };

// Read: words clocked out per sample. MISO only drives data after a READ command,
// so the dummy 0x00000000 (a write on most parts) returns nothing.
#define SENSOR_READS       2
static const uint32_t sensor_read_tx[SENSOR_READS] = { 0xF2000000UL, 0xF5000000UL };

#define SPI_TIMEOUT        100000UL

static inline uint32_t daq_read(unsigned reg) {
  return XBUS_DAQ_BASE[reg];
}

static inline void daq_write(unsigned reg, uint32_t value) {
  XBUS_DAQ_BASE[reg] = value;
}

// ---------------------------------------------------------------------------
// CAN RX: interrupt-driven. ISR drains the HW FIFO into a ring buffer.
// ISR is the only producer, main is the only consumer.
// ---------------------------------------------------------------------------
typedef struct {
  uint32_t id, flags, hi, lo;
} can_frame_t;

#define CAN_RING_SIZE 64U                       // power of 2
static volatile can_frame_t can_ring[CAN_RING_SIZE];
static volatile uint32_t can_head = 0;          // written by ISR
static volatile uint32_t can_tail = 0;          // written by main
static volatile uint32_t can_err_acc = 0;       // sticky error bits seen by ISR
static volatile uint32_t can_ring_drops = 0;
static volatile uint32_t can_irq_count = 0;
static volatile uint32_t can_rx_total = 0;      // frames with ID 0x201 seen
static volatile uint32_t can_rx_gaps = 0;       // missing ESP32 counter values
static volatile uint32_t can_last_cnt = 0;
static volatile uint32_t can_have_cnt = 0;

static void can_isr(void) {
  can_irq_count++;

  // Drain RX FIFO.
  while (daq_read(CAN_STATUS) & CAN_ST_RX_AVAIL) {
    uint32_t next = (can_head + 1U) & (CAN_RING_SIZE - 1U);
    if (next != can_tail) {
      can_ring[can_head].id    = daq_read(CAN_ID);
      can_ring[can_head].flags = daq_read(CAN_FLAGS);
      can_ring[can_head].hi    = daq_read(CAN_DATA_HI);
      can_ring[can_head].lo    = daq_read(CAN_DATA_LO);
      if (can_ring[can_head].id == 0x201UL) {       // ESP32 frame: counter in bytes 0..3
        uint32_t c = can_ring[can_head].hi;
        if (can_have_cnt && c > can_last_cnt + 1U) can_rx_gaps += (c - can_last_cnt - 1U);  // c <= last: sender restarted, not a gap
        can_last_cnt = c;
        can_have_cnt = 1;
        can_rx_total++;
      }
      can_head = next;
    } else {
      can_ring_drops++;
    }
    daq_write(CAN_POP, 1UL);                    // release FIFO head
  }

  // Clear sticky error bits. This also drops the level IRQ.
  uint32_t e = daq_read(CAN_ERR);
  if (e) {
    can_err_acc |= e;
    daq_write(CAN_ERR, e & CAN_ERR_ALL);
  }
}

static int can_ring_pop(can_frame_t *f) {
  if (can_tail == can_head) return 0;
  f->id    = can_ring[can_tail].id;
  f->flags = can_ring[can_tail].flags;
  f->hi    = can_ring[can_tail].hi;
  f->lo    = can_ring[can_tail].lo;
  can_tail = (can_tail + 1U) & (CAN_RING_SIZE - 1U);
  return 1;
}

static void print_hex_u32(uint32_t value) {
  static const char digits[] = "0123456789abcdef";
  neorv32_uart_putc(NEORV32_UART0, '0');
  neorv32_uart_putc(NEORV32_UART0, 'x');
  for (int shift = 28; shift >= 0; shift -= 4) {
    neorv32_uart_putc(NEORV32_UART0, digits[(value >> shift) & 0xfU]);
  }
}

// Queue one CAN frame. Non-blocking: returns 0 if the TX engine is busy.
static int can_send(uint32_t id, uint32_t flags, uint32_t hi, uint32_t lo) {
  if (daq_read(CAN_STATUS) & CAN_ST_TX_BUSY) return 0;
  daq_write(CAN_TX_ID, id);
  daq_write(CAN_TX_FLAGS, flags);
  daq_write(CAN_TX_HI, hi);
  daq_write(CAN_TX_LO, lo);
  daq_write(CAN_TX_CMD, CAN_TX_START);
  return 1;
}

// One 32-bit SPI transfer on chip-select 'ch'. Returns 1 on success, rx in *rx.
static int spi_xfer(unsigned ch, uint32_t tx, uint32_t *rx) {
  uint32_t t = SPI_TIMEOUT;
  while ((daq_read(SPI_BUSY) & 0xffU) != 0U) {
    if (--t == 0U) return 0;
  }
  daq_write(SPI_TX0 + ch, tx);
  t = SPI_TIMEOUT;
  while ((daq_read(SPI_DONE) & (1UL << ch)) == 0U) {
    if (--t == 0U) return 0;
  }
  *rx = daq_read(SPI_RX0 + ch);
  return 1;
}

// One sample: SENSOR_READS raw words from channel 'ch'. Returns 1 on success.
static int sensor_sample(unsigned ch, uint32_t out[SENSOR_READS]) {
  for (unsigned i = 0; i < SENSOR_READS; i++) {
    if (!spi_xfer(ch, sensor_read_tx[i], &out[i])) return 0;
  }
  return 1;
}

int main(void) {
  neorv32_rte_setup();
  neorv32_uart_setup(NEORV32_UART0, 115200, UART_RX_IRQ_NONE, UART_TX_IRQ_NONE);

  neorv32_uart0_puts("NEORV32_HANDSHAKE=N2RE\n");
  // CAN interrupt: machine external interrupt (MEI) <- daq irq_o.
  neorv32_rte_handler_install(TRAP_CODE_MEI, can_isr);
  daq_write(CAN_ERR, CAN_ERR_ALL);              // clear stale sticky bits
  daq_write(CAN_CTRL, CAN_CTRL_IRQ);
  neorv32_cpu_csr_set(CSR_MIE, 1U << CSR_MIE_MEIE);
  neorv32_cpu_csr_set(CSR_MSTATUS, 1U << CSR_MSTATUS_MIE);

#if SPI_ENABLE
  daq_write(SPI_CFG, SENSOR_INIT_CFG);
  for (unsigned ch = 0; ch < SENSOR_CH_COUNT; ch++) {
    for (unsigned i = 0; i < SENSOR_INIT_COUNT; i++) {
      uint32_t dummy;
      (void)spi_xfer(ch, sensor_init_tx[i], &dummy);
    }
  }
  daq_write(SPI_CFG, SENSOR_CFG);
#endif

  uint32_t phase = 0;
  while (1) {
    phase++;
    if ((phase % 10U) == 1U) {                    // Vidor test frame about once per second
      (void)can_send(0x123UL, 0x8UL, 0x464F4F42UL, phase / 10U);
    }

#if SPI_ENABLE
    neorv32_uart0_puts("SPI ");
    for (unsigned ch = 0; ch < SENSOR_CH_COUNT; ch++) {
      uint32_t w[SENSOR_READS];
      neorv32_uart_putc(NEORV32_UART0, '0' + ch);
      neorv32_uart_putc(NEORV32_UART0, '=');
      if (sensor_sample(ch, w)) {
        for (unsigned i = 0; i < SENSOR_READS; i++) {
          if (i) neorv32_uart_putc(NEORV32_UART0, '/');
          print_hex_u32(w[i]);
        }
      } else {
        neorv32_uart0_puts("TIMEOUT");
      }
      neorv32_uart_putc(NEORV32_UART0, ch == SENSOR_CH_COUNT - 1 ? '\n' : ',');
    }

#endif
    // Print frames the ISR collected.
    can_frame_t f;
    while (can_ring_pop(&f)) {
      neorv32_uart0_puts("CANRX ID=");
      print_hex_u32(f.id);
      neorv32_uart0_puts(" FLAGS=");
      print_hex_u32(f.flags);
      neorv32_uart0_puts(" DATA=");
      print_hex_u32(f.hi);
      neorv32_uart_putc(NEORV32_UART0, ':');
      print_hex_u32(f.lo);
      neorv32_uart_putc(NEORV32_UART0, '\n');
    }

    // Snapshot and clear ISR error accumulator.
    neorv32_cpu_csr_clr(CSR_MSTATUS, 1U << CSR_MSTATUS_MIE);
    uint32_t err_seen = can_err_acc;
    can_err_acc = 0;
    neorv32_cpu_csr_set(CSR_MSTATUS, 1U << CSR_MSTATUS_MIE);

    neorv32_uart0_puts("CAN STATUS=");
    print_hex_u32(daq_read(CAN_STATUS));
    neorv32_uart0_puts(" ERR=");
    print_hex_u32(err_seen);
    neorv32_uart0_puts(" RXE=");
    print_hex_u32(daq_read(CAN_RXE));
    neorv32_uart0_puts(" IRQS=");
    print_hex_u32(can_irq_count);
    neorv32_uart0_puts(" DROPS=");
    print_hex_u32(can_ring_drops);
    neorv32_uart0_puts(" RX201=");
    print_hex_u32(can_rx_total);
    neorv32_uart0_puts(" GAPS=");
    print_hex_u32(can_rx_gaps);
    neorv32_uart_putc(NEORV32_UART0, '\n');

    neorv32_aux_delay_ms(neorv32_sysinfo_get_clk(), 100);
  }

  return 0;
}