// ESP32 CAN node (TWAI) + SN65HVD230, 500 kbit/s. Talks to the Vidor FPGA CAN controller.
// Alert-driven (TWAI hardware interrupts). No polling of RX.
#include "driver/twai.h"

#define CAN_TX_PIN GPIO_NUM_5   // -> SN65HVD230 "D" (TXD)
#define CAN_RX_PIN GPIO_NUM_4   // <- SN65HVD230 "R" (RXD)

static uint32_t counter = 0;
static uint32_t rx_count = 0;
static uint32_t tx_ok = 0;
static uint32_t tx_fail_alerts = 0;
static uint32_t last_tx_ms = 0;
static uint32_t last_status_ms = 0;

static void send_frame() {
  twai_message_t m = {};
  m.identifier = 0x201;
  m.data_length_code = 8;
  m.data[0] = counter >> 24; m.data[1] = counter >> 16;
  m.data[2] = counter >> 8;  m.data[3] = counter;
  m.data[4] = 0xE5;
  counter++;
  esp_err_t r = twai_transmit(&m, 0);            // non-blocking
  if (r != ESP_OK && r != ESP_ERR_TIMEOUT) {     // TIMEOUT = TX queue full, expected without ACK
    Serial.printf("TX err %d\n", (int)r);
  }
}

void setup() {
  Serial.begin(115200);

  twai_general_config_t g = TWAI_GENERAL_CONFIG_DEFAULT(CAN_TX_PIN, CAN_RX_PIN, TWAI_MODE_NORMAL);
  g.rx_queue_len = 16;
  g.tx_queue_len = 4;
  g.alerts_enabled = TWAI_ALERT_RX_DATA | TWAI_ALERT_RX_QUEUE_FULL |
                     TWAI_ALERT_TX_SUCCESS | TWAI_ALERT_TX_FAILED |
                     TWAI_ALERT_ERR_PASS | TWAI_ALERT_ERR_ACTIVE |
                     TWAI_ALERT_BUS_OFF | TWAI_ALERT_BUS_RECOVERED;
  twai_timing_config_t t = TWAI_TIMING_CONFIG_500KBITS();
  twai_filter_config_t f = TWAI_FILTER_CONFIG_ACCEPT_ALL();

  if (twai_driver_install(&g, &t, &f) != ESP_OK) { Serial.println("TWAI install failed"); while (1) {} }
  if (twai_start() != ESP_OK)                    { Serial.println("TWAI start failed");   while (1) {} }
  Serial.println("TWAI started");
}

void loop() {
  // Sleeps until a TWAI interrupt raises an alert, or 20 ms (for the timers below).
  uint32_t alerts = 0;
  twai_read_alerts(&alerts, pdMS_TO_TICKS(20));

  if (alerts & TWAI_ALERT_RX_DATA) {
    twai_message_t rx;
    while (twai_receive(&rx, 0) == ESP_OK) {
      rx_count++;
      Serial.printf("RX id=0x%03X dlc=%d data=", (unsigned)rx.identifier, rx.data_length_code);
      for (int i = 0; i < rx.data_length_code; i++) Serial.printf("%02X ", rx.data[i]);
      Serial.println();
    }
  }
  if (alerts & TWAI_ALERT_TX_SUCCESS)    tx_ok++;
  if (alerts & TWAI_ALERT_TX_FAILED)     tx_fail_alerts++;
  if (alerts & TWAI_ALERT_ERR_PASS)      Serial.println("ALERT error-passive (no ACK?)");
  if (alerts & TWAI_ALERT_ERR_ACTIVE)    Serial.println("ALERT error-active");
  if (alerts & TWAI_ALERT_RX_QUEUE_FULL) Serial.println("ALERT rx queue full");

  // Bus-off recovery: start recovery, restart the driver when it reports recovered.
  if (alerts & TWAI_ALERT_BUS_OFF) {
    Serial.println("ALERT bus-off, recovering");
    twai_initiate_recovery();
  }
  if (alerts & TWAI_ALERT_BUS_RECOVERED) {
    Serial.println("ALERT recovered, restarting");
    twai_start();
  }

  if (millis() - last_tx_ms >= 100) {
    last_tx_ms = millis();
    send_frame();
  }

  if (millis() - last_status_ms >= 1000) {
    last_status_ms = millis();
    twai_status_info_t st;
    twai_get_status_info(&st);
    Serial.printf("STATUS state=%d tx_err=%u rx_err=%u queued=%u tx_ok=%u tx_failed=%u bus_err=%u rx_frames=%u\n",
                  (int)st.state, (unsigned)st.tx_error_counter, (unsigned)st.rx_error_counter,
                  (unsigned)st.msgs_to_tx, (unsigned)tx_ok, (unsigned)st.tx_failed_count,
                  (unsigned)st.bus_error_count, (unsigned)rx_count);
  }
}