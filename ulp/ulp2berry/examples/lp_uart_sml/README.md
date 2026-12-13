| Supported Targets | ESP32-C5 | ESP32-C6 | ESP32-P4 |
| ----------------- | -------- | -------- | -------- |

# LP UART SML Example

The LP core reads SML telegrams (smart-meter IR head) from the LP UART, parses them with
[sml_parser](https://github.com/olliiiver/sml_parser) and stores the values of up to 9 configured
OBIS codes in LP RAM. Tasmota/Berry reads the values and edits the OBIS table through `ULP.get_mem/set_mem`.

## Wiring

| | ESP32-C6 / C5 | ESP32-P4 |
|---|---|---|
| LP UART RX (meter IR head TX) | GPIO4 | GPIO15 |
| LP UART TX (unused) | GPIO5 | GPIO14 |

The LP UART pins are fixed (IOMUX); the driver rejects any other pin. **9600 baud, 8N1** (the usual SML setting).

### Loopback demo without a meter

`sml_test_send` (Berry: `lp_uart_sml.lp_uart_sml.send_ehz_bin()`) opens an HP serial port with TX on **GPIO7**
and sends a recorded eHZ telegram. Bridge **GPIO7 -> GPIO4**. Expected values with the default table plus
`set_obis_config 2,01000f0700ff,27,-1`:

| index | OBIS | unit | value |
|---|---|---|---|
| 0 | 1-0:1.8.1 (`0100010801ff`) | 30 (Wh) | 123456.7 |
| 1 | 1-0:1.8.0 (`0100010800ff`) | 30 (Wh) | 2993.0 |
| 2 | 1-0:15.7.0 (`01000f0700ff`) | 27 (W) | 1213.3 |

The HP port (GPIO6/7) is only opened on the first `sml_test_send`.

## Tasmota commands

| command | |
|---|---|
| `get_obis_values` | table with values (JSON) |
| `get_obis_configs` / `get_obis_config <i>` | OBIS table |
| `set_obis_config <i>,<obis hex>,<unit>,<scaler>` | set entry `i` (0..8). Entry 9 is kept at unit 0 as table terminator |
| `get_obis_value <i>` | one value |
| `sml_test_send` | demo: send the test telegram on GPIO7 |

Web: `/lp_uart_sml` shows and edits the table.

## Build

Build the LP binary with ESP-IDF (`idf.py set-target esp32c6 && idf.py build`, or `run_docker.sh -p <path>`),
then render the Berry files with `ulp2berry -r -w`. Load the result manually first
(`br load("lp_uart_sml.autoexec.be")`); only rename it to `autoexec.be` once it has run cleanly.
