# 電子紙字型：建置時從 ui_draw.c 的字串常值抽字，用 macOS CoreText 轉成點陣（ADR 0009）。
# 產物只在 build 目錄（系統字型不進版控）；改了 ui_draw.c 或腳本會自動重產。
set(EPD_FONT_C "${CMAKE_CURRENT_BINARY_DIR}/epd_font.c")
# 電子紙波形表：建置時從官方範例抽出（先跑 scripts/fetch-reference.sh），不進版控。
set(EPD_LUT_H "${CMAKE_CURRENT_BINARY_DIR}/epd_lut.h")
set(EPD_LUT_SCRIPT "${CMAKE_CURRENT_LIST_DIR}/../../../scripts/make-epd-lut.py")
set(EPD_FONT_SCRIPT "${CMAKE_CURRENT_LIST_DIR}/../../../scripts/make-epd-font.swift")

idf_component_register(SRCS "main.c" "ble.c" "audio.c" "board.c" "power.c" "display.c" "epd.c" "ui_draw.c" "testcmd.c" "${EPD_FONT_C}" "${EPD_LUT_H}"
                       INCLUDE_DIRS "." "${CMAKE_CURRENT_BINARY_DIR}"
                       REQUIRES bap_proto bap_device codec_board espressif__esp_codec_dev bt nvs_flash fatfs
                                sdmmc esp_driver_gpio esp_driver_i2c esp_driver_sdmmc esp_driver_spi esp_timer esp_pm
                                esp_driver_usb_serial_jtag esp_adc)

if(NOT CMAKE_BUILD_EARLY_EXPANSION)
    add_custom_command(OUTPUT "${EPD_FONT_C}"
                       COMMAND swift "${EPD_FONT_SCRIPT}" "${EPD_FONT_C}" "${CMAKE_CURRENT_LIST_DIR}/ui_draw.c"
                       DEPENDS "${EPD_FONT_SCRIPT}" "${CMAKE_CURRENT_LIST_DIR}/ui_draw.c"
                       COMMENT "產生電子紙字型 epd_font.c"
                       VERBATIM)
    add_custom_command(OUTPUT "${EPD_LUT_H}"
                       COMMAND python3 -I "${EPD_LUT_SCRIPT}" "${EPD_LUT_H}"
                       DEPENDS "${EPD_LUT_SCRIPT}"
                       COMMENT "產生電子紙波形表 epd_lut.h"
                       VERBATIM)
endif()
