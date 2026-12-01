#include <wiring_private.h>
#include <VidorPeripherals.h>
#include <SPI.h>
#include "src/WiFiNINA.h"      // Vendored WiFiNINA 1.1.0 with the custom-bitstream patch
#include <string.h>
#include "project_secrets.h"

#define TDI 12
#define TDO 15
#define TCK 13
#define TMS 14
#define HEARTBEAT_PIN 7
#define AP_CHANNEL 6
#define TCP_PORT 5000
#define HTTP_PORT 80

#define no_data 0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, \
                0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, \
                0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, \
                0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, \
                0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF, \
                0xFF,0xFF,0xFF,0xFF,0x00,0x00,0x00,0x00
#define NO_BOOTLOADER no_data
#define NO_APP        no_data
#define NO_USER_DATA  no_data

__attribute__((used, section(".fpga_bitstream_signature")))
const unsigned char signatures[4096] = {
#include "signature.h"
};

__attribute__((used, section(".fpga_bitstream")))
const unsigned char bitstream[] = {
#include "app.h"
};

Uart FpgaUart(&sercom3, 0, 1, SERCOM_RX_PAD_0, UART_TX_PAD_2);
void SERCOM3_Handler() { FpgaUart.IrqHandler(); }

// ---------------------------------------------------------------------------
// WiFiNINA through the FPGA pass-through (SAMD SPI -> FPGA -> NINA-W102).
// Works only while the FPGA bitstream is loaded (bridge lives in the FPGA).
// ---------------------------------------------------------------------------
static bool     wifi_ok = false;
static uint32_t wifi_last_ms = 0;
static WiFiServer wifi_server(TCP_PORT);
static WiFiServer http_server(HTTP_PORT);
static WiFiClient wifi_client;
static bool tcp_client_connected = false;
static WiFiClient http_client;
static char http_request[96];
static size_t http_request_length = 0;
static size_t http_header_line_length = 0;
static bool http_request_overflow = false;
static bool http_request_line_complete = false;
static uint32_t http_last_activity_ms = 0;

static char uart_line[192];
static size_t uart_line_length = 0;
static char latest_can_status[192] = "Waiting for CAN status...";
static char latest_can_frame[96] = "No CAN frames received yet";

static bool wifi_init() {
  if (WiFi.status() == WL_NO_MODULE) {
    Serial.println("WiFi: no NINA module (check FPGA bridge and NINA wiring)");
    return false;
  }
  Serial.print("WiFi: NINA fw ");
  Serial.println(WiFi.firmwareVersion());

  uint8_t status = WiFi.beginAP(AP_SSID, AP_PASS, AP_CHANNEL);
  if (status != WL_AP_LISTENING) {
    Serial.print("WiFi: AP start failed, status ");
    Serial.println(status);
    return false;
  }

  wifi_server.begin();
  http_server.begin();
  Serial.print("WiFi: AP ");
  Serial.print(AP_SSID);
  Serial.print(" ready at ");
  Serial.print(WiFi.localIP());
  Serial.print(", HTTP port ");
  Serial.print(HTTP_PORT);
  Serial.print(", TCP port ");
  Serial.println(TCP_PORT);
  return true;
}

// Retry a failed AP start and recover if the NINA stops listening.
static void wifi_poll() {
  if (millis() - wifi_last_ms < 15000) return;
  wifi_last_ms = millis();

  if (wifi_ok && WiFi.status() != WL_AP_LISTENING) {
    Serial.println("WiFi: AP stopped; restarting");
    WiFi.end();
    wifi_ok = false;
    tcp_client_connected = false;
  }

  if (!wifi_ok) wifi_ok = wifi_init();
}

static void wifi_accept_client() {
  static uint32_t last_poll_ms = 0;
  if (millis() - last_poll_ms < 100) return;
  last_poll_ms = millis();

  if (!wifi_ok) return;

  if (wifi_client && !wifi_client.connected()) {
    wifi_client.stop();
    tcp_client_connected = false;
  }

  WiFiClient incoming = wifi_server.available();
  if (incoming) {
    if (wifi_client) wifi_client.stop();
    wifi_client = incoming;
    tcp_client_connected = true;
    Serial.println("WiFi: TCP client connected");
  }
}

static void capture_uart_line(uint8_t value) {
  if (value == '\r') return;

  if (value == '\n') {
    uart_line[uart_line_length] = '\0';
    if (strncmp(uart_line, "CAN STATUS=", 11) == 0) {
      strncpy(latest_can_status, uart_line, sizeof(latest_can_status) - 1);
      latest_can_status[sizeof(latest_can_status) - 1] = '\0';
    } else if (strncmp(uart_line, "CANRX ID=", 9) == 0) {
      strncpy(latest_can_frame, uart_line, sizeof(latest_can_frame) - 1);
      latest_can_frame[sizeof(latest_can_frame) - 1] = '\0';
    }
    uart_line_length = 0;
    return;
  }

  if (value >= 0x20 && value <= 0x7e && uart_line_length < sizeof(uart_line) - 1) {
    uart_line[uart_line_length++] = (char)value;
  }
}

static void http_write_json_string(WiFiClient &client, const char *value) {
  client.write((uint8_t)'"');
  while (*value) {
    uint8_t c = (uint8_t)*value++;
    if (c == '"' || c == '\\') client.write((uint8_t)'\\');
    if (c >= 0x20) client.write(c);
  }
  client.write((uint8_t)'"');
}

static void http_send_json(WiFiClient &client) {
  client.println(F("HTTP/1.1 200 OK"));
  client.println(F("Content-Type: application/json; charset=utf-8"));
  client.println(F("Cache-Control: no-store"));
  client.println(F("Connection: close"));
  client.println();
  client.print(F("{\"canStatus\":"));
  http_write_json_string(client, latest_can_status);
  client.print(F(",\"lastFrame\":"));
  http_write_json_string(client, latest_can_frame);
  client.println(F("}"));
}

static void http_send_page(WiFiClient &client) {
  client.println(F("HTTP/1.1 200 OK"));
  client.println(F("Content-Type: text/html; charset=utf-8"));
  client.println(F("Cache-Control: no-store"));
  client.println(F("Connection: close"));
  client.println();
  client.print(F(
    "<!doctype html><html lang='en'><head><meta charset='utf-8'>"
    "<meta name='viewport' content='width=device-width,initial-scale=1'>"
    "<title>Vidor DAQ</title><style>"
    "body{font:16px system-ui,sans-serif;background:#101820;color:#eef4f7;"
    "margin:0;padding:24px}main{max-width:760px;margin:auto}h1{font-size:1.6rem}"
    ".card{background:#1b2a34;border:1px solid #344955;border-radius:12px;"
    "padding:16px;margin:14px 0}.label{color:#9fc3d1;font-size:.9rem}"
    ".value{font:1rem ui-monospace,monospace;overflow-wrap:anywhere;margin-top:8px}"
    "#connection{color:#7ee0a1}#connection.error{color:#ff9b91}</style></head>"
    "<body><main><h1>Vidor DAQ</h1><p>Live FPGA CAN values "
    "<span id='connection'>Connecting...</span></p>"
    "<section class='card'><div class='label'>CAN status</div>"
    "<div class='value' id='canStatus'>Waiting for CAN status...</div></section>"
    "<section class='card'><div class='label'>Latest CAN frame</div>"
    "<div class='value' id='lastFrame'>No CAN frames received yet</div></section>"
    "</main><script>"
    "const connection=document.getElementById('connection');"
    "async function refresh(){try{const r=await fetch('/api',{cache:'no-store'});"
    "if(!r.ok)throw new Error('HTTP '+r.status);const d=await r.json();"
    "document.getElementById('canStatus').textContent=d.canStatus;"
    "document.getElementById('lastFrame').textContent=d.lastFrame;"
    "connection.textContent='(live)';connection.classList.remove('error');"
    "}catch(e){connection.textContent='(reconnecting)';"
    "connection.classList.add('error');}finally{setTimeout(refresh,1000);}}"
    "refresh();</script></body></html>"
  ));
}

static void http_send_not_found(WiFiClient &client) {
  client.println(F("HTTP/1.1 404 Not Found"));
  client.println(F("Content-Type: text/plain; charset=utf-8"));
  client.println(F("Connection: close"));
  client.println();
  client.println(F("Not found"));
}

static void http_reset_client() {
  http_client.stop();
  http_request_length = 0;
  http_header_line_length = 0;
  http_request_overflow = false;
  http_request_line_complete = false;
}

static void http_poll() {
  if (!wifi_ok) return;

  if (http_client && !http_client.connected()) {
    http_reset_client();
  }

  if (!http_client) {
    WiFiClient incoming = http_server.available();
    if (!incoming) return;
    http_client = incoming;
    http_last_activity_ms = millis();
  }

  if (millis() - http_last_activity_ms > 3000) {
    http_reset_client();
    return;
  }

  unsigned int budget = 256;
  while (budget-- && http_client.available()) {
    int input = http_client.read();
    if (input < 0) break;
    http_last_activity_ms = millis();
    char c = (char)input;

    if (!http_request_line_complete) {
      if (c == '\n') {
        http_request[http_request_length] = '\0';
        http_request_line_complete = true;
      } else if (c != '\r') {
        if (http_request_length < sizeof(http_request) - 1) {
          http_request[http_request_length++] = c;
        } else {
          http_request_overflow = true;
        }
      }
      continue;
    }

    if (c == '\n') {
      if (http_header_line_length == 0) {
        if (http_request_overflow) {
          http_client.println(F("HTTP/1.1 414 URI Too Long"));
          http_client.println(F("Connection: close"));
          http_client.println();
        } else if (strncmp(http_request, "GET /api ", 9) == 0) {
          http_send_json(http_client);
        } else if (strncmp(http_request, "GET / ", 6) == 0) {
          http_send_page(http_client);
        } else {
          http_send_not_found(http_client);
        }
        http_reset_client();
        return;
      }
      http_header_line_length = 0;
    } else if (c != '\r' && http_header_line_length < 256) {
      http_header_line_length++;
    }
  }
}

static int fpga_rc = -99;

void setup() {
  // Starts 48 MHz clock on pin 30 and sends the Virtual JTAG command
  // to the factory bootloader to load the user bitstream from QSPI flash
  fpga_rc = FPGA.begin();
  delay(1000);

  // Release JTAG pins so the FPGA design owns them
  pinMode(TDO, INPUT);
  pinMode(TMS, INPUT);
  pinMode(TDI, INPUT);
  pinMode(TCK, INPUT);

  for (int p = 1; p <= 3; p++) pinMode(p, INPUT);

  Serial.begin(115200);
  Serial.print("FPGA.begin()="); Serial.println(fpga_rc);
  pinPeripheral(0, PIO_SERCOM);
  FpgaUart.begin(115200);

  uint32_t t0 = millis();
  while (!Serial && (millis() - t0 < 3000)) { }

  pinMode(HEARTBEAT_PIN, INPUT);
#if (LED_BUILTIN != HEARTBEAT_PIN)
  pinMode(LED_BUILTIN, OUTPUT);
#endif

  // Probe the NINA module and start the documented access point.
  delay(500);
  wifi_ok = wifi_init();
  wifi_last_ms = millis();
}

void loop() {
  static uint32_t rx_bytes = 0;
  static uint32_t last_ms = 0;

#if (LED_BUILTIN != HEARTBEAT_PIN)
  digitalWrite(LED_BUILTIN, digitalRead(HEARTBEAT_PIN));
#endif

  wifi_accept_client();

  while (FpgaUart.available()) {
    int value = FpgaUart.read();
    if (value < 0) break;
    uint8_t byte_value = (uint8_t)value;
    Serial.write(byte_value);
    if (tcp_client_connected) wifi_client.write(byte_value);
    capture_uart_line(byte_value);
    rx_bytes++;
  }

  // Count heartbeat edges: toggling = FPGA design running; constant = not running.
  static int d7_last = -1;
  static uint32_t d7_edges = 0;
  int d7 = digitalRead(HEARTBEAT_PIN);
  if (d7_last >= 0 && d7 != d7_last) d7_edges++;
  d7_last = d7;

  wifi_poll();
  http_poll();

  if (millis() - last_ms >= 1000) {
    last_ms = millis();
    Serial.print("SAMD alive, D7=");
    Serial.print(d7);
    Serial.print(", D7 edges/s=");
    Serial.print(d7_edges);
    Serial.print(", FPGA UART bytes=");
    Serial.println(rx_bytes);
    d7_edges = 0;
  }
}