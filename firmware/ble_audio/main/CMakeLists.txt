idf_component_register(SRCS "main.c" "ble.c" "audio.c" "board.c"
                       INCLUDE_DIRS "."
                       REQUIRES bap_proto bap_device codec_board espressif__esp_codec_dev bt nvs_flash fatfs
                                sdmmc esp_driver_gpio esp_driver_sdmmc esp_timer)
