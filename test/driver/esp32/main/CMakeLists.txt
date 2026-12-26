idf_component_register(SRCS "wake.c" INCLUDE_DIRS ".")
get_filename_component(urt "${CMAKE_CURRENT_SOURCE_DIR}/../../../.." ABSOLUTE)
set(obj "${CMAKE_CURRENT_BINARY_DIR}/switch.o")
set(driver "${urt}/src/urt/driver/freertos/fibre.d")
add_custom_command(OUTPUT "${obj}"
    COMMAND ldc2 -I${urt}/config -I${urt}/src -preview=bitfields -preview=rvaluerefparam -preview=in
        -d-version=FreeRTOS -d-version=Embedded -d-version=Espressif -d-version=CRuntime_Picolibc
        -d-version=ESP32_C3 -d-version=NoExceptions --fno-exceptions --fno-moduleinfo -defaultlib= -mtriple=riscv32-unknown-elf
        -mattr=+m,+c -mabi=ilp32 -emulated-tls -release -Oz -c -singleobj
        "${driver}" "${CMAKE_CURRENT_SOURCE_DIR}/handoff.d" -of=${obj}
    DEPENDS "${driver}" handoff.d "${urt}/src/urt/internal/sys/freertos/package.d" VERBATIM)
target_sources(${COMPONENT_LIB} PRIVATE "${obj}")
