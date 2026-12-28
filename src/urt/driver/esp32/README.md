# ESP-IDF integration

The ESP SPI driver supports ESP-IDF 6.1.0 and 6.2.0. For ESP32-C5, C6 and P4,
set `ESP_IDF_LLD=1` before including `platforms.mk` to emit RISC-V relaxation
records. Select LLD separately in the consuming ESP-IDF project.

On C5 and C6, set `ESP_XIP_SAVE_RESTORE=1` alongside `ESP_IDF_LLD=1` only
when the application places the register helpers in flash. This disables
helper calls in `@critical` functions. Verify that all code and data reached
with the flash cache disabled, including callbacks, remain accessible.
