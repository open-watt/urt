module urt.platform;


// TODO: I'd like to wrangle some sort of 64bit version...


// Apply stuff is all separated... but a general Darwin would be nice
version (OSX)
    version = Darwin;
version (iOS)
    version = Darwin;
version (tvOS)
    version = Darwin;
version (watchOS)
    version = Darwin;
version (visionOS)
    version = Darwin;


// Platform identity -- specific chip name where known, generic fallback otherwise

version (ESP8266)           enum string Platform = "ESP8266";
else version (ESP32)        enum string Platform = "ESP32";
else version (ESP32_S2)     enum string Platform = "ESP32-S2";
else version (ESP32_S3)     enum string Platform = "ESP32-S3";
else version (ESP32_S31)    enum string Platform = "ESP32-S31";
else version (ESP32_C2)     enum string Platform = "ESP32-C2";
else version (ESP32_C3)     enum string Platform = "ESP32-C3";
else version (ESP32_C5)     enum string Platform = "ESP32-C5";
else version (ESP32_C6)     enum string Platform = "ESP32-C6";
else version (ESP32_H2)     enum string Platform = "ESP32-H2";
else version (ESP32_P4)     enum string Platform = "ESP32-P4";
else version (BL808_M0)     enum string Platform = "BL808-M0";
else version (BL808)        enum string Platform = "BL808";
else version (BL618)        enum string Platform = "BL618";
else version (BK7231N)      enum string Platform = "BK7231N";
else version (BK7231T)      enum string Platform = "BK7231T";
else version (BK7239N)      enum string Platform = "BK7239N";
else version (BK7258)       enum string Platform = "BK7258";
else version (AmebaD)       enum string Platform = "RTL8720DN";
else version (RP2040)       enum string Platform = "RP2040";
else version (RP2350)       enum string Platform = "RP2350";
else version (CH32V307)     enum string Platform = "CH32V307";
else version (MT7621)       enum string Platform = "MT7621";
else version (IPQ4018)      enum string Platform = "IPQ4018";
else version (IPQ6010)      enum string Platform = "IPQ6010";
else version (STM32F4)      enum string Platform = "STM32F4";
else version (STM32F7)      enum string Platform = "STM32F7";
else version (STM32H7)      enum string Platform = "STM32H7";
else version (Windows)      enum string Platform = "Windows";
else version (linux)        enum string Platform = "Linux";
else version (Darwin)       enum string Platform = "macOS";
else version (FreeBSD)      enum string Platform = "FreeBSD";
else version (FreeRTOS)     enum string Platform = "FreeRTOS";
else version (BareMetal)    enum string Platform = "bare-metal";
else version (FreeStanding) enum string Platform = "bare-metal";
else                        enum string Platform = "unknown";
